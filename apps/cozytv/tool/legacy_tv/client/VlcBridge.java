package app.cozytv.legacy;

import android.app.Activity;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.content.Context;
import android.view.View;
import io.flutter.plugin.platform.PlatformView;
import io.flutter.plugin.platform.PlatformViewFactory;
import io.flutter.plugin.common.StandardMessageCodec;
import org.videolan.libvlc.util.VLCVideoLayout;
import android.view.WindowManager;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import org.videolan.libvlc.LibVLC;
import org.videolan.libvlc.Media;
import org.videolan.libvlc.MediaPlayer;


final class VlcBridge {
    private final Activity activity;
    private final FlutterEngine engine;
    // Build media and retire the previous decoder in order. Some TVs have
    // only one hardware decoder slot. Android view operations stay on main.
    private final Handler main = new Handler(Looper.getMainLooper());
    private final java.util.concurrent.ExecutorService worker =
        java.util.concurrent.Executors.newSingleThreadExecutor();
    private int serial;
    private final MethodChannel factory;
    private final ArrayList<Session> sessions = new ArrayList<>();

    VlcBridge(Activity activity, FlutterEngine engine) {
        this.activity = activity;
        this.engine = engine;
        engine.getPlatformViewsController().getRegistry().registerViewFactory("cozytv/surface",
            new PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                @Override public PlatformView create(Context context, int viewId, Object args) {
                    int id = ((Number)args).intValue();
                    for (Session session : sessions) {
                        if (session.id == id) return session.new Output(context);
                    }
                    throw new IllegalStateException("Player is closed");
                }
            });
        factory = new MethodChannel(engine.getDartExecutor(), "cozytv/vlc");
        factory.setMethodCallHandler((call, result) -> {
            if (!"create".equals(call.method)) { result.notImplemented(); return; }
            Session session = new Session();
            sessions.add(session);
            result.success(session.id);
        });
    }

    void pause() {
        for (Session session : sessions) {
            if (session.player != null && session.player.isPlaying()) session.player.pause();
        }
    }

    void close() {
        factory.setMethodCallHandler(null);
        for (Session session : new ArrayList<>(sessions)) session.close();
        worker.shutdown();
    }

    private final class Session {
        final int id = ++serial;
        final ArrayList<Output> outputs = new ArrayList<>();
        boolean started, leaving;
        float rate;
        int volume;
        final MethodChannel channel = new MethodChannel(engine.getDartExecutor(), "cozytv/vlc/" + id);
        // Worker-owned until handed off to the UI. A queued stop/close can
        // reclaim an unclaimed player even after the Activity has gone away.
        private LibVLC vlc;
        private volatile int request;
        private final java.util.concurrent.atomic.AtomicReference<MediaPlayer> pending =
            new java.util.concurrent.atomic.AtomicReference<>();
        MediaPlayer player;
        int generation;
        boolean first;
        Boolean buffering;
        void buffer(boolean value) {
            if (buffering != null && buffering == value) return;
            buffering = value;
            send("buffering", value);
        }

        Session() {
            channel.setMethodCallHandler(this::command);
            // Overlap loading native libraries with fetching episode metadata.
            worker.execute(() -> {
                try {
                    vlc = new LibVLC(activity.getApplicationContext(), new ArrayList<>(
                        Arrays.asList("--no-video-title-show", "--network-caching=1200")));
                } catch (RuntimeException | LinkageError failure) {
                    android.util.Log.e("CozyTV", "VLC initialization failed", failure);
                }
            });
        }

        // The inline and full-screen routes share one decoder.
        final class Output implements PlatformView {
            final VLCVideoLayout layout;
            Output(Context context) {
                layout = new VLCVideoLayout(context);
                if (leaving) layout.setAlpha(0f);
                outputs.add(this);
                attach();
            }
            @Override public View getView() { return layout; }
            @Override public void dispose() {
                boolean top = outputs.indexOf(this) == outputs.size() - 1;
                outputs.remove(this);
                if (top) attach();
            }
        }

        void attach() {
            if (player == null || leaving) return;
            if (player.getVLCVout().areViewsAttached()) player.detachViews();
            if (outputs.isEmpty()) return;
            player.attachViews(outputs.get(outputs.size()-1).layout, null, false, true);
            if (!started) {
                started = true;
                player.play();
            }
        }

        void send(String name, Object value) {
            Map<String, Object> event = new HashMap<>();
            event.put("value", value);
            event.put("generation", generation);
            channel.invokeMethod(name, event);
        }

        void open(MethodCall call, MethodChannel.Result result) {
            stop();
            final int ticket = request;
            generation = call.argument("generation");
            Uri uri = Uri.parse((String)call.argument("url"));
            if (!"http".equals(uri.getScheme()) && !"https".equals(uri.getScheme()))
                throw new IllegalArgumentException("Invalid media URI");
            volume = ((Number)call.argument("volume")).intValue();
            rate = ((Number)call.argument("rate")).floatValue();
            worker.execute(() -> {
                if (ticket != request) {
                    result.success(null);
                    return;
                }
                try {
                    if (vlc == null) throw new IllegalStateException();
                    MediaPlayer current = new MediaPlayer(vlc);
                    pending.set(current);
                    configure(current, uri, call);
                    main.post(() -> {
                        if (ticket != request || leaving || !pending.compareAndSet(current, null)) {
                            result.success(null);
                            return;
                        }
                        try {
                            start(current);
                            result.success(null);
                        } catch (RuntimeException failure) {
                            stop();
                            result.error("surface", "视频输出初始化失败", null);
                        }
                    });
                } catch (RuntimeException | LinkageError failure) {
                    discardPending();
                    result.error("decoder", "播放器初始化失败", null);
                }
            });
        }

        private void discardPending() {
            MediaPlayer unused = pending.getAndSet(null);
            if (unused != null) unused.release();
        }

        private void configure(MediaPlayer current, Uri uri, MethodCall call) {
            Media media = new Media(vlc, uri);
            try {
                media.setHWDecoderEnabled(!Build.HARDWARE.contains("goldfish") && !Build.HARDWARE.contains("ranchu"),false);
                // Only the software fallback uses libavcodec. Leave CPU time
                // for composition, audio and the remote on Android 5 TVs.
                if (Build.VERSION.SDK_INT <= 22) media.addOption(":avcodec-threads=2");
                Map<String,String> headers = call.argument("headers");
                if (headers != null) for (Map.Entry<String,String> header : headers.entrySet()) {
                    String value = header.getValue();
                    if (value.contains("\r") || value.contains("\n")) continue;
                    if ("Referer".equalsIgnoreCase(header.getKey())) media.addOption(":http-referrer=" + value);
                    if ("User-Agent".equalsIgnoreCase(header.getKey())) media.addOption(":http-user-agent=" + value);
                }
                long start = ((Number)call.argument("start")).longValue();
                if (start > 0) media.addOption(":start-time=" + start / 1000.0);
                boolean play = call.argument("play");
                if (!play) media.addOption(":start-paused");
                current.setMedia(media);
            } finally {
                media.release();
            }
        }

        private void start(MediaPlayer current) {
            player = current;
            started = false;
            first = true;
            buffering = null;
            current.setEventListener(event -> {
                if (current != player) return;
                switch (event.type) {
                    case MediaPlayer.Event.Playing:
                        current.setVolume(volume);
                        current.setRate(rate);
                        send("playing", true);
                        buffer(false);
                        if (current.getLength() > 0) send("duration",current.getLength());
                        break;
                    case MediaPlayer.Event.Vout:
                        if (first && event.getVoutCount()>0) {
                            first=false;
                            send("frame", true);
                        }
                        break;
                    case MediaPlayer.Event.Paused: send("playing",false); break;
                    case MediaPlayer.Event.Buffering: buffer(event.getBuffering()<100); break;
                    case MediaPlayer.Event.TimeChanged: send("position",Math.max(0,event.getTimeChanged())); break;
                    case MediaPlayer.Event.LengthChanged: send("duration",Math.max(0,event.getLengthChanged())); break;
                    case MediaPlayer.Event.EndReached: send("end",true); break;
                    case MediaPlayer.Event.EncounteredError: send("error",true); break;
                }
            });
            activity.getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            attach();
        }

        void command(MethodCall call, MethodChannel.Result result) {
            if (leaving && !"dispose".equals(call.method)) {
                result.success(null);
                return;
            }
            switch (call.method) {
                case "leave":
                    leaving = true;
                    for (Output output : outputs) output.layout.setAlpha(0f);
                    if (player != null) {
                        player.setEventListener(null);
                        player.setVolume(0);
                    }
                    break;
                case "open": open(call, result); return;
                case "play": if (player!=null) player.play(); break;
                case "pause": if (player!=null) player.pause(); break;
                case "stop": stop(); break;
                case "volume": if (player!=null) player.setVolume(volume = ((Number)call.arguments).intValue()); break;
                case "rate": if (player!=null) player.setRate(rate = ((Number)call.arguments).floatValue()); break;
                case "seek": if (player!=null) player.setTime(((Number)call.arguments).longValue()); break;
                case "dispose": close(); break;
                default: result.notImplemented(); return;
            }
            result.success(null);
        }

        void stop() {
            request++;
            worker.execute(this::discardPending);
            MediaPlayer old = player;
            player = null;
            if (old == null) return;
            old.setEventListener(null);
            old.setVolume(0);
            old.detachViews();
            worker.execute(() -> {
                try { old.stop(); }
                finally { old.release(); }
            });
            activity.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        }

        void close() {
            channel.setMethodCallHandler(null);
            stop();
            sessions.remove(this);
            worker.execute(() -> { if (vlc != null) vlc.release(); });

        }
    }
}
