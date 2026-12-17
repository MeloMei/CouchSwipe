package com.melomei.couchswipe;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Insets;
import android.graphics.Rect;
import android.graphics.drawable.ColorDrawable;
import android.net.Uri;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.os.VibratorManager;
import android.provider.Settings;
import android.util.Log;
import android.view.KeyEvent;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.webkit.ConsoleMessage;
import android.webkit.JavascriptInterface;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Queue;

public final class MainActivity extends Activity {

    private static final String TAG = "CouchSwipe";
    private static final String PREFS_NAME = "couchswipe";
    private static final String KEY_HOST = "host";
    private static final String KEY_LOCAL_HOST = "local_host";
    private static final String KEY_PORT = "port";
    private static final String KEY_TOKEN = "token";
    private static final String KEY_CAMERA_ASKED = "camera_perm_asked";
    // "light" or "dark", mirrored from the page so launch paints the palette the page will use.
    private static final String KEY_THEME = "theme_pref";
    private static final String KEY_SCHEME = "scheme";
    private static final String KEY_VOLUME_KEYS = "volume_keys_enabled";
    private static final int REQ_CAMERA_PERMISSION = 1001;
    private static final int REQ_QR_SCAN = 1002;
    private static final long REDISCOVER_MIN_GAP_MS = 1200L;
    private static final long VOLUME_REPEAT_INITIAL_DELAY_MS = 280L;
    private static final long VOLUME_REPEAT_INTERVAL_MS = 110L;
    // Android honours at most this much system gesture exclusion per screen edge.
    private static final int GESTURE_EXCLUSION_LIMIT_DP = 200;

    private static final String SERVICE_TYPE = "_http._tcp.";
    private static final int BG_LIGHT = 0xFFF2F2F4;
    private static final int BG_DARK = 0xFF0F0F11;
    private static final String LOCAL_ASSET_URL = "file:///android_asset/web/index.html";

    private SharedPreferences prefs;
    private FrameLayout root;
    private WebView webView;
    private UpdateManager updates;
    private boolean pageLoaded = false;
    private String pendingPairCandidate;
    private boolean foreground;
    private boolean cameraRationaleBeforeRequest = false;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private volatile boolean volumeKeysEnabled = true;
    private volatile boolean volumeKeysActive = false;
    // Which side owns the press in progress, decided once on its first ACTION_DOWN and kept until its ACTION_UP,
    // so one physical press never ends up half on the phone's volume and half on the Mac's.
    private boolean consumingVolumeUp = false;
    private boolean consumingVolumeDown = false;
    private int activeVolumeKeyCode = 0;
    private int activeVolumeDirection = 0;
    private final Runnable volumeRepeatRunnable = new Runnable() {
        @Override
        public void run() {
            if (activeVolumeKeyCode == 0 || !shouldInterceptVolumeKeys()) {
                stopVolumeRepeat();
                return;
            }
            dispatchVolumeKeyToWeb(activeVolumeDirection, true);
            mainHandler.postDelayed(this, VOLUME_REPEAT_INTERVAL_MS);
        }
    };

    private NsdManager nsdManager;
    private WifiManager.MulticastLock multicastLock;
    private WifiManager.WifiLock wifiLock;
    private NsdManager.DiscoveryListener discoveryListener;
    private volatile String discoveredBaseUrl = "";
    private long lastDiscoveryStartAt = 0L;

    // Stored as Object so class loading stays safe on API < 33/34.
    private Object backInvokedCallback;
    private final List<Object> activeInfoCallbacks = new ArrayList<>();

    // Serialized resolve queue for API < 34 fallback.
    private final Queue<NsdServiceInfo> resolveQueue = new ArrayDeque<>();
    private boolean resolvingLegacy = false;

    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        prefs = getSharedPreferences(PREFS_NAME, MODE_PRIVATE);
        volumeKeysEnabled = prefs.getBoolean(KEY_VOLUME_KEYS, true);
        migrateLegacyLocalHostIfNeeded();
        nsdManager = (NsdManager) getSystemService(Context.NSD_SERVICE);

        root = new FrameLayout(this);
        applySystemBarInsets(root);

        updates = new UpdateManager(this, this::pushUpdateState);
        webView = new WebView(this);
        webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
        webView.setVerticalScrollBarEnabled(false);
        webView.setHorizontalScrollBarEnabled(false);

        WebSettings settings = webView.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setAllowFileAccess(true);
        settings.setAllowFileAccessFromFileURLs(true);
        settings.setAllowUniversalAccessFromFileURLs(true);
        settings.setMediaPlaybackRequiresUserGesture(false);
        settings.setSupportZoom(false);
        settings.setBuiltInZoomControls(false);
        settings.setDisplayZoomControls(false);
        settings.setCacheMode(WebSettings.LOAD_NO_CACHE);

        webView.setWebViewClient(new WebViewClient() {
            @Override
            public void onPageFinished(WebView view, String url) {
                pageLoaded = true;
                updates.publish();
                Log.i(TAG, "WebView loaded: " + url);
                pushDiscoveredEndpoint();
                if (pendingPairCandidate != null) {
                    deliverPairCandidate(pendingPairCandidate);
                    pendingPairCandidate = null;
                }
            }

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                if (request != null && request.getUrl() != null) {
                    String scheme = request.getUrl().getScheme();
                    if ("file".equals(scheme)) {
                        return false;
                    }
                }
                return true;
            }
        });

        webView.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onConsoleMessage(ConsoleMessage consoleMessage) {
                if (consoleMessage != null) {
                    Log.d(TAG + "Web", consoleMessage.messageLevel() + " L" + consoleMessage.lineNumber()
                            + ": " + consoleMessage.message());
                }
                return true;
            }
        });

        webView.addJavascriptInterface(new RemoteBridge(), "AndroidRemote");
        webView.addOnLayoutChangeListener((view, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom) ->
                updateVolumeEdgeExclusion());
        root.addView(webView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));
        setContentView(root);
        configureWindow();
        applySystemBarStyle(resolveLaunchDark());

        registerBackHandler();
        handlePairingIntent(getIntent());
        webView.loadUrl(LOCAL_ASSET_URL);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handlePairingIntent(intent);
    }

    private void configureWindow() {
        Window window = getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
        }
    }

    // Dark unless light was chosen, matching the page, which does not follow the system setting.
    private boolean resolveLaunchDark() {
        return !"light".equals(prefs.getString(KEY_THEME, "dark"));
    }

    /** Paints window, WebView and both system bars in the page palette, with bar icons that stay legible on it. */
    @SuppressWarnings("deprecation")
    private void applySystemBarStyle(boolean dark) {
        int bg = dark ? BG_DARK : BG_LIGHT;
        Window window = getWindow();
        window.setBackgroundDrawable(new ColorDrawable(bg));
        window.setStatusBarColor(bg);
        window.setNavigationBarColor(bg);
        if (root != null) {
            root.setBackgroundColor(bg);
        }
        if (webView != null) {
            webView.setBackgroundColor(bg);
        }

        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController controller = window.getInsetsController();
            if (controller != null) {
                int lightBars = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                        | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                controller.setSystemBarsAppearance(dark ? 0 : lightBars, lightBars);
            }
        } else {
            View decor = window.getDecorView();
            int lightFlags = View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
            int flags = decor.getSystemUiVisibility();
            decor.setSystemUiVisibility(dark ? (flags & ~lightFlags) : (flags | lightFlags));
        }
    }

    private void applySystemBarInsets(FrameLayout root) {
        if (Build.VERSION.SDK_INT >= 30) {
            root.setOnApplyWindowInsetsListener((view, windowInsets) -> {
                Insets bars = windowInsets.getInsets(
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()
                );
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom);
                return WindowInsets.CONSUMED;
            });
        }
    }

    private void registerBackHandler() {
        if (Build.VERSION.SDK_INT >= 33) {
            OnBackInvokedCallback callback = this::handleBackAction;
            backInvokedCallback = callback;
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                    OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                    callback
            );
        }
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        handleBackAction();
    }

    private void handleBackAction() {
        if (webView == null || !pageLoaded) {
            finish();
            return;
        }
        webView.evaluateJavascript(
                "(function(){ return Boolean(window.__handleNativeBack && window.__handleNativeBack()); })()",
                value -> {
                    if (!"true".equals(value)) {
                        finish();
                    }
                }
        );
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (webView != null) {
            webView.onResume();
        }
        foreground = true;
        acquireWifiLock();
        updates.onResume();
        startDiscovery();
    }

    @Override
    protected void onPause() {
        foreground = false;
        stopVolumeRepeat();
        releaseWifiLock();
        updates.onPause();
        stopDiscovery();
        if (webView != null) {
            webView.onPause();
        }
        super.onPause();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (!hasFocus) {
            stopVolumeRepeat();
        }
    }

    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacks(volumeRepeatRunnable);
        updates.close();
        stopDiscovery();
        releaseWifiLock();
        if (Build.VERSION.SDK_INT >= 33 && backInvokedCallback != null) {
            try {
                getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback(
                        (OnBackInvokedCallback) backInvokedCallback
                );
            } catch (Throwable ignored) {
            }
            backInvokedCallback = null;
        }
        if (webView != null) {
            webView.removeJavascriptInterface("AndroidRemote");
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }

    /* ── system back gesture vs. the volume edge ── */

    // The page turns vertical drags along its right edge into Mac volume, and that edge is exactly where gesture
    // navigation starts a back swipe. Within Android's 200dp-per-edge allowance the right edge's back strip is
    // excluded in a band at the remote's mid-height, clear of the status and navigation bars; the left edge, and the
    // right edge above and below the band, keep back. With button navigation there is no strip and nothing is excluded.
    private void updateVolumeEdgeExclusion() {
        if (Build.VERSION.SDK_INT < 29 || webView == null) return;
        int width = webView.getWidth();
        int height = webView.getHeight();
        int strip = rightBackGestureWidth();
        if (width == 0 || height == 0 || strip == 0) {
            webView.setSystemGestureExclusionRects(Collections.emptyList());
            return;
        }
        int band = Math.min(height, (int) (GESTURE_EXCLUSION_LIMIT_DP * getResources().getDisplayMetrics().density));
        int top = (height - band) / 2;
        webView.setSystemGestureExclusionRects(
                Collections.singletonList(new Rect(width - strip, top, width, top + band)));
    }

    @SuppressWarnings("deprecation")
    private int rightBackGestureWidth() {
        WindowInsets insets = webView.getRootWindowInsets();
        if (insets == null) return 0;
        if (Build.VERSION.SDK_INT >= 30) {
            return insets.getInsets(WindowInsets.Type.systemGestures()).right;
        }
        return insets.getSystemGestureInsets().right;
    }

    /* ── Wi-Fi latency ── */

    // Wi-Fi power save lets the radio doze between beacons, which shows up as 100 ms to 1 s stalls on taps after a
    // pause. While the remote is on screen the radio stays awake: low-latency mode from Android 10, which the system
    // itself suspends whenever the app leaves the foreground or the screen goes off, and high-performance mode before.
    @SuppressWarnings("deprecation")
    private void acquireWifiLock() {
        try {
            if (wifiLock == null) {
                WifiManager wifi = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                if (wifi == null) return;
                int mode = Build.VERSION.SDK_INT >= 29
                        ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                        : WifiManager.WIFI_MODE_FULL_HIGH_PERF;
                wifiLock = wifi.createWifiLock(mode, "com.melomei.couchswipe.remote");
                wifiLock.setReferenceCounted(false);
            }
            if (!wifiLock.isHeld()) {
                wifiLock.acquire();
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed to acquire WifiLock: " + t.getMessage());
        }
    }

    private void releaseWifiLock() {
        try {
            if (wifiLock != null && wifiLock.isHeld()) {
                wifiLock.release();
            }
        } catch (Throwable ignored) {
        }
    }

    /* ── hardware volume keys ── */

    private boolean shouldInterceptVolumeKeys() {
        return foreground
                && hasWindowFocus()
                && pageLoaded
                && webView != null
                && volumeKeysEnabled
                && volumeKeysActive;
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (event == null) {
            return false;
        }
        int keyCode = event.getKeyCode();
        if (keyCode != KeyEvent.KEYCODE_VOLUME_UP && keyCode != KeyEvent.KEYCODE_VOLUME_DOWN) {
            return super.dispatchKeyEvent(event);
        }
        int action = event.getAction();
        if (action == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
            boolean owned = shouldInterceptVolumeKeys();
            setVolumeKeyOwned(keyCode, owned);
            if (!owned) {
                return super.dispatchKeyEvent(event);
            }
            int direction = keyCode == KeyEvent.KEYCODE_VOLUME_UP ? 1 : -1;
            activeVolumeKeyCode = keyCode;
            activeVolumeDirection = direction;
            dispatchVolumeKeyToWeb(direction, false);
            scheduleVolumeRepeat(VOLUME_REPEAT_INITIAL_DELAY_MS);
            return true;
        }
        boolean owned = isVolumeKeyOwned(keyCode);
        if (action == KeyEvent.ACTION_UP) {
            setVolumeKeyOwned(keyCode, false);
            if (owned && keyCode == activeVolumeKeyCode) {
                stopVolumeRepeat();
            }
        }
        // System auto-repeats of an owned press are swallowed: the Handler paces the repeat on its own.
        return owned || super.dispatchKeyEvent(event);
    }

    private boolean isVolumeKeyOwned(int keyCode) {
        return keyCode == KeyEvent.KEYCODE_VOLUME_UP ? consumingVolumeUp : consumingVolumeDown;
    }

    private void setVolumeKeyOwned(int keyCode, boolean owned) {
        if (keyCode == KeyEvent.KEYCODE_VOLUME_UP) {
            consumingVolumeUp = owned;
        } else {
            consumingVolumeDown = owned;
        }
    }

    private void scheduleVolumeRepeat(long delayMs) {
        mainHandler.removeCallbacks(volumeRepeatRunnable);
        mainHandler.postDelayed(volumeRepeatRunnable, delayMs);
    }

    /**
     * Ends the repeat without touching ownership, and tells the page to drop whatever the hold queued,
     * so nothing reaches the Mac after the key is released, the window loses focus or the switch goes off.
     */
    private void stopVolumeRepeat() {
        activeVolumeKeyCode = 0;
        activeVolumeDirection = 0;
        mainHandler.removeCallbacks(volumeRepeatRunnable);
        if (webView != null && pageLoaded) {
            webView.evaluateJavascript(
                    "window.__onNativeVolumeKeyStop && window.__onNativeVolumeKeyStop();",
                    null
            );
        }
    }

    private void dispatchVolumeKeyToWeb(int direction, boolean held) {
        if (webView == null || !pageLoaded) {
            return;
        }
        webView.evaluateJavascript(
                "window.__onNativeVolumeKey && window.__onNativeVolumeKey(" + direction + "," + held + ");",
                null
        );
    }

    /* ── mDNS discovery ── */

    private void acquireMulticastLock() {
        try {
            if (multicastLock == null) {
                WifiManager wifi = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                if (wifi != null) {
                    multicastLock = wifi.createMulticastLock("com.melomei.couchswipe.nsd");
                    multicastLock.setReferenceCounted(false);
                }
            }
            if (multicastLock != null && !multicastLock.isHeld()) {
                multicastLock.acquire();
            }
        } catch (Throwable t) {
            Log.w(TAG, "Failed to acquire MulticastLock: " + t.getMessage());
        }
    }

    private void releaseMulticastLock() {
        try {
            if (multicastLock != null && multicastLock.isHeld()) {
                multicastLock.release();
            }
        } catch (Throwable ignored) {
        }
    }

    // The listener is the identity of one discovery round. Check it after the main-thread hop.
    private void inDiscovery(NsdManager.DiscoveryListener owner, Runnable action) {
        runOnUiThread(() -> {
            if (owner == discoveryListener && foreground) action.run();
        });
    }

    private void startDiscovery() {
        if (!foreground || nsdManager == null || discoveryListener != null) return;
        acquireMulticastLock();
        discoveryListener = new NsdManager.DiscoveryListener() {
            @Override
            public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                inDiscovery(this, () -> endDiscovery(false));
            }

            @Override
            public void onStopDiscoveryFailed(String serviceType, int errorCode) {
                inDiscovery(this, () -> endDiscovery(false));
            }

            @Override
            public void onDiscoveryStarted(String regType) {
                inDiscovery(this, () -> Log.i(TAG, "NSD discovery started"));
            }

            @Override
            public void onServiceFound(NsdServiceInfo serviceInfo) {
                inDiscovery(this, () -> {
                    if (serviceInfo != null && matchesTargetService(decodeDnsSdName(serviceInfo.getServiceName()))) {
                        resolveMatchedService(serviceInfo);
                    }
                });
            }

            @Override
            public void onServiceLost(NsdServiceInfo serviceInfo) {
                inDiscovery(this, () -> {
                    if (serviceInfo != null && matchesTargetService(decodeDnsSdName(serviceInfo.getServiceName()))) {
                        discoveredBaseUrl = "";
                    }
                });
            }

            @Override
            public void onDiscoveryStopped(String serviceType) {
                inDiscovery(this, () -> endDiscovery(false));
            }
        };
        lastDiscoveryStartAt = SystemClock.elapsedRealtime();
        try {
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
        } catch (RuntimeException ex) {
            Log.w(TAG, "Unable to start NSD", ex);
            endDiscovery(false);
        }
    }

    private void restartDiscovery(boolean force) {
        if (!foreground) return;
        if (!force && discoveryListener != null
                && SystemClock.elapsedRealtime() - lastDiscoveryStartAt < REDISCOVER_MIN_GAP_MS) return;
        stopDiscovery();
        startDiscovery();
    }

    private void stopDiscovery() {
        endDiscovery(true);
    }

    private void endDiscovery(boolean requestStop) {
        NsdManager.DiscoveryListener previous = discoveryListener;
        discoveryListener = null;
        discoveredBaseUrl = "";
        unregisterAllServiceInfoCallbacks();
        resolveQueue.clear();
        resolvingLegacy = false;
        if (requestStop && previous != null) {
            try {
                nsdManager.stopServiceDiscovery(previous);
            } catch (RuntimeException ignored) {
            }
        }
        releaseMulticastLock();
    }

    private void resolveMatchedService(NsdServiceInfo serviceInfo) {
        if (Build.VERSION.SDK_INT >= 34) {
            registerApi34ServiceInfoCallback(serviceInfo);
        } else {
            resolveQueue.add(serviceInfo);
            pumpLegacyResolveQueue();
        }
    }

    private void registerApi34ServiceInfoCallback(NsdServiceInfo serviceInfo) {
        if (Build.VERSION.SDK_INT < 34) {
            return;
        }
        NsdManager.DiscoveryListener owner = discoveryListener;
        NsdManager.ServiceInfoCallback callback = new NsdManager.ServiceInfoCallback() {
            @Override
            public void onServiceInfoCallbackRegistrationFailed(int errorCode) {
                Log.w(TAG, "NSD ServiceInfoCallback registration failed: " + errorCode);
            }

            @Override
            public void onServiceUpdated(NsdServiceInfo resolved) {
                if (resolved == null) {
                    return;
                }
                InetAddress addr = pickBestAddress(resolved.getHostAddresses());
                int port = resolved.getPort();
                if (addr != null && port > 0) {
                    onDiscoveredEndpoint(addr.getHostAddress(), port);
                }
            }

            @Override
            public void onServiceLost() {
                discoveredBaseUrl = "";
            }

            @Override
            public void onServiceInfoCallbackUnregistered() {
            }
        };

        try {
            nsdManager.registerServiceInfoCallback(serviceInfo, task -> inDiscovery(owner, task), callback);
            activeInfoCallbacks.add(callback);
        } catch (Throwable t) {
            Log.w(TAG, "registerServiceInfoCallback failed: " + t.getMessage());
        }
    }

    private void unregisterAllServiceInfoCallbacks() {
        if (Build.VERSION.SDK_INT >= 34 && nsdManager != null) {
            for (Object cb : activeInfoCallbacks) {
                try {
                    nsdManager.unregisterServiceInfoCallback((NsdManager.ServiceInfoCallback) cb);
                } catch (Throwable ignored) {
                }
            }
        }
        activeInfoCallbacks.clear();
    }

    @SuppressWarnings("deprecation")
    private void pumpLegacyResolveQueue() {
        if (resolvingLegacy || discoveryListener == null) {
            return;
        }
        NsdServiceInfo next = resolveQueue.poll();
        if (next == null) {
            return;
        }
        NsdManager.DiscoveryListener owner = discoveryListener;
        resolvingLegacy = true;
        try {
            nsdManager.resolveService(next, new NsdManager.ResolveListener() {
                @Override
                public void onResolveFailed(NsdServiceInfo serviceInfo, int errorCode) {
                    inDiscovery(owner, () -> {
                        resolvingLegacy = false;
                        pumpLegacyResolveQueue();
                    });
                }

                @Override
                public void onServiceResolved(NsdServiceInfo resolved) {
                    inDiscovery(owner, () -> {
                        if (resolved != null && isUsableAddress(resolved.getHost())) {
                            onDiscoveredEndpoint(resolved.getHost().getHostAddress(), resolved.getPort());
                        }
                        resolvingLegacy = false;
                        pumpLegacyResolveQueue();
                    });
                }
            });
        } catch (Throwable t) {
            resolvingLegacy = false;
            Log.w(TAG, "resolveService threw: " + t.getMessage());
        }
    }

    private static boolean isUsableAddress(InetAddress addr) {
        return addr != null
                && !addr.isLoopbackAddress()
                && !addr.isLinkLocalAddress()
                && !addr.isAnyLocalAddress()
                && !addr.isMulticastAddress()
                && PairingPayload.isDirectHost(addr.getHostAddress());
    }

    private static InetAddress pickBestAddress(List<InetAddress> addresses) {
        if (addresses == null || addresses.isEmpty()) {
            return null;
        }
        InetAddress fallback = null;
        for (InetAddress addr : addresses) {
            if (!isUsableAddress(addr)) {
                continue;
            }
            if (addr instanceof Inet4Address) {
                return addr;
            }
            if (fallback == null) {
                fallback = addr;
            }
        }
        return fallback;
    }

    private static boolean matchesTargetService(String name) {
        return name.contains("CouchSwipe") || name.contains("躺刷");
    }

    // Android's mDNS stack can return decimal-escaped UTF-8 sequences like \230\138\150 for CJK names.
    private static String decodeDnsSdName(String raw) {
        if (raw == null || raw.indexOf('\\') < 0) {
            return raw == null ? "" : raw;
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream(raw.length());
        int i = 0;
        int n = raw.length();
        while (i < n) {
            char c = raw.charAt(i);
            if (c == '\\' && i + 3 < n
                    && isAsciiDigit(raw.charAt(i + 1))
                    && isAsciiDigit(raw.charAt(i + 2))
                    && isAsciiDigit(raw.charAt(i + 3))) {
                int val = (raw.charAt(i + 1) - '0') * 100
                        + (raw.charAt(i + 2) - '0') * 10
                        + (raw.charAt(i + 3) - '0');
                if (val <= 255) {
                    out.write(val);
                    i += 4;
                    continue;
                }
            }
            if (c == '\\' && i + 1 < n) {
                byte[] escaped = String.valueOf(raw.charAt(i + 1)).getBytes(StandardCharsets.UTF_8);
                out.write(escaped, 0, escaped.length);
                i += 2;
                continue;
            }
            byte[] bytes = String.valueOf(c).getBytes(StandardCharsets.UTF_8);
            out.write(bytes, 0, bytes.length);
            i++;
        }
        return new String(out.toByteArray(), StandardCharsets.UTF_8);
    }

    private static boolean isAsciiDigit(char c) {
        return c >= '0' && c <= '9';
    }

    private void migrateLegacyLocalHostIfNeeded() {
        String savedHost = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
        if (!PairingPayload.isLocalMdnsHost(savedHost)) {
            return;
        }
        SharedPreferences.Editor editor = prefs.edit().remove(KEY_HOST);
        String localHost = PairingPayload.normalizeHost(prefs.getString(KEY_LOCAL_HOST, ""));
        if (localHost.isEmpty()) {
            editor.putString(KEY_LOCAL_HOST, savedHost);
        }
        editor.apply();
        Log.i(TAG, "Cleared legacy .local host (" + savedHost + ") pending NSD recovery");
    }

    private void onDiscoveredEndpoint(String host, int port) {
        if (!PairingPayload.isDirectHost(host) || !PairingPayload.isValidPort(port)) return;
        // Discovery supplies a candidate, never an authenticated replacement for the saved Mac.
        discoveredBaseUrl = "http://" + PairingPayload.formatUrlHost(host) + ":" + port;
        pushDiscoveredEndpoint();
    }

    private void pushDiscoveredEndpoint() {
        if (!pageLoaded || webView == null || discoveredBaseUrl.isEmpty()) return;
        String url = JSONObject.quote(discoveredBaseUrl);
        webView.evaluateJavascript(
                "window.__applyNativeRemoteConfig && window.__applyNativeRemoteConfig({baseUrl:" + url + "});",
                null);
    }

    /* ── QR pairing, camera permission & deep links ── */

    private void handlePairingIntent(Intent intent) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction())) {
            return;
        }
        Uri data = intent.getData();
        if (data == null || !"couchswipe".equalsIgnoreCase(data.getScheme())) {
            return;
        }
        PairingPayload payload = PairingPayload.parse(data.toString());
        intent.setData(null);
        deliverPairCandidate(payload == null ? "null" : payload.toJson());
    }

    private void beginQrScanFlow() {
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            launchQrScanner();
            return;
        }
        cameraRationaleBeforeRequest = shouldShowRequestPermissionRationale(Manifest.permission.CAMERA);
        requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA_PERMISSION);
    }

    @SuppressWarnings("deprecation")
    private void launchQrScanner() {
        try {
            startActivityForResult(new Intent(this, QrScannerActivity.class), REQ_QR_SCAN);
        } catch (Throwable t) {
            Log.w(TAG, "Failed to start QrScannerActivity: " + t.getMessage());
            notifyQrError("scanner_unavailable", "无法打开扫码界面，请改用手动粘贴");
        }
    }

    private void launchAppSettings() {
        try {
            Intent intent = new Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", getPackageName(), null)
            );
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(intent);
        } catch (Throwable t) {
            Log.w(TAG, "Failed to open app settings: " + t.getMessage());
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode != REQ_CAMERA_PERMISSION) {
            return;
        }
        boolean granted = grantResults != null
                && grantResults.length > 0
                && grantResults[0] == PackageManager.PERMISSION_GRANTED;
        if (granted) {
            launchQrScanner();
            return;
        }
        boolean rationaleAfter = shouldShowRequestPermissionRationale(Manifest.permission.CAMERA);
        boolean askedBefore = prefs.getBoolean(KEY_CAMERA_ASKED, false);
        prefs.edit().putBoolean(KEY_CAMERA_ASKED, true).apply();
        // Android 11+ yields rationaleAfter == false after repeated denials or "Don't ask again".
        boolean permanent = !rationaleAfter && (askedBefore || cameraRationaleBeforeRequest);
        if (permanent) {
            notifyQrError("permission_permanently_denied", "相机权限已被关闭，请在系统设置中开启，或使用下方手动粘贴");
        } else {
            notifyQrError("permission_denied", "开启相机权限后即可扫码配对");
        }
    }

    @Override
    @SuppressWarnings("deprecation")
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != REQ_QR_SCAN) {
            return;
        }
        if (resultCode == RESULT_OK && data != null) {
            String candidate = data.getStringExtra(QrScannerActivity.EXTRA_PAIR_CANDIDATE);
            deliverPairCandidate(candidate == null ? "null" : candidate);
            return;
        }
        String reason = data != null ? data.getStringExtra(QrScannerActivity.EXTRA_ERROR_REASON) : null;
        String message = data != null ? data.getStringExtra(QrScannerActivity.EXTRA_ERROR_MESSAGE) : null;
        notifyQrError(reason != null ? reason : "cancelled", message != null ? message : "");
    }

    private void deliverPairCandidate(String candidateJson) {
        if (webView == null || !pageLoaded) {
            pendingPairCandidate = candidateJson;
            return;
        }
        webView.evaluateJavascript(
                "window.__onNativeQrResult && window.__onNativeQrResult(" + candidateJson + ");", null);
    }

    private void notifyQrError(String reason, String message) {
        runOnUiThread(() -> {
            if (webView == null || !pageLoaded) {
                return;
            }
            String jsReason = JSONObject.quote(reason == null ? "error" : reason);
            String jsMsg = JSONObject.quote(message == null ? "" : message);
            webView.evaluateJavascript(
                    "window.__onNativeQrError && window.__onNativeQrError(" + jsReason + ", " + jsMsg + ");",
                    null
            );
        });
    }

    /* ── config & JS bridge ── */

    private String savedBaseUrl() {
        String host = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
        int port = prefs.getInt(KEY_PORT, PairingPayload.DEFAULT_PORT);
        if (!PairingPayload.isDirectHost(host) || !PairingPayload.isValidPort(port)) return "";
        String scheme = "https".equals(prefs.getString(KEY_SCHEME, "")) ? "https" : "http";
        return scheme + "://" + PairingPayload.formatUrlHost(host) + ":" + port;
    }

    private String buildConfigJson() {
        try {
            String token = prefs.getString(KEY_TOKEN, "");
            return new JSONObject()
                    .put("baseUrl", savedBaseUrl())
                    .put("token", PairingPayload.isValidToken(token) ? token : "")
                    .put("volumeKeysEnabled", volumeKeysEnabled)
                    .toString();
        } catch (org.json.JSONException impossible) {
            throw new IllegalStateException(impossible);
        }
    }

    private void pushUpdateState(String json) {
        if (webView == null || !pageLoaded) return;
        webView.post(() -> {
            if (webView == null) return;
            String payload = json.replace("\u2028", "\\u2028").replace("\u2029", "\\u2029");
            webView.evaluateJavascript(
                    "window.__onNativeUpdateState && window.__onNativeUpdateState(" + payload + ");", null);
        });
    }

    private Vibrator getVibrator() {
        if (Build.VERSION.SDK_INT >= 31) {
            VibratorManager vm = (VibratorManager) getSystemService(Context.VIBRATOR_MANAGER_SERVICE);
            return vm != null ? vm.getDefaultVibrator() : null;
        }
        return (Vibrator) getSystemService(Context.VIBRATOR_SERVICE);
    }

    private VibrationEffect hapticEffect(Vibrator vibrator, String kind) {
        if (Build.VERSION.SDK_INT >= 31) {
            VibrationEffect composed = composedHaptic(vibrator, kind);
            if (composed != null) {
                return composed;
            }
        }
        if (Build.VERSION.SDK_INT >= 29) {
            switch (kind) {
                case "detent":
                case "tick":
                    return VibrationEffect.createPredefined(VibrationEffect.EFFECT_TICK);
                case "confirm":
                    return VibrationEffect.createPredefined(VibrationEffect.EFFECT_CLICK);
                case "heart":
                    return VibrationEffect.createPredefined(VibrationEffect.EFFECT_DOUBLE_CLICK);
                case "hold":
                case "heavy":
                    return VibrationEffect.createPredefined(VibrationEffect.EFFECT_HEAVY_CLICK);
                default:
                    break;
            }
        }
        boolean amplitude = vibrator.hasAmplitudeControl();
        switch (kind) {
            case "detent":
                return VibrationEffect.createOneShot(5, amplitude ? 60 : VibrationEffect.DEFAULT_AMPLITUDE);
            case "confirm":
                return VibrationEffect.createOneShot(14, amplitude ? 150 : VibrationEffect.DEFAULT_AMPLITUDE);
            case "heart":
                return VibrationEffect.createWaveform(new long[]{0, 10, 50, 14}, -1);
            case "hold":
                return VibrationEffect.createOneShot(22, amplitude ? 200 : VibrationEffect.DEFAULT_AMPLITUDE);
            case "warn":
                return VibrationEffect.createWaveform(new long[]{0, 24, 60, 24}, -1);
            case "heavy":
                return VibrationEffect.createWaveform(new long[]{0, 30, 50, 30}, -1);
            default:
                return VibrationEffect.createOneShot(8, amplitude ? 100 : VibrationEffect.DEFAULT_AMPLITUDE);
        }
    }

    /** Pixel-class actuators get crisp primitives; anything that lacks one falls back to predefined effects. */
    private VibrationEffect composedHaptic(Vibrator vibrator, String kind) {
        if (Build.VERSION.SDK_INT < 31) {
            return null;
        }
        int[] primitives;
        float[] scales;
        int[] delays;
        switch (kind) {
            case "detent":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_LOW_TICK};
                scales = new float[]{0.7f};
                delays = new int[]{0};
                break;
            case "tick":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_TICK};
                scales = new float[]{0.55f};
                delays = new int[]{0};
                break;
            case "confirm":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_CLICK};
                scales = new float[]{0.7f};
                delays = new int[]{0};
                break;
            case "heart":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_CLICK, VibrationEffect.Composition.PRIMITIVE_CLICK};
                scales = new float[]{0.55f, 0.9f};
                delays = new int[]{0, 70};
                break;
            case "hold":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_THUD};
                scales = new float[]{0.6f};
                delays = new int[]{0};
                break;
            case "warn":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_CLICK, VibrationEffect.Composition.PRIMITIVE_CLICK};
                scales = new float[]{0.5f, 0.5f};
                delays = new int[]{0, 90};
                break;
            case "heavy":
                primitives = new int[]{VibrationEffect.Composition.PRIMITIVE_THUD, VibrationEffect.Composition.PRIMITIVE_THUD};
                scales = new float[]{0.9f, 0.9f};
                delays = new int[]{0, 70};
                break;
            default:
                return null;
        }
        if (!vibrator.areAllPrimitivesSupported(primitives)) {
            return null;
        }
        VibrationEffect.Composition composition = VibrationEffect.startComposition();
        for (int i = 0; i < primitives.length; i++) {
            composition.addPrimitive(primitives[i], scales[i], delays[i]);
        }
        return composition.compose();
    }

    private void playHaptic(String kind) {
        try {
            Vibrator v = getVibrator();
            if (v == null || !v.hasVibrator()) {
                return;
            }
            v.vibrate(hapticEffect(v, kind == null ? "tick" : kind));
        } catch (Throwable ignored) {
        }
    }

    private final class RemoteBridge {

        @JavascriptInterface
        public void checkAppUpdate(boolean manual) {
            runOnUiThread(() -> updates.checkAppUpdate(manual));
        }

        @JavascriptInterface
        public void downloadAndInstallUpdate() {
            runOnUiThread(updates::downloadAndInstallUpdate);
        }

        @JavascriptInterface
        public void openReleasePage(String url) {
            runOnUiThread(() -> updates.openReleasePage(url));
        }

        @JavascriptInterface
        public String getAppVersion() {
            return updates.getAppVersion();
        }

        @JavascriptInterface
        public String getConfigJson() {
            return buildConfigJson();
        }

        @JavascriptInterface
        public String parsePairing(String raw) {
            PairingPayload candidate = PairingPayload.parse(raw);
            return candidate == null ? "null" : candidate.toJson();
        }

        @JavascriptInterface
        public String getPairingBaseUrl() {
            // A .local link or bare code has no dialable address of its own.
            String saved = savedBaseUrl();
            return saved.isEmpty() ? discoveredBaseUrl : saved;
        }

        // WebView calls both methods synchronously on its bridge thread. Publish one preferences edit.
        private SharedPreferences.Editor pendingEndpoint;

        @JavascriptInterface
        public boolean saveHost(String host, int port, String scheme, String localHost) {
            pendingEndpoint = null;
            if (!PairingPayload.isDirectHost(host) || !PairingPayload.isValidPort(port)
                    || !("http".equals(scheme) || "https".equals(scheme))) return false;
            pendingEndpoint = prefs.edit().putString(KEY_HOST, host).putInt(KEY_PORT, port)
                    .putString(KEY_SCHEME, scheme);
            if (PairingPayload.isLocalMdnsHost(localHost)) pendingEndpoint.putString(KEY_LOCAL_HOST, localHost);
            return true;
        }

        @JavascriptInterface
        public boolean saveToken(String token) {
            SharedPreferences.Editor editor = pendingEndpoint;
            pendingEndpoint = null;
            if (editor == null || !PairingPayload.isValidToken(token)) return false;
            editor.putString(KEY_TOKEN, token).apply();
            return true;
        }

        @JavascriptInterface
        public boolean canScanQr() {
            return true;
        }

        @JavascriptInterface
        public void startQrScan() {
            runOnUiThread(MainActivity.this::beginQrScanFlow);
        }

        @JavascriptInterface
        public void openAppSettings() {
            runOnUiThread(MainActivity.this::launchAppSettings);
        }

        @JavascriptInterface
        public void vibrate(long ms) {
            try {
                Vibrator v = getVibrator();
                if (v == null || !v.hasVibrator()) {
                    return;
                }
                long duration = Math.max(1L, Math.min(500L, ms));
                v.vibrate(VibrationEffect.createOneShot(duration, VibrationEffect.DEFAULT_AMPLITUDE));
            } catch (Throwable ignored) {
            }
        }

        @JavascriptInterface
        public void vibratePattern(String csv) {
            if (csv == null || csv.trim().isEmpty()) {
                return;
            }
            try {
                Vibrator v = getVibrator();
                if (v == null || !v.hasVibrator()) {
                    return;
                }
                String[] parts = csv.split(",");
                // Web Vibration API starts with vibrate duration; Android createWaveform starts with delay.
                long[] timings = new long[parts.length + 1];
                timings[0] = 0L;
                for (int i = 0; i < parts.length; i++) {
                    long val = Long.parseLong(parts[i].trim());
                    timings[i + 1] = Math.max(1L, Math.min(500L, val));
                }
                v.vibrate(VibrationEffect.createWaveform(timings, -1));
            } catch (Throwable ignored) {
            }
        }

        /** Tuned feedback per gesture: detent, tick, confirm, heart, hold, warn, heavy. Unknown kinds play a tick. */
        @JavascriptInterface
        public void haptic(String kind) {
            playHaptic(kind);
        }

        @JavascriptInterface
        public void setSystemBarStyle(boolean dark) {
            runOnUiThread(() -> applySystemBarStyle(dark));
        }

        @JavascriptInterface
        public void setThemePreference(String pref) {
            if ("light".equals(pref) || "dark".equals(pref)) {
                prefs.edit().putString(KEY_THEME, pref).apply();
            }
        }

        @JavascriptInterface
        public void setVolumeKeysEnabled(boolean enabled) {
            volumeKeysEnabled = enabled;
            prefs.edit().putBoolean(KEY_VOLUME_KEYS, enabled).apply();
            if (!enabled) {
                mainHandler.post(MainActivity.this::stopVolumeRepeat);
            }
        }

        @JavascriptInterface
        public void setVolumeKeysActive(boolean active) {
            volumeKeysActive = active;
            if (!active) {
                mainHandler.post(MainActivity.this::stopVolumeRepeat);
            }
        }

        @JavascriptInterface
        public void rediscoverMac() {
            runOnUiThread(() -> restartDiscovery(false));
        }

        @JavascriptInterface
        public void rediscover() {
            runOnUiThread(() -> restartDiscovery(true));
        }
    }
}
