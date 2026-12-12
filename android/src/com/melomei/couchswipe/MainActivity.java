package com.melomei.couchswipe;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Insets;
import android.graphics.drawable.ColorDrawable;
import android.net.Uri;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.os.VibratorManager;
import android.provider.Settings;
import android.util.Log;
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
    // "system", "light" or "dark", mirrored from the page so launch paints the palette the page will use.
    private static final String KEY_THEME = "theme_pref";
    private static final int DEFAULT_PORT = 17890;
    private static final int REQ_CAMERA_PERMISSION = 1001;
    private static final int REQ_QR_SCAN = 1002;
    private static final long REDISCOVER_MIN_GAP_MS = 1200L;

    private static final String SERVICE_TYPE = "_http._tcp.";
    private static final int BG_LIGHT = 0xFFF7F6F3;
    private static final int BG_DARK = 0xFF0F0F12;
    private static final String LOCAL_ASSET_URL = "file:///android_asset/web/index.html";

    private SharedPreferences prefs;
    private FrameLayout root;
    private WebView webView;
    private UpdateManager updates;
    private boolean pageLoaded = false;
    private boolean pendingConfigPush = false;
    private String pendingNativePairRaw = null;
    private boolean cameraRationaleBeforeRequest = false;

    private NsdManager nsdManager;
    private WifiManager.MulticastLock multicastLock;
    private NsdManager.DiscoveryListener discoveryListener;
    private boolean discoveryActive = false;
    private String lastDiscoveredHost = "";
    private int lastDiscoveredPort = DEFAULT_PORT;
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
                if (pendingConfigPush) {
                    pendingConfigPush = false;
                    pushConfigToWebView();
                }
                if (pendingNativePairRaw != null) {
                    String pairRaw = pendingNativePairRaw;
                    pendingNativePairRaw = null;
                    deliverQrResultToWebView(pairRaw);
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
        root.addView(webView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));
        setContentView(root);
        configureWindow();
        applySystemBarStyle(resolveLaunchDark());

        registerBackHandler();
        handlePairingIntent(getIntent(), false);
        webView.loadUrl(LOCAL_ASSET_URL);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handlePairingIntent(intent, true);
    }

    private void configureWindow() {
        Window window = getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
        }
    }

    private boolean systemIsDark() {
        int night = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        return night == Configuration.UI_MODE_NIGHT_YES;
    }

    private boolean resolveLaunchDark() {
        String pref = prefs.getString(KEY_THEME, "system");
        if ("dark".equals(pref)) {
            return true;
        }
        if ("light".equals(pref)) {
            return false;
        }
        return systemIsDark();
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

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        // uiMode is handled in place; follow the system only while the page has no explicit theme.
        if ("system".equals(prefs.getString(KEY_THEME, "system"))) {
            applySystemBarStyle(systemIsDark());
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
        updates.onResume();
        startDiscovery();
    }

    @Override
    protected void onPause() {
        updates.onPause();
        stopDiscovery();
        if (webView != null) {
            webView.onPause();
        }
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        updates.close();
        stopDiscovery();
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

    private void startDiscovery() {
        if (nsdManager == null || discoveryActive) {
            return;
        }
        acquireMulticastLock();

        NsdManager.DiscoveryListener listener = new NsdManager.DiscoveryListener() {
            @Override
            public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                Log.w(TAG, "NSD startDiscoveryFailed code=" + errorCode);
                discoveryActive = false;
                releaseMulticastLock();
            }

            @Override
            public void onStopDiscoveryFailed(String serviceType, int errorCode) {
                Log.w(TAG, "NSD stopDiscoveryFailed code=" + errorCode);
                discoveryActive = false;
            }

            @Override
            public void onDiscoveryStarted(String regType) {
                Log.i(TAG, "NSD discovery started: " + regType);
            }

            @Override
            public void onServiceFound(NsdServiceInfo serviceInfo) {
                if (serviceInfo == null) {
                    return;
                }
                String rawName = serviceInfo.getServiceName();
                String decodedName = decodeDnsSdName(rawName);
                if (!matchesTargetService(decodedName)) {
                    return;
                }
                Log.i(TAG, "NSD matched service: " + decodedName);
                runOnUiThread(() -> resolveMatchedService(serviceInfo));
            }

            @Override
            public void onServiceLost(NsdServiceInfo serviceInfo) {
                if (serviceInfo != null) {
                    String decoded = decodeDnsSdName(serviceInfo.getServiceName());
                    if (matchesTargetService(decoded)) {
                        Log.i(TAG, "NSD service lost: " + decoded);
                    }
                }
            }

            @Override
            public void onDiscoveryStopped(String serviceType) {
                Log.i(TAG, "NSD discovery stopped: " + serviceType);
                discoveryActive = false;
            }
        };

        discoveryListener = listener;
        lastDiscoveryStartAt = SystemClock.elapsedRealtime();
        try {
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener);
            discoveryActive = true;
        } catch (Throwable t) {
            Log.w(TAG, "discoverServices threw: " + t.getMessage());
            discoveryListener = null;
            discoveryActive = false;
            releaseMulticastLock();
        }
    }

    private void restartDiscovery(boolean force) {
        String savedHost = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
        if (!lastDiscoveredHost.isEmpty() && !isLocalMdnsHost(lastDiscoveredHost)
                && (savedHost.isEmpty() || isLocalMdnsHost(savedHost))) {
            prefs.edit()
                    .putString(KEY_HOST, lastDiscoveredHost)
                    .putInt(KEY_PORT, lastDiscoveredPort)
                    .apply();
            pushConfigToWebView();
        }
        long now = SystemClock.elapsedRealtime();
        if (!force && discoveryActive && now - lastDiscoveryStartAt < REDISCOVER_MIN_GAP_MS) {
            return;
        }
        stopDiscovery();
        startDiscovery();
    }

    private void stopDiscovery() {
        unregisterAllServiceInfoCallbacks();
        resolveQueue.clear();
        resolvingLegacy = false;

        if (nsdManager != null && discoveryListener != null) {
            try {
                nsdManager.stopServiceDiscovery(discoveryListener);
            } catch (Throwable ignored) {
            }
        }
        discoveryListener = null;
        discoveryActive = false;
        releaseMulticastLock();
    }

    private void resolveMatchedService(NsdServiceInfo serviceInfo) {
        if (nsdManager == null || !discoveryActive) {
            return;
        }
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
                Log.i(TAG, "NSD resolved service lost");
            }

            @Override
            public void onServiceInfoCallbackUnregistered() {
            }
        };

        try {
            nsdManager.registerServiceInfoCallback(serviceInfo, getMainExecutor(), callback);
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
        if (resolvingLegacy || !discoveryActive || nsdManager == null) {
            return;
        }
        NsdServiceInfo next = resolveQueue.poll();
        if (next == null) {
            return;
        }
        resolvingLegacy = true;
        try {
            nsdManager.resolveService(next, new NsdManager.ResolveListener() {
                @Override
                public void onResolveFailed(NsdServiceInfo serviceInfo, int errorCode) {
                    Log.w(TAG, "NSD resolveFailed code=" + errorCode);
                    runOnUiThread(() -> {
                        resolvingLegacy = false;
                        pumpLegacyResolveQueue();
                    });
                }

                @Override
                public void onServiceResolved(NsdServiceInfo resolved) {
                    InetAddress host = resolved != null ? resolved.getHost() : null;
                    int port = resolved != null ? resolved.getPort() : 0;
                    runOnUiThread(() -> {
                        if (host != null && isUsableAddress(host) && port > 0) {
                            onDiscoveredEndpoint(host.getHostAddress(), port);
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
                && !addr.isMulticastAddress();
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

    static boolean isLocalMdnsHost(String host) {
        return PairingPayload.isLocalMdnsHost(host);
    }

    private void migrateLegacyLocalHostIfNeeded() {
        String savedHost = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
        if (!isLocalMdnsHost(savedHost)) {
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
        String cleanHost = PairingPayload.normalizeHost(host);
        if (cleanHost.isEmpty() || port <= 0 || port > 65535 || isLocalMdnsHost(cleanHost)) {
            return;
        }
        lastDiscoveredHost = cleanHost;
        lastDiscoveredPort = port;

        String prevHost = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
        int prevPort = prefs.getInt(KEY_PORT, DEFAULT_PORT);
        boolean wasLocal = isLocalMdnsHost(prevHost);
        if (prevHost.isEmpty() || wasLocal || !cleanHost.equals(prevHost) || port != prevPort) {
            prefs.edit()
                    .putString(KEY_HOST, cleanHost)
                    .putInt(KEY_PORT, port)
                    .apply();
            if (wasLocal) {
                Log.i(TAG, "Recovered Mac endpoint from .local via NSD: " + cleanHost + ":" + port);
            } else {
                Log.i(TAG, "Updated Mac endpoint via NSD: " + cleanHost + ":" + port);
            }
        } else {
            Log.i(TAG, "Confirmed Mac endpoint via NSD: " + cleanHost + ":" + port);
        }

        if (pageLoaded) {
            pushConfigToWebView();
        } else {
            pendingConfigPush = true;
        }
    }

    private void applyEndpointHost(String host, int port) {
        String normalized = PairingPayload.normalizeHost(host);
        if (normalized.isEmpty()) {
            return;
        }
        int validPort = (port > 0 && port <= 65535) ? port : DEFAULT_PORT;

        if (isLocalMdnsHost(normalized)) {
            String existing = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
            SharedPreferences.Editor editor = prefs.edit().putString(KEY_LOCAL_HOST, normalized);

            if (!lastDiscoveredHost.isEmpty() && !isLocalMdnsHost(lastDiscoveredHost)) {
                editor.putString(KEY_HOST, lastDiscoveredHost)
                        .putInt(KEY_PORT, lastDiscoveredPort)
                        .apply();
                Log.i(TAG, "Rejected .local overwrite (" + normalized + "); keeping NSD IP "
                        + lastDiscoveredHost + ":" + lastDiscoveredPort);
                pushConfigToWebView();
                return;
            }
            if (!existing.isEmpty() && !isLocalMdnsHost(existing)) {
                editor.apply();
                Log.i(TAG, "Rejected .local overwrite (" + normalized + "); keeping saved IP " + existing);
                return;
            }

            if (isLocalMdnsHost(existing)) {
                editor.remove(KEY_HOST);
            }
            editor.putInt(KEY_PORT, validPort).apply();
            Log.i(TAG, "Deferred .local host (" + normalized + ") to NSD discovery");
            runOnUiThread(() -> restartDiscovery(true));
            return;
        }

        prefs.edit()
                .putString(KEY_HOST, normalized)
                .putInt(KEY_PORT, validPort)
                .apply();
        Log.i(TAG, "Saved Mac endpoint: " + normalized + ":" + validPort);
    }

    /* ── QR pairing, camera permission & deep links ── */

    private void handlePairingIntent(Intent intent, boolean warm) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction())) {
            return;
        }
        Uri data = intent.getData();
        if (data == null || !"couchswipe".equalsIgnoreCase(data.getScheme())) {
            return;
        }
        PairingPayload payload = PairingPayload.parse(data.toString());
        intent.setData(null);
        if (payload != null) {
            applyNativePairingPayload(payload, warm);
        }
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
            String raw = data.getStringExtra(QrScannerActivity.EXTRA_RAW_RESULT);
            PairingPayload payload = PairingPayload.parse(raw);
            if (payload != null) {
                applyNativePairingPayload(payload, true);
            } else {
                notifyQrError("invalid_qr", "这不是「躺刷」配对二维码");
            }
            return;
        }
        String reason = data != null ? data.getStringExtra(QrScannerActivity.EXTRA_ERROR_REASON) : null;
        String message = data != null ? data.getStringExtra(QrScannerActivity.EXTRA_ERROR_MESSAGE) : null;
        notifyQrError(reason != null ? reason : "cancelled", message != null ? message : "");
    }

    private void applyNativePairingPayload(PairingPayload payload, boolean vibrateConfirm) {
        if (!payload.token.isEmpty()) {
            prefs.edit().putString(KEY_TOKEN, payload.token).apply();
        }
        if (!payload.host.isEmpty()) {
            applyEndpointHost(payload.host, payload.port);
        } else {
            String savedHost = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
            if (savedHost.isEmpty() || isLocalMdnsHost(savedHost)) {
                runOnUiThread(() -> restartDiscovery(false));
            }
        }
        if (vibrateConfirm) {
            playHaptic("confirm");
        }
        deliverQrResultToWebView(payload.raw);
    }

    private void deliverQrResultToWebView(String raw) {
        if (raw == null || raw.isEmpty()) {
            return;
        }
        runOnUiThread(() -> {
            if (webView == null || !pageLoaded) {
                pendingNativePairRaw = raw;
                return;
            }
            String jsArg = JSONObject.quote(raw);
            webView.evaluateJavascript(
                    "window.__onNativeQrResult && window.__onNativeQrResult(" + jsArg + ");",
                    null
            );
        });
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

    private String buildConfigJson() {
        String savedHost = PairingPayload.normalizeHost(prefs.getString(KEY_HOST, ""));
        String localHost = PairingPayload.normalizeHost(prefs.getString(KEY_LOCAL_HOST, ""));
        int port = prefs.getInt(KEY_PORT, DEFAULT_PORT);
        if (port <= 0 || port > 65535) {
            port = DEFAULT_PORT;
        }
        String token = prefs.getString(KEY_TOKEN, "");

        String chosenHost = "";
        int chosenPort = port;
        if (!savedHost.isEmpty() && !isLocalMdnsHost(savedHost)) {
            chosenHost = savedHost;
        } else if (!lastDiscoveredHost.isEmpty() && !isLocalMdnsHost(lastDiscoveredHost)) {
            chosenHost = lastDiscoveredHost;
            chosenPort = lastDiscoveredPort;
        }

        String baseUrl = "";
        if (!chosenHost.isEmpty()) {
            baseUrl = "http://" + PairingPayload.formatUrlHost(chosenHost) + ":" + chosenPort;
        }

        JSONObject obj = new JSONObject();
        try {
            obj.put("baseUrl", baseUrl);
            obj.put("host", chosenHost);
            obj.put("localHost", localHost);
            obj.put("port", chosenPort);
            obj.put("token", token == null ? "" : token.trim());
        } catch (Throwable ignored) {
        }
        return obj.toString();
    }

    private void pushConfigToWebView() {
        runOnUiThread(() -> {
            if (webView == null || !pageLoaded) {
                pendingConfigPush = true;
                return;
            }
            String jsArg = JSONObject.quote(buildConfigJson());
            webView.evaluateJavascript(
                    "window.__applyNativeRemoteConfig && window.__applyNativeRemoteConfig(" + jsArg + ");",
                    null
            );
        });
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
        public void saveToken(String token) {
            if (token == null) {
                return;
            }
            String trimmed = token.trim();
            if (!trimmed.isEmpty()) {
                prefs.edit().putString(KEY_TOKEN, trimmed).apply();
            }
        }

        @JavascriptInterface
        public void saveHost(String host, int port) {
            applyEndpointHost(host, port);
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
            if ("system".equals(pref) || "light".equals(pref) || "dark".equals(pref)) {
                prefs.edit().putString(KEY_THEME, pref).apply();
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
