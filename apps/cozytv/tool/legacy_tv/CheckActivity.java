package app.cozytv.tvcheck;

import android.app.Activity;
import android.app.ActivityManager;
import android.graphics.drawable.GradientDrawable;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaPlayer;
import android.media.AudioManager;
import android.media.ToneGenerator;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.KeyEvent;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.VideoView;

import java.io.IOException;
import java.net.URL;
import javax.net.ssl.HttpsURLConnection;

public final class CheckActivity extends Activity {
    private static final int GREEN = 0xffc1fa91;
    private static final int WHITE = 0xfff5f8ef;
    private static final int DIM = 0xffb5c6ba;
    private static final int DARK = 0xff111916;
    private static final int MATCH = -1;
    private VideoView video;
    private TextView playback, network, keys;
    private Button play;
    private boolean prepared, loading;
    private float scale;
    private boolean rendering;
    private int ticks;
    private ToneGenerator tone;
    private final Runnable progress = new Runnable() {
        @Override public void run() {
            if (++ticks > 22) {
                video.stopPlayback();
                reset("播放超时   请重试或记录此提示");
                return;
            }
            if (prepared) {
                int seconds = Math.max(0, video.getCurrentPosition()) / 1000;
                if (tone != null && rendering) tone.startTone(ToneGenerator.TONE_PROP_BEEP, 120);
                playback.setText((rendering ? "已输出画面" : "已加载") + "   " + seconds + " / 12 秒   H.264");
            }
            video.postDelayed(this, 1000);
        }
    };

    private int px(int n) {
        return Math.round(n * scale);
    }

    private TextView label(LinearLayout parent, String value, int size, int color) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(android.util.TypedValue.COMPLEX_UNIT_PX, px(size));
        view.setTextColor(color);
        view.setGravity(Gravity.CENTER_VERTICAL);
        view.setPadding(0, px(3), 0, px(3));
        parent.addView(view, MATCH, -2);
        return view;
    }

    private void style(Button button, boolean focus) {
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(focus ? GREEN : 0xff2a3933);
        bg.setCornerRadius(px(10));
        button.setBackground(bg);
        button.setTextColor(focus ? DARK : WHITE);
    }

    private Button button(LinearLayout row, String title) {
        Button button = new Button(this);
        button.setText(title);
        button.setTextSize(android.util.TypedValue.COMPLEX_UNIT_PX, px(18));
        button.setPadding(0, 0, 0, 0);
        button.setFocusable(true);
        style(button, false);
        button.setOnFocusChangeListener((v, focused) -> style(button, focused));
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, px(54), 1);
        params.setMargins(px(4), 0, px(4), 0);
        row.addView(button, params);
        return button;
    }

    private String codec(String mime) {
        try {
            for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (info.isEncoder()) continue;
                for (String type : info.getSupportedTypes()) {
                    if (mime.equalsIgnoreCase(type)) return info.getName();
                }
            }
            return "未列出";
        } catch (RuntimeException e) {
            return "无法读取";
        }
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        android.util.DisplayMetrics metrics = getResources().getDisplayMetrics();
        scale = Math.min(metrics.widthPixels / 960f, metrics.heightPixels / 540f);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(px(44), px(24), px(44), px(22));
        root.setBackgroundColor(DARK);
        label(root, "CozyTV    /    电视兼容性检测", 26, GREEN);
        LinearLayout body = new LinearLayout(this);
        root.addView(body, new LinearLayout.LayoutParams(MATCH, 0, 1));
        LinearLayout device = new LinearLayout(this);
        device.setOrientation(LinearLayout.VERTICAL);
        device.setGravity(Gravity.CENTER_VERTICAL);
        device.setPadding(0, 0, px(12), 0);
        body.addView(device, new LinearLayout.LayoutParams(0, MATCH, 1));
        label(device, Build.MANUFACTURER + "   " + Build.MODEL, 20, WHITE);
        label(device, "Android " + Build.VERSION.RELEASE + "   /   API " + Build.VERSION.SDK_INT, 19, WHITE);
        label(device, "架构   " + TextUtils.join(", ", Build.SUPPORTED_ABIS), 16, DIM);
        ActivityManager.MemoryInfo memory = new ActivityManager.MemoryInfo();
        ((ActivityManager) getSystemService(ACTIVITY_SERVICE)).getMemoryInfo(memory);
        label(device, "内存   " + (memory.totalMem >> 20) + " MB", 16, DIM);
        label(device, "系统列出的解码器", 16, GREEN);
        label(device, "H.264   " + codec("video/avc"), 15, WHITE);
        label(device, "H.265   " + codec("video/hevc"), 15, WHITE);
        label(device, "AAC     " + codec("audio/mp4a-latm"), 15, WHITE);

        LinearLayout preview = new LinearLayout(this);
        preview.setOrientation(LinearLayout.VERTICAL);
        preview.setGravity(Gravity.CENTER);
        body.addView(preview, new LinearLayout.LayoutParams(0, MATCH, 1));
        video = new VideoView(this);
        video.setFocusable(false);
        video.setFocusableInTouchMode(false);
        preview.addView(video, px(400), px(225));
        playback = label(preview, "本地视频  ·  12 秒动态图，每秒一声短音", 16, WHITE);
        network = label(root, "联网测试   按下后访问百度首页，检测 HTTPS 连接", 16, DIM);
        keys = label(root, "遥控器   左右选择，确定执行，返回退出", 16, GREEN);
        LinearLayout row = new LinearLayout(this);
        row.setPadding(0, px(8), 0, px(8));
        root.addView(row, MATCH, -2);
        play = button(row, "播放本地视频");
        Button net = button(row, "联网测试");
        Button exit = button(row, "退出");
        play.setOnClickListener(v -> toggle());
        net.setOnClickListener(v -> checkNetwork(net));
        exit.setOnClickListener(v -> finish());
        setContentView(root);
        play.setFocusableInTouchMode(true);
        play.requestFocus();
        video.setOnPreparedListener(player -> {
            prepared = true;
            loading = false;
            player.setOnInfoListener((mp, what, extra) -> {
                if (what == MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START) {
                    rendering = true;
                }
                return false;
            });
            playback.setText("已加载   请确认画面在动，并能听到短音");
            play.setText("暂停");
        });
        video.setOnCompletionListener(player -> reset("播放结束   请确认是否有动态图和短音"));
        video.setOnErrorListener((player, what, extra) -> {
            reset("播放失败   错误码 " + what + " / " + extra);
            return true;
        });
    }

    private void reset(String status) {
        video.removeCallbacks(progress);
        loading = prepared = rendering = false;
        play.setText("重新播放");
        playback.setText(status);
    }

    private void toggle() {
        if (loading) return;
        ticks = 0;
        video.removeCallbacks(progress);
        if (!prepared) {
            loading = true;
            if (tone == null) {
                try {
                    tone = new ToneGenerator(AudioManager.STREAM_MUSIC, 35);
                } catch (RuntimeException ignored) {
                    // Video testing is useful even without working audio.
                }
            }
            playback.setText("正在加载本地测试视频…");
            video.setVideoURI(Uri.parse("android.resource://" + getPackageName() + "/" + R.raw.sample));
            video.start();
            video.postDelayed(progress, 1000);
        } else if (video.isPlaying()) {
            video.pause();
            play.setText("继续播放");
            playback.setText("已暂停");
        } else {
            video.start();
            video.postDelayed(progress, 1000);
            play.setText("暂停");
            playback.setText("继续播放   H.264");
        }
    }

    private void checkNetwork(Button net) {
        if (!net.isClickable()) return;
        net.setClickable(false);
        network.setText("正在连接 www.baidu.com …");
        new Thread(() -> {
            HttpsURLConnection connection = null;
            String result;
            try {
                connection = (HttpsURLConnection) new URL("https://www.baidu.com/").openConnection();
                connection.setConnectTimeout(6000);
                connection.setReadTimeout(6000);
                connection.setInstanceFollowRedirects(false);
                connection.setUseCaches(false);
                int code = connection.getResponseCode();
                result = code > 0 ? "HTTPS 已连接   HTTP " + code : "未收到有效 HTTP 响应";
            } catch (IOException e) {
                result = "HTTPS 失败   " + e.getClass().getSimpleName();
            } finally {
                if (connection != null) connection.disconnect();
            }
            String status = result;
            runOnUiThread(() -> {
                if (isDestroyed()) return;
                network.setText(status);
                net.setClickable(true);
            });
        }).start();
    }

    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        if (event.getAction() == KeyEvent.ACTION_DOWN) {
            int key = event.getKeyCode();
            keys.setText("遥控器   " + KeyEvent.keyCodeToString(key) + "   ·   左右选择，确定执行，返回退出");
            if (key == KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE) {
                if (event.getRepeatCount() == 0) toggle();
                return true;
            }
        }
        return super.dispatchKeyEvent(event);
    }

    @Override protected void onStop() {
        if (loading || prepared) {
            video.stopPlayback();
            reset("播放已停止");
        }
        if (tone != null) {
            tone.release();
            tone = null;
        }
        super.onStop();
    }
}
