package app.cozytv.cozytv;

import android.app.ActivityManager;
import android.app.UiModeManager;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.ProxyInfo;
import android.net.Uri;
import android.text.TextUtils;
import java.util.Collections;
import java.util.List;
import java.util.HashMap;
import java.util.Map;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import io.snowpine.iroh_flutter.IrohFlutterPlugin;

public final class MainActivity extends FlutterActivity {
    private DriveAccess drive;

    private boolean isTv() {
        return getIntent().hasCategory(Intent.CATEGORY_LEANBACK_LAUNCHER)
                || getSystemService(UiModeManager.class).getCurrentModeType()
                == Configuration.UI_MODE_TYPE_TELEVISION
                || getPackageManager().hasSystemFeature(PackageManager.FEATURE_LEANBACK);
    }

    @Override public List<String> getDartEntrypointArgs() {
        return isTv() ? Collections.singletonList("cozy-tv") : Collections.emptyList();
    }

    @Override public void configureFlutterEngine(FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        IrohFlutterPlugin.initialize(this);
        var messenger = engine.getDartExecutor().getBinaryMessenger();
        drive = new DriveAccess(this);
        new MethodChannel(messenger, "cozytv/drive").setMethodCallHandler(drive);
        new MethodChannel(messenger, "cozytv/local_data").setMethodCallHandler((call, reply) -> {
            if (!"clear".equals(call.method)) {
                reply.notImplemented();
            } else if (!getSystemService(ActivityManager.class).clearApplicationUserData()) {
                reply.error("clear", "清除本机数据失败", null);
            } else {
                reply.success(null);
            }
        });
        new MethodChannel(messenger, "cozytv/network").setMethodCallHandler((call, reply) -> {
            switch (call.method) {
                case "proxySettings":
                    ProxyInfo proxy = getSystemService(ConnectivityManager.class).getDefaultProxy();
                    Map<String, String> settings = new HashMap<>();
                    if (proxy != null && !TextUtils.isEmpty(proxy.getHost()) && proxy.getPort() > 0) {
                        settings.put("server", proxy.getHost() + ":" + proxy.getPort());
                        settings.put("bypass", TextUtils.join(";", proxy.getExclusionList()));
                    }
                    reply.success(settings);
                    break;
                case "openRelease":
                    String url = String.valueOf(call.arguments);
                    if (!url.startsWith("https://github.com/zhengyuancode/CozyTV/releases/")) {
                        reply.success(false);
                        return;
                    }
                    try {
                        startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
                        reply.success(true);
                    } catch (ActivityNotFoundException | SecurityException e) {
                        reply.success(false);
                    }
                    break;
                default:
                    reply.notImplemented();
            }
        });
    }

    @Override public void cleanUpFlutterEngine(FlutterEngine engine) {
        if (drive != null) drive.close();
        super.cleanUpFlutterEngine(engine);
    }
}
