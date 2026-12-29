package com.melomei.couchswipe;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.net.*;
import android.net.nsd.*;
import android.net.wifi.WifiManager;
import android.os.*;
import android.provider.Settings;
import android.util.Log;
import android.view.*;
import android.webkit.*;
import android.widget.FrameLayout;
import android.window.*;
import org.json.JSONObject;
import java.net.*;
import java.util.*;
import java.util.function.Consumer;
import static android.os.VibrationEffect.*;
import static android.os.VibrationEffect.Composition.*;

public final class MainActivity extends Activity {
    private static final String TAG = "CouchSwipe";
    private static final int REQ_CAMERA = 1001, REQ_QR = 1002, SPLASH_FADE_MS = 160, PAGE_FRAME_WINDOW = 8, SHADER_FRAME_MS = 100;

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Runnable deferredResume = this::onDeferredResume, volRepeat = this::tickVolumeRepeat;
    private final boolean[] volOwned = new boolean[2];
    private final Queue<NsdServiceInfo> resolveQueue = new ArrayDeque<>();
    private final Queue<MotionEvent> earlyTouches = new ArrayDeque<>();
    private SharedPreferences prefs;
    private SharedPreferences.Editor pendingEndpoint;
    private FrameLayout root;
    private WebView webView;
    private UpdateManager updates;
    private NsdManager nsd;
    private WifiManager.MulticastLock multicastLock;
    private WifiManager.WifiLock wifiLock;
    private NsdManager.DiscoveryListener discoveryListener;
    private Object backCallback;
    private View splash;
    private String pendingPairCandidate;
    private volatile String cachedVersion, discoveredBaseUrl = "";
    private volatile boolean volumeKeysEnabled = true, volumeKeysActive;
    private boolean pageLoaded, pageOnScreen, foreground, cameraRationaleBefore, resolving;
    private int activeVolDir;
    private long lastDiscoveryStartAt;

    static Object bindBack(Activity a, Runnable action) {
        if (Build.VERSION.SDK_INT < 33) return null;
        OnBackInvokedCallback cb = action::run;
        a.getOnBackInvokedDispatcher().registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, cb);
        return cb;
    }
    static void unbindBack(Activity a, Object cb) {
        if (Build.VERSION.SDK_INT >= 33 && cb != null) a.getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback((OnBackInvokedCallback) cb);
    }

    @Override @SuppressLint("SetJavaScriptEnabled") @SuppressWarnings("deprecation")
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = getSharedPreferences("couchswipe", MODE_PRIVATE);
        volumeKeysEnabled = prefs.getBoolean("volume_keys_enabled", true);
        Window window = getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        holdSplashUntilPageOnScreen();
        root = new FrameLayout(this);
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((v, in) -> {
                Insets b = in.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                v.setPadding(b.left, b.top, b.right, b.bottom);
                return WindowInsets.CONSUMED;
            });
        }
        webView = new WebView(this);
        webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
        webView.setVerticalScrollBarEnabled(false);
        webView.setHorizontalScrollBarEnabled(false);
        WebSettings s = webView.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setAllowFileAccess(true);
        s.setAllowFileAccessFromFileURLs(true);
        s.setAllowUniversalAccessFromFileURLs(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setSupportZoom(false);
        s.setCacheMode(WebSettings.LOAD_NO_CACHE);
        webView.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest req) {
                return req == null || req.getUrl() == null || !"file".equals(req.getUrl().getScheme());
            }
        });
        webView.addJavascriptInterface(this, "AndroidRemote");
        webView.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> updateVolumeEdgeExclusion());
        root.addView(webView);
        setContentView(root);
        setSystemBarStyle(!prefersLight());
        webView.loadUrl("file:///android_asset/web/index.html");
        backCallback = bindBack(this, this::onBackPressed);
        handlePairingIntent(getIntent());
    }

    private boolean prefersLight() { return "light".equals(prefs.getString("theme_pref", "dark")); }

    // The system drops its splash at the window's first frame, long before the page has one. Kept until then, the icon hands over to the
    // remote with no blank window in between.
    private void holdSplashUntilPageOnScreen() {
        if (Build.VERSION.SDK_INT < 31) return;
        getSplashScreen().setOnExitAnimationListener(view -> {
            splash = view;
            if (pageOnScreen) fadeSplash();
        });
    }

    private void fadeSplash() {
        if (splash == null) return;
        View leaving = splash;
        splash = null;
        leaving.animate().alpha(0f).setDuration(SPLASH_FADE_MS).withEndAction(() -> ((SplashScreenView) leaving).remove());
    }

    // WebView drops touches until the page has painted, and its first frame blocks this thread while shaders compile: a finger that lands
    // meanwhile would be lost, or be cut in two and read as a long press. The whole gesture waits here and reaches the page in one piece.
    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        if (pageOnScreen) return super.dispatchTouchEvent(event);
        earlyTouches.add(MotionEvent.obtain(event));
        return true;
    }

    private void onPageOnScreen() {
        if (pageOnScreen) return;
        pageOnScreen = true;
        evalJs("__onPageOnScreen", String.valueOf(splash != null));
        fadeSplash();
        for (MotionEvent event; (event = earlyTouches.poll()) != null; event.recycle()) super.dispatchTouchEvent(event);
    }

    // The page's script has run and its callbacks exist; anything sent earlier would be lost.
    @JavascriptInterface public void pageReady() {
        runOnUiThread(() -> {
            if (webView == null) return;
            pageLoaded = true;
            updates().publish();
            if (!discoveredBaseUrl.isEmpty()) evalJs("__applyNativeRemoteConfig", "{baseUrl:" + JSONObject.quote(discoveredBaseUrl) + "}");
            if (pendingPairCandidate != null) { evalJs("__onNativeQrResult", pendingPairCandidate); pendingPairCandidate = null; }
            webView.postVisualStateCallback(0, new WebView.VisualStateCallback() {
                @Override public void onComplete(long requestId) { followPageFrame(PAGE_FRAME_WINDOW, SystemClock.uptimeMillis()); }
            });
        });
    }

    // WebView accepts the page's state a varying few frames before it draws it. On a cold start that draw gives itself away by how long its
    // shaders hold it up; with the shaders still in memory no frame is long, and the page is up within the window.
    private void followPageFrame(int framesLeft, long previousFrameAt) {
        afterNextFrame(() -> {
            long now = SystemClock.uptimeMillis();
            if (framesLeft == 0 || now - previousFrameAt >= SHADER_FRAME_MS) onPageOnScreen();
            else followPageFrame(framesLeft - 1, now);
        });
    }

    private void afterNextFrame(Runnable action) {
        if (webView == null) return;
        if (Build.VERSION.SDK_INT >= 29) webView.getViewTreeObserver().registerFrameCommitCallback(() -> mainHandler.post(action));
        else webView.postOnAnimation(() -> mainHandler.post(action));
        webView.invalidate();
    }

    @Override protected void onNewIntent(Intent intent) { super.onNewIntent(intent); setIntent(intent); handlePairingIntent(intent); }

    private UpdateManager updates() {
        if (updates == null) updates = new UpdateManager(this, getAppVersion(), json -> runOnUiThread(() ->
                evalJs("__onNativeUpdateState", json.replace("\u2028", "\\u2028").replace("\u2029", "\\u2029"))));
        return updates;
    }

    private void evalJs(String fn, String argsJs) {
        if (webView != null && pageLoaded) webView.evaluateJavascript("window." + fn + " && window." + fn + "(" + argsJs + ");", null);
    }

    @Override @SuppressWarnings("deprecation")
    public void onBackPressed() {
        if (webView == null || !pageLoaded) { finish(); return; }
        webView.evaluateJavascript(
                "(function(){ return Boolean(window.__handleNativeBack && window.__handleNativeBack()); })()",
                val -> { if (!"true".equals(val)) finish(); });
    }

    private void onDeferredResume() {
        if (!foreground) return;
        String legacy = PairingPayload.normalizeHost(prefs.getString("host", ""));
        if (PairingPayload.isLocalMdnsHost(legacy)) {
            var ed = prefs.edit().remove("host");
            if (PairingPayload.normalizeHost(prefs.getString("local_host", "")).isEmpty()) ed.putString("local_host", legacy);
            ed.apply();
        }
        if (nsd == null) nsd = getSystemService(NsdManager.class);
        syncRadioLocks();
        updates().onResume();
        startDiscovery(false);
    }

    @Override protected void onResume() {
        super.onResume();
        if (webView != null) webView.onResume();
        foreground = true;
        mainHandler.removeCallbacks(deferredResume);
        mainHandler.post(deferredResume);
    }

    @Override protected void onPause() {
        foreground = false;
        mainHandler.removeCallbacks(deferredResume);
        stopVolumeRepeat();
        if (updates != null) updates.onPause();
        endDiscovery(true);
        if (webView != null) webView.onPause();
        super.onPause();
    }

    @Override public void onWindowFocusChanged(boolean hasFocus) { super.onWindowFocusChanged(hasFocus); if (!hasFocus) stopVolumeRepeat(); }

    @Override protected void onDestroy() {
        foreground = false;
        mainHandler.removeCallbacksAndMessages(null);
        if (updates != null) updates.close();
        endDiscovery(true);
        unbindBack(this, backCallback);
        backCallback = null;
        if (webView != null) {
            webView.removeJavascriptInterface("AndroidRemote");
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }

    @SuppressWarnings("deprecation")
    private void updateVolumeEdgeExclusion() {
        if (Build.VERSION.SDK_INT < 29 || webView == null) return;
        int w = webView.getWidth(), h = webView.getHeight();
        WindowInsets in = webView.getRootWindowInsets();
        int strip = in == null ? 0 : (Build.VERSION.SDK_INT >= 30
                ? in.getInsets(WindowInsets.Type.systemGestures()).right : in.getSystemGestureInsets().right);
        if (w == 0 || h == 0 || strip == 0) { webView.setSystemGestureExclusionRects(Collections.emptyList()); return; }
        int band = Math.min(h, (int) (200 * getResources().getDisplayMetrics().density)), top = (h - band) / 2;
        webView.setSystemGestureExclusionRects(Collections.singletonList(new Rect(w - strip, top, w, top + band)));
    }

    @SuppressWarnings("deprecation")
    private void syncRadioLocks() {
        boolean wantWifi = foreground, wantMcast = foreground && discoveryListener != null;
        WifiManager wm = (wantWifi && wifiLock == null) || (wantMcast && multicastLock == null)
                ? getApplicationContext().getSystemService(WifiManager.class) : null;
        if (wm != null && wantWifi && wifiLock == null) {
            int mode = Build.VERSION.SDK_INT >= 29
                    ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY : WifiManager.WIFI_MODE_FULL_HIGH_PERF;
            (wifiLock = wm.createWifiLock(mode, "com.melomei.couchswipe.remote")).setReferenceCounted(false);
        }
        if (wm != null && wantMcast && multicastLock == null) {
            (multicastLock = wm.createMulticastLock("com.melomei.couchswipe.nsd")).setReferenceCounted(false);
        }
        try { if (wifiLock != null && wantWifi != wifiLock.isHeld()) { if (wantWifi) wifiLock.acquire(); else wifiLock.release(); } }
        catch (Throwable ignored) {}
        try { if (multicastLock != null && wantMcast != multicastLock.isHeld()) { if (wantMcast) multicastLock.acquire(); else multicastLock.release(); } }
        catch (Throwable ignored) {}
    }

    private boolean canInterceptVolume() {
        return foreground && hasWindowFocus() && pageLoaded && webView != null && volumeKeysEnabled && volumeKeysActive;
    }

    private void tickVolumeRepeat() {
        if (activeVolDir == 0 || !canInterceptVolume()) { stopVolumeRepeat(); return; }
        evalJs("__onNativeVolumeKey", activeVolDir + ",true");
        mainHandler.postDelayed(volRepeat, 110L);
    }

    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        if (event == null) return false;
        int code = event.getKeyCode();
        if (code != KeyEvent.KEYCODE_VOLUME_UP && code != KeyEvent.KEYCODE_VOLUME_DOWN) return super.dispatchKeyEvent(event);
        int idx = code == KeyEvent.KEYCODE_VOLUME_UP ? 1 : 0, dir = idx == 1 ? 1 : -1, action = event.getAction();
        if (action == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
            if (!(volOwned[idx] = canInterceptVolume())) return super.dispatchKeyEvent(event);
            activeVolDir = dir;
            evalJs("__onNativeVolumeKey", dir + ",false");
            mainHandler.removeCallbacks(volRepeat);
            mainHandler.postDelayed(volRepeat, 280L);
            return true;
        }
        boolean owned = volOwned[idx];
        if (action == KeyEvent.ACTION_UP) {
            volOwned[idx] = false;
            if (owned && dir == activeVolDir) stopVolumeRepeat();
        }
        return owned || super.dispatchKeyEvent(event);
    }

    private void stopVolumeRepeat() {
        activeVolDir = 0;
        mainHandler.removeCallbacks(volRepeat);
        evalJs("__onNativeVolumeKeyStop", "");
    }

    private void inDiscovery(NsdManager.DiscoveryListener owner, Runnable action) {
        runOnUiThread(() -> { if (owner == discoveryListener && foreground) action.run(); });
    }

    private void startDiscovery(boolean force) {
        if (!foreground) return;
        if (nsd == null) nsd = getSystemService(NsdManager.class);
        if (nsd == null) return;
        if (discoveryListener != null) {
            if (!force && SystemClock.elapsedRealtime() - lastDiscoveryStartAt < 1200L) return;
            endDiscovery(true);
        }
        discoveryListener = new NsdManager.DiscoveryListener() {
            private void fail() { inDiscovery(this, () -> endDiscovery(false)); }
            @Override public void onStartDiscoveryFailed(String t, int e) { fail(); }
            @Override public void onStopDiscoveryFailed(String t, int e) { fail(); }
            @Override public void onDiscoveryStarted(String t) {}
            @Override public void onDiscoveryStopped(String t) { fail(); }
            @Override public void onServiceFound(NsdServiceInfo info) {
                inDiscovery(this, () -> { if (isTargetService(info)) { resolveQueue.add(info); pumpResolve(); } });
            }
            @Override public void onServiceLost(NsdServiceInfo info) {
                inDiscovery(this, () -> { if (isTargetService(info)) discoveredBaseUrl = ""; });
            }
        };
        syncRadioLocks();
        lastDiscoveryStartAt = SystemClock.elapsedRealtime();
        try { nsd.discoverServices("_http._tcp.", NsdManager.PROTOCOL_DNS_SD, discoveryListener); }
        catch (RuntimeException ex) { Log.w(TAG, "Unable to start NSD", ex); endDiscovery(false); }
    }

    private void endDiscovery(boolean requestStop) {
        var prev = discoveryListener;
        discoveryListener = null;
        discoveredBaseUrl = "";
        resolveQueue.clear();
        resolving = false;
        if (requestStop && prev != null && nsd != null) {
            try { nsd.stopServiceDiscovery(prev); } catch (RuntimeException ignored) {}
        }
        syncRadioLocks();
    }

    @SuppressWarnings("deprecation")
    private void pumpResolve() {
        if (resolving || discoveryListener == null || nsd == null || resolveQueue.isEmpty()) return;
        var owner = discoveryListener;
        resolving = true;
        try {
            nsd.resolveService(resolveQueue.poll(), new NsdManager.ResolveListener() {
                @Override public void onResolveFailed(NsdServiceInfo s, int err) {
                    inDiscovery(owner, () -> { resolving = false; pumpResolve(); });
                }
                @Override public void onServiceResolved(NsdServiceInfo res) {
                    inDiscovery(owner, () -> { applyResolved(res); resolving = false; pumpResolve(); });
                }
            });
        } catch (Throwable t) { resolving = false; }
    }

    @SuppressWarnings("deprecation")
    private void applyResolved(NsdServiceInfo res) {
        if (res == null || !PairingPayload.isValidPort(res.getPort())) return;
        List<InetAddress> addrs = Build.VERSION.SDK_INT >= 34
                ? res.getHostAddresses() : Collections.singletonList(res.getHost());
        InetAddress best = null;
        for (InetAddress a : addrs) {
            if (a == null || a.isLoopbackAddress() || a.isLinkLocalAddress() || a.isAnyLocalAddress()
                    || a.isMulticastAddress() || !PairingPayload.isDirectHost(a.getHostAddress())) continue;
            if (a instanceof Inet4Address) { best = a; break; }
            if (best == null) best = a;
        }
        if (best != null) {
            discoveredBaseUrl = "http://" + PairingPayload.formatUrlHost(best.getHostAddress()) + ":" + res.getPort();
            evalJs("__applyNativeRemoteConfig", "{baseUrl:" + JSONObject.quote(discoveredBaseUrl) + "}");
        }
    }

    private static boolean isTargetService(NsdServiceInfo info) {
        String name = info == null ? null : info.getServiceName();
        return name != null && (name.contains("CouchSwipe") || name.contains("躺刷")
                || name.contains("\\232\\186\\186\\229\\136\\183"));
    }

    private void handlePairingIntent(Intent intent) {
        Uri data = intent != null && Intent.ACTION_VIEW.equals(intent.getAction()) ? intent.getData() : null;
        if (data == null || !"couchswipe".equalsIgnoreCase(data.getScheme())) return;
        PairingPayload payload = PairingPayload.parse(data.toString());
        intent.setData(null);
        deliverPairCandidate(payload == null ? "null" : payload.toJson());
    }

    @Override public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode != REQ_CAMERA) return;
        if (grantResults != null && grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            startQrScan();
            return;
        }
        boolean perm = !shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)
                && (prefs.getBoolean("camera_perm_asked", false) || cameraRationaleBefore);
        prefs.edit().putBoolean("camera_perm_asked", true).apply();
        notifyQrError(perm ? "permission_permanently_denied" : "permission_denied",
                perm ? "相机权限已被关闭，请在系统设置中开启，或使用下方手动粘贴" : "开启相机权限后即可扫码配对");
    }

    @Override @SuppressWarnings("deprecation")
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != REQ_QR) return;
        if (resultCode == RESULT_OK && data != null) {
            String c = data.getStringExtra(QrScannerActivity.EXTRA_PAIR_CANDIDATE);
            deliverPairCandidate(c == null ? "null" : c);
        } else {
            String r = data == null ? null : data.getStringExtra(QrScannerActivity.EXTRA_ERROR_REASON);
            String m = data == null ? null : data.getStringExtra(QrScannerActivity.EXTRA_ERROR_MESSAGE);
            notifyQrError(r != null ? r : "cancelled", m != null ? m : "");
        }
    }

    private void deliverPairCandidate(String json) {
        if (webView == null || !pageLoaded) pendingPairCandidate = json;
        else evalJs("__onNativeQrResult", json);
    }
    private void notifyQrError(String reason, String msg) {
        evalJs("__onNativeQrError", JSONObject.quote(reason) + "," + JSONObject.quote(msg));
    }

    private String savedBaseUrl() {
        String host = PairingPayload.normalizeHost(prefs.getString("host", ""));
        int port = prefs.getInt("port", PairingPayload.DEFAULT_PORT);
        if (!PairingPayload.isDirectHost(host) || !PairingPayload.isValidPort(port)) return "";
        return ("https".equals(prefs.getString("scheme", "")) ? "https://" : "http://")
                + PairingPayload.formatUrlHost(host) + ":" + port;
    }

    private void withVibrator(Consumer<Vibrator> action) {
        try {
            Vibrator v = Build.VERSION.SDK_INT >= 31
                    ? getSystemService(VibratorManager.class).getDefaultVibrator() : getSystemService(Vibrator.class);
            if (v != null && v.hasVibrator()) action.accept(v);
        } catch (Throwable ignored) {}
    }

    private static void fireHaptic(Vibrator v, int prim, float s1, float s2, int delay,
                                   int predef, int ms, int amp, long[] wave) {
        if (Build.VERSION.SDK_INT >= 31 && prim >= 0 && v.areAllPrimitivesSupported(prim)) {
            var c = startComposition().addPrimitive(prim, s1, 0);
            if (s2 > 0f) c.addPrimitive(prim, s2, delay);
            v.vibrate(c.compose());
        } else if (Build.VERSION.SDK_INT >= 29 && predef >= 0) v.vibrate(createPredefined(predef));
        else if (wave != null) v.vibrate(createWaveform(wave, -1));
        else v.vibrate(createOneShot(ms, v.hasAmplitudeControl() ? amp : DEFAULT_AMPLITUDE));
    }

    @JavascriptInterface public void checkAppUpdate(boolean manual) { runOnUiThread(() -> updates().checkAppUpdate(manual)); }
    @JavascriptInterface public void downloadAndInstallUpdate() { runOnUiThread(() -> updates().downloadAndInstallUpdate()); }
    @JavascriptInterface public void openReleasePage(String url) { runOnUiThread(() -> updates().openReleasePage(url)); }
    @JavascriptInterface public String getAppVersion() {
        if (cachedVersion != null) return cachedVersion;
        try { return cachedVersion = getPackageManager().getPackageInfo(getPackageName(), 0).versionName; }
        catch (PackageManager.NameNotFoundException e) { throw new IllegalStateException(e); }
    }
    @JavascriptInterface public String getConfigJson() {
        String tok = prefs.getString("token", "");
        return "{\"baseUrl\":" + JSONObject.quote(savedBaseUrl()) + ",\"token\":"
                + JSONObject.quote(PairingPayload.isValidToken(tok) ? tok : "")
                + ",\"volumeKeysEnabled\":" + volumeKeysEnabled + "}";
    }
    @JavascriptInterface public String parsePairing(String raw) {
        PairingPayload p = PairingPayload.parse(raw);
        return p == null ? "null" : p.toJson();
    }
    @JavascriptInterface public String getPairingBaseUrl() {
        String saved = savedBaseUrl();
        return saved.isEmpty() ? discoveredBaseUrl : saved;
    }
    @JavascriptInterface public boolean saveHost(String host, int port, String scheme, String localHost) {
        pendingEndpoint = null;
        if (!PairingPayload.isDirectHost(host) || !PairingPayload.isValidPort(port)
                || !("http".equals(scheme) || "https".equals(scheme))) return false;
        pendingEndpoint = prefs.edit().putString("host", host).putInt("port", port).putString("scheme", scheme);
        if (PairingPayload.isLocalMdnsHost(localHost)) pendingEndpoint.putString("local_host", localHost);
        return true;
    }
    @JavascriptInterface public boolean saveToken(String token) {
        var ed = pendingEndpoint;
        pendingEndpoint = null;
        if (ed == null || !PairingPayload.isValidToken(token)) return false;
        ed.putString("token", token).apply();
        return true;
    }
    @JavascriptInterface public boolean canScanQr() { return true; }
    @JavascriptInterface @SuppressWarnings("deprecation") public void startQrScan() {
        runOnUiThread(() -> {
            if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                try { startActivityForResult(new Intent(this, QrScannerActivity.class), REQ_QR); }
                catch (Throwable t) { notifyQrError("scanner_unavailable", "无法打开扫码界面，请改用手动粘贴"); }
            } else {
                cameraRationaleBefore = shouldShowRequestPermissionRationale(Manifest.permission.CAMERA);
                requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA);
            }
        });
    }
    @JavascriptInterface public void openAppSettings() {
        runOnUiThread(() -> {
            try { startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", getPackageName(), null)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); }
            catch (Throwable ignored) {}
        });
    }
    @JavascriptInterface public void vibrate(long ms) {
        withVibrator(v -> v.vibrate(createOneShot(Math.max(1L, Math.min(500L, ms)), DEFAULT_AMPLITUDE)));
    }
    @JavascriptInterface public void vibratePattern(String csv) {
        if (csv == null || csv.trim().isEmpty()) return;
        withVibrator(v -> {
            String[] parts = csv.split(",");
            long[] timings = new long[parts.length + 1];
            for (int i = 0; i < parts.length; i++) timings[i + 1] = Math.max(1L, Math.min(500L, Long.parseLong(parts[i].trim())));
            v.vibrate(createWaveform(timings, -1));
        });
    }
    @JavascriptInterface public void haptic(String kind) {
        withVibrator(v -> {
            switch (kind == null ? "tick" : kind) {
                case "detent": fireHaptic(v, PRIMITIVE_LOW_TICK, 0.7f, 0f, 0, EFFECT_TICK, 5, 60, null); break;
                case "tick": fireHaptic(v, PRIMITIVE_TICK, 0.55f, 0f, 0, EFFECT_TICK, 8, 100, null); break;
                case "confirm": fireHaptic(v, PRIMITIVE_CLICK, 0.7f, 0f, 0, EFFECT_CLICK, 14, 150, null); break;
                case "heart": fireHaptic(v, PRIMITIVE_CLICK, 0.55f, 0.9f, 70, EFFECT_DOUBLE_CLICK, 0, 0, new long[]{0, 10, 50, 14}); break;
                case "hold": fireHaptic(v, PRIMITIVE_THUD, 0.6f, 0f, 0, EFFECT_HEAVY_CLICK, 22, 200, null); break;
                case "warn": fireHaptic(v, PRIMITIVE_CLICK, 0.5f, 0.5f, 90, -1, 0, 0, new long[]{0, 24, 60, 24}); break;
                case "heavy": fireHaptic(v, PRIMITIVE_THUD, 0.9f, 0.9f, 70, EFFECT_HEAVY_CLICK, 0, 0, new long[]{0, 30, 50, 30}); break;
                default: fireHaptic(v, -1, 0f, 0f, 0, -1, 8, 100, null); break;
            }
        });
    }
    @JavascriptInterface @SuppressWarnings("deprecation") public void setSystemBarStyle(boolean dark) {
        runOnUiThread(() -> {
            int bg = getColor(dark ? R.color.bg_dark : R.color.bg_light);
            Window w = getWindow();
            View decor = w.getDecorView();
            decor.setBackgroundColor(bg);
            w.setStatusBarColor(bg);
            w.setNavigationBarColor(bg);
            root.setBackgroundColor(bg);
            if (webView != null) webView.setBackgroundColor(bg);
            if (Build.VERSION.SDK_INT >= 30) {
                WindowInsetsController ctrl = w.getInsetsController();
                int bars = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                        | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                if (ctrl != null) ctrl.setSystemBarsAppearance(dark ? 0 : bars, bars);
            } else {
                int light = View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
                int flags = decor.getSystemUiVisibility();
                decor.setSystemUiVisibility(dark ? (flags & ~light) : (flags | light));
            }
        });
    }
    @JavascriptInterface public void setThemePreference(String pref) {
        if (!"light".equals(pref) && !"dark".equals(pref)) return;
        prefs.edit().putString("theme_pref", pref).apply();
        // The splash is drawn before any code runs, so the system has to remember which palette the next launch opens in.
        if (Build.VERSION.SDK_INT >= 31) runOnUiThread(() -> getSplashScreen().setSplashScreenTheme(
                prefersLight() ? R.style.Theme_CouchSwipe_LightSplash : R.style.Theme_CouchSwipe));
    }
    @JavascriptInterface public void setVolumeKeysEnabled(boolean enabled) {
        volumeKeysEnabled = enabled;
        prefs.edit().putBoolean("volume_keys_enabled", enabled).apply();
        if (!enabled) mainHandler.post(this::stopVolumeRepeat);
    }
    @JavascriptInterface public void setVolumeKeysActive(boolean active) {
        volumeKeysActive = active;
        if (!active) mainHandler.post(this::stopVolumeRepeat);
    }
    @JavascriptInterface public void rediscoverMac() { runOnUiThread(() -> startDiscovery(false)); }
    @JavascriptInterface public void rediscover() { runOnUiThread(() -> startDiscovery(true)); }
}
