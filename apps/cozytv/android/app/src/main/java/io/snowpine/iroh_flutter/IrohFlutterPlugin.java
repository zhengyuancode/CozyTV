package io.snowpine.iroh_flutter;

import android.content.Context;

// This class and native method name are part of iroh_quic's JNI ABI.
public final class IrohFlutterPlugin {
    private static boolean ready;

    public static synchronized void initialize(Context context) {
        if (ready) return;
        System.loadLibrary("irohdart_ffi");
        initAndroidContext(context.getApplicationContext());
        ready = true;
    }

    private static native void initAndroidContext(Context context);
}
