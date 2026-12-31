package app.cozytv.cozytv;

import android.app.Activity;
import android.app.Dialog;
import android.net.Uri;
import android.webkit.CookieManager;
import android.webkit.WebResourceRequest;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.LinearLayout;
import androidx.webkit.ProfileStore;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.function.Consumer;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

// Keep provider cookies in separate native WebView profiles. Dart only receives
// opaque session handles and the responses of the operations in DriveSession.
final class DriveAccess implements MethodChannel.MethodCallHandler {
    private final Activity activity;
    private final ExecutorService workers = Executors.newFixedThreadPool(4);
    private final Set<String> sessions = new HashSet<>();
    private Dialog login;
    private boolean busy;
    private boolean closed;

    DriveAccess(Activity activity) { this.activity = activity; }

    static String path(boolean uc, String op) {
        if (op == null) return null;
        if (uc) return switch (op) {
            case "account" -> "account/info";
            case "member", "task" -> op;
            case "create" -> "file";
            case "list" -> "file/sort";
            case "save" -> "share/sharepage/save";
            case "delete" -> "file/delete";
            case "original" -> "file/download";
            case "play" -> "file/v2/play";
            case "token" -> "share/sharepage/token";
            case "detail" -> "share/sharepage/detail";
            default -> null;
        };
        return switch (op) {
            case "account" -> "api/gettemplatevariable";
            case "create" -> "api/create";
            case "list" -> "api/list";
            case "save" -> "share/transfer";
            case "original" -> "rest/2.0/xpan/multimedia";
            case "delete" -> "api/filemanager";
            case "verify" -> "share/verify";
            default -> null;
        };
    }

    @Override public void onMethodCall(MethodCall call, MethodChannel.Result reply) {
        String provider = call.argument("provider");
        boolean uc = "uc".equals(provider);
        if (closed || (!uc && !"baidu".equals(provider))) {
            reply.success(null);
            return;
        }
        String key = provider + ":" + call.argument("handle");
        String origin = uc ? "https://drive.uc.cn" : "https://pan.baidu.com";
        if ("close".equals(call.method)) {
            sessions.remove(key);
            reply.success(true);
            return;
        }
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            reply.error("webview", "请更新 Android 系统 WebView 后再登录网盘", null);
            return;
        }
        // Keep the last confirmed account separate from an interactive login.
        // A cancelled login may leave guest cookies even without credentials.
        var preferences = activity.getSharedPreferences("drive_profiles", Activity.MODE_PRIVATE);
        String first = "cozytv_" + provider;
        String profile = preferences.getString(provider, first);
        var profiles = ProfileStore.getInstance();
        if ("login".equals(call.method) || "logout".equals(call.method)) {
            if (busy) {
                reply.success(false);
                return;
            }
            busy = true;
            sessions.removeIf(id -> id.startsWith(provider + ":"));
            if ("logout".equals(call.method)) {
                clearProfile(profile, () -> finish(reply, true));
            } else {
                String pending = first.equals(profile) ? first + "_alternate" : first;
                clearProfile(pending, () -> {
                    if (closed) return;
                    present(pending, uc, origin, confirmed -> {
                        if (confirmed) preferences.edit().putString(provider, pending).apply();
                        clearProfile(confirmed ? profile : pending, () -> finish(reply, confirmed));
                    });
                });
            }
            return;
        }
        if (busy || !profiles.getAllProfileNames().contains(profile)) {
            reply.success(null);
            return;
        }
        var current = profiles.getOrCreateProfile(profile);
        CookieManager cookies = current.getCookieManager();
        if ("connect".equals(call.method)) {
            if (cookies.getCookie(origin + "/") == null) {
                reply.success(null);
                return;
            }
            String handle = UUID.randomUUID().toString();
            sessions.add(provider + ":" + handle);
            reply.success(handle);
            return;
        }
        String op = call.argument("op");
        String path = path(uc, op);
        Map<String, String> query = call.argument("query");
        if (!"request".equals(call.method) || !sessions.contains(key) || path == null || query == null) {
            reply.success(null);
            return;
        }
        String base = uc && !"account".equals(op) ? "https://pc-api.uc.cn/1/clouddrive" : origin;
        Uri.Builder url = Uri.parse(base + "/" + path).buildUpon();
        query.forEach(url::appendQueryParameter);
        String target = url.build().toString();
        String cookie = cookies.getCookie(target);
        String body = call.argument("body");
        workers.execute(() -> {
            List<String> updates = new ArrayList<>();
            var result = request(uc, origin, target, cookie, body, updates);
            activity.runOnUiThread(() -> {
                if (closed) return;
                if (!sessions.contains(key)) {
                    reply.success(null);
                    return;
                }
                // Verification may set a share cookie needed by the next request.
                for (String update : updates) cookies.setCookie(target, update);
                reply.success(result);
            });
        });
    }

    private static Map<String, Object> request(boolean uc, String origin, String target,
                                                String cookie, String body, List<String> updates) {
        HttpURLConnection connection = null;
        try {
            connection = (HttpURLConnection) new URL(target).openConnection();
            connection.setInstanceFollowRedirects(false);
            connection.setUseCaches(false);
            connection.setConnectTimeout(15000);
            connection.setReadTimeout(15000);
            connection.setRequestProperty("Origin", origin);
            connection.setRequestProperty("Referer", origin + "/");
            connection.setRequestProperty("User-Agent", "Mozilla/5.0");
            if (cookie != null) connection.setRequestProperty("Cookie", cookie);
            if (body != null) {
                connection.setDoOutput(true);
                connection.setRequestProperty("Content-Type",
                    uc ? "application/json" : "application/x-www-form-urlencoded");
                try (var out = connection.getOutputStream()) {
                    out.write(body.getBytes(StandardCharsets.UTF_8));
                }
            }
            int status = connection.getResponseCode();
            ByteArrayOutputStream data = new ByteArrayOutputStream();
            try (InputStream in = status >= 400 ? connection.getErrorStream() : connection.getInputStream()) {
                byte[] buffer = new byte[8192];
                int n;
                while (in != null && (n = in.read(buffer)) != -1) {
                    if (data.size() + n > 1048576) return null;
                    data.write(buffer, 0, n);
                }
            }
            connection.getHeaderFields().forEach((name, values) -> {
                if ("Set-Cookie".equalsIgnoreCase(name)) updates.addAll(values);
            });
            Map<String, Object> response = new HashMap<>();
            response.put("status", status);
            response.put("data", data.toByteArray());
            return response;
        } catch (IOException e) {
            return null;
        } finally {
            if (connection != null) connection.disconnect();
        }
    }

    private void finish(MethodChannel.Result reply, boolean confirmed) {
        busy = false;
        if (!closed) reply.success(confirmed);
    }

    private void clearProfile(String name, Runnable done) {
        var profiles = ProfileStore.getInstance();
        if (!profiles.getAllProfileNames().contains(name)) {
            done.run();
            return;
        }
        // Loaded profiles cannot be deleted in this process.
        var profile = profiles.getOrCreateProfile(name);
        profile.getWebStorage().deleteAllData();
        var manager = profile.getCookieManager();
        manager.removeAllCookies(removed -> {
            manager.flush();
            done.run();
        });
    }

    private void present(String profile, boolean uc, String origin, Consumer<Boolean> complete) {
        var hosts = uc
            ? Arrays.asList("drive.uc.cn", "api.open.uc.cn", "account.uc.cn", "passport.uc.cn", "open.weixin.qq.com")
            : Arrays.asList("pan.baidu.com", "passport.baidu.com", "wappass.baidu.com", "www.baidu.com", "open.weixin.qq.com");
        Dialog dialog = new Dialog(activity, android.R.style.Theme_DeviceDefault_Dialog_NoActionBar);
        WebView web = new WebView(activity);
        WebViewCompat.setProfile(web, profile);
        web.getSettings().setAllowFileAccess(false);
        web.getSettings().setAllowContentAccess(false);
        web.getSettings().setDomStorageEnabled(true);
        web.getSettings().setJavaScriptEnabled(true);
        web.setWebViewClient(new WebViewClient() {
            private boolean allowed(Uri uri) {
                return "https".equals(uri.getScheme()) && hosts.contains(uri.getHost())
                    && uri.getUserInfo() == null && (uri.getPort() == -1 || uri.getPort() == 443);
            }

            @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return !allowed(request.getUrl());
            }

            // POST navigation does not call shouldOverrideUrlLoading.
            @Override public void onPageStarted(WebView view, String url, android.graphics.Bitmap icon) {
                if (!allowed(Uri.parse(url))) {
                    view.stopLoading();
                    dialog.cancel();
                }
            }
        });
        LinearLayout page = new LinearLayout(activity);
        page.setOrientation(LinearLayout.VERTICAL);
        LinearLayout bar = new LinearLayout(activity);
        Button cancel = new Button(activity);
        cancel.setText("取消");
        cancel.setOnClickListener(v -> dialog.cancel());
        Button done = new Button(activity);
        done.setText("已登录，返回 CozyTV");
        boolean[] confirmed = {false};
        done.setOnClickListener(v -> {
            confirmed[0] = true;
            dialog.dismiss();
        });
        bar.addView(cancel);
        bar.addView(done);
        page.addView(bar);
        page.addView(web, new LinearLayout.LayoutParams(-1, 0, 1));
        dialog.setContentView(page);
        dialog.setOnDismissListener(d -> {
            WebViewCompat.getProfile(web).getCookieManager().flush();
            web.stopLoading();
            page.removeView(web);
            web.destroy();
            login = null;
            complete.accept(confirmed[0]);
        });
        login = dialog;
        dialog.show();
        dialog.getWindow().setLayout(-1, -1);
        web.loadUrl(origin + (uc ? "/" : "/disk/main"));
    }

    void close() {
        closed = true;
        if (login != null) login.dismiss();
        sessions.clear();
        workers.shutdownNow();
    }
}
