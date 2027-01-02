package com.melomei.couchswipe;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.media.AudioAttributes;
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
import java.util.function.Function;
import static android.os.VibrationEffect.*;
import static android.os.VibrationEffect.Composition.*;

public final class MainActivity extends Activity {
    private static final String TAG = "CouchSwipe";
    private static final int REQ_CAMERA = 1001, REQ_QR = 1002;
    private static final int SPLASH_FADE_MS = 150, POST_VISUAL_FRAMES = 1;
    private static final long SPLASH_WATCHDOG_MS = 1200L, WIFI_DEBOUNCE_MS = 160L;
    private static final long RESOLVE_TIMEOUT_MS = 3000L, REDISCOVER_LEASE_MS = 10_000L;
    private static final long DISCONNECTED_KEEP_ON_MS = 3 * 60_000L, CONNECTED_IDLE_KEEP_ON_MS = 45 * 60_000L;
    private static final AudioAttributes TOUCH_AUDIO_ATTRS = new AudioAttributes.Builder()
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
            .build();

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Runnable deferredResume = this::onDeferredResume;
    private final Runnable splashWatchdog = this::onPageOnScreen;
    private final Runnable volRepeat = this::tickVolumeRepeat;
    private final Runnable wifiDebounceTask = this::applyWifiChange;
    private final Runnable discoveryLeaseTask = this::checkDiscoveryLease;
    private final Runnable screenKeepOnWatchdog = this::syncKeepScreenOn;
    private final boolean[] volOwned = new boolean[2];
    private final Queue<NsdServiceInfo> resolveQueue = new ArrayDeque<>();
    private final ArrayDeque<MotionEvent> earlyTouches = new ArrayDeque<>();
    private final Map<String, String> discoveredServices = new LinkedHashMap<>();
    private final Map<String, Object> serviceInfoCallbacks = new HashMap<>();
    private final Map<Network, String> activeWifiNetworks = new HashMap<>();

    private SharedPreferences prefs;
    private SharedPreferences.Editor pendingEndpoint;
    private FrameLayout root;
    private WebView webView;
    private UpdateManager updates;
    private ConnectivityManager connectivity;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private NsdManager nsd;
    private WifiManager.MulticastLock multicastLock;
    private WifiManager.WifiLock wifiLock;
    private NsdManager.DiscoveryListener discoveryListener;
    private Object activeResolveListener;
    private Object backCallback;
    private View splash;
    private String pendingPairCandidate;
    private String insetsJson = "{\"top\":0,\"right\":0,\"bottom\":0,\"left\":0,\"ime\":0}";
    private String appliedWifiSig = "";
    private String discoveredServiceName = "";
    private volatile String cachedVersion, discoveredBaseUrl = "";
    private volatile boolean volumeKeysEnabled = true, volumeKeysActive;
    private boolean pageLoaded, pageOnScreen, foreground, cameraRationaleBefore;
    private boolean resolving, resolveRestartBudget = true;
    private boolean wifiInitialized, wifiAvailable = true;
    private boolean linkConnected, webKeepScreenOn = true, keepScreenOnApplied = true;
    private boolean railCovered, touchInFlight, dropCurrentEarlyGesture;
    private int activeVolDir, resolveGen, insetTopPx, insetBottomPx;
    private long lastDiscoveryStartAt, forceDiscoverUntilMs, lastInteractionAt;

    static Object bindBack(Activity a, Runnable action) {
        if (Build.VERSION.SDK_INT < 33) return null;
        OnBackInvokedCallback cb = action::run;
        a.getOnBackInvokedDispatcher().registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, cb);
        return cb;
    }

    static void unbindBack(Activity a, Object cb) {
        if (Build.VERSION.SDK_INT >= 33 && cb != null) {
            a.getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback((OnBackInvokedCallback) cb);
        }
    }

    @SuppressWarnings("deprecation")
    static void vibrateTouch(Context ctx, Function<Vibrator, VibrationEffect> effectFactory) {
        if (ctx == null || effectFactory == null) return;
        try {
            Vibrator v = Build.VERSION.SDK_INT >= 31
                    ? ctx.getSystemService(VibratorManager.class).getDefaultVibrator()
                    : ctx.getSystemService(Vibrator.class);
            if (v == null || !v.hasVibrator()) return;
            VibrationEffect effect = effectFactory.apply(v);
            if (effect == null) return;
            if (Build.VERSION.SDK_INT >= 33) {
                v.vibrate(effect, VibrationAttributes.createForUsage(VibrationAttributes.USAGE_TOUCH));
            } else {
                v.vibrate(effect, TOUCH_AUDIO_ATTRS);
            }
        } catch (Throwable ignored) {}
    }

    static void hapticConfirm(Context ctx) {
        vibrateTouch(ctx, v -> buildHapticEffect(v, PRIMITIVE_CLICK, 0.75f, 0f, 0, EFFECT_CLICK, 14, 160, null));
    }

    private static VibrationEffect buildHapticEffect(Vibrator v, int prim, float s1, float s2, int delay,
                                                     int predef, int ms, int amp, long[] wave) {
        if (Build.VERSION.SDK_INT >= 31 && prim >= 0 && v.areAllPrimitivesSupported(prim)) {
            var c = startComposition().addPrimitive(prim, s1, 0);
            if (s2 > 0f) c.addPrimitive(prim, s2, delay);
            return c.compose();
        }
        if (Build.VERSION.SDK_INT >= 29 && predef >= 0) return createPredefined(predef);
        if (wave != null) return createWaveform(wave, -1);
        return createOneShot(ms, v.hasAmplitudeControl() ? amp : DEFAULT_AMPLITUDE);
    }

    @Override @SuppressLint("SetJavaScriptEnabled") @SuppressWarnings("deprecation")
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = getSharedPreferences("couchswipe", MODE_PRIVATE);
        migrateLegacyLocalHost();
        volumeKeysEnabled = prefs.getBoolean("volume_keys_enabled", true);
        lastInteractionAt = SystemClock.elapsedRealtime();

        Window window = getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        holdSplashUntilPageOnScreen();
        mainHandler.postDelayed(splashWatchdog, SPLASH_WATCHDOG_MS);

        root = new FrameLayout(this);
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((v, in) -> {
                if (updateInsets(in)) pushInsets();
                updateVolumeEdgeExclusion();
                return new WindowInsets.Builder(in).setInsets(WindowInsets.Type.ime(), Insets.NONE).build();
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
        s.setAllowFileAccessFromFileURLs(false);
        s.setAllowUniversalAccessFromFileURLs(false);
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
        root.addView(webView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
        setSystemBarStyle(!prefersLight());
        webView.loadUrl("file:///android_asset/web/index.html");
        backCallback = bindBack(this, this::handleBack);
        handlePairingIntent(getIntent());
    }

    private void migrateLegacyLocalHost() {
        String legacy = PairingPayload.normalizeHost(prefs.getString("host", ""));
        if (PairingPayload.isLocalMdnsHost(legacy)) {
            var ed = prefs.edit().remove("host");
            if (PairingPayload.normalizeHost(prefs.getString("local_host", "")).isEmpty()) {
                ed.putString("local_host", legacy);
            }
            ed.apply();
        }
    }

    private boolean prefersLight() { return "light".equals(prefs.getString("theme_pref", "dark")); }
    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }

    private boolean updateInsets(WindowInsets in) {
        if (Build.VERSION.SDK_INT < 30 || in == null) return false;
        Insets bars = in.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        Insets ime = in.getInsets(WindowInsets.Type.ime());
        insetTopPx = bars.top;
        insetBottomPx = bars.bottom;
        float d = Math.max(0.5f, getResources().getDisplayMetrics().density);
        String nextJson = "{\"top\":" + Math.round(bars.top / d)
                + ",\"right\":" + Math.round(bars.right / d)
                + ",\"bottom\":" + Math.round(bars.bottom / d)
                + ",\"left\":" + Math.round(bars.left / d)
                + ",\"ime\":" + Math.round(Math.max(0, ime.bottom) / d) + "}";
        if (nextJson.equals(insetsJson)) return false;
        insetsJson = nextJson;
        return true;
    }

    private void pushInsets() { evalJs("__applyNativeInsets", insetsJson); }

    private void installOverlayObserver() {
        if (webView == null || !pageLoaded) return;
        webView.evaluateJavascript(
                "(function(){"
                + "if(window.__csRailObs||!window.AndroidRemote||!AndroidRemote.setRailCovered)return;"
                + "var t=document.querySelectorAll('.sheet,#photoLightbox,#pair');if(!t.length)return;"
                + "var last=null,sync=function(){"
                + "var c=Boolean(document.querySelector('.sheet.open,#photoLightbox.open,#pair.open'));"
                + "if(c!==last){last=c;AndroidRemote.setRailCovered(c);}"
                + "};"
                + "var o=window.__csRailObs=new MutationObserver(sync);"
                + "for(var i=0;i<t.length;i++)o.observe(t[i],{attributes:true,attributeFilter:['class']});"
                + "sync();"
                + "})()", null);
    }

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
        leaving.animate().alpha(0f).setDuration(SPLASH_FADE_MS)
                .withEndAction(() -> ((SplashScreenView) leaving).remove());
    }

    private void noteUserInteraction() {
        lastInteractionAt = SystemClock.elapsedRealtime();
        if (foreground && webKeepScreenOn && !keepScreenOnApplied) syncKeepScreenOn();
    }

    private void clearEarlyTouches() {
        dropCurrentEarlyGesture = false;
        for (MotionEvent ev; (ev = earlyTouches.poll()) != null; ) ev.recycle();
    }

    private boolean evictEarliestEarlyMove() {
        for (Iterator<MotionEvent> it = earlyTouches.iterator(); it.hasNext(); ) {
            MotionEvent ev = it.next();
            if (ev.getActionMasked() == MotionEvent.ACTION_MOVE) {
                it.remove();
                ev.recycle();
                return true;
            }
        }
        return false;
    }

    private boolean evictOldestCompletedEarlyGesture() {
        int count = 0;
        boolean foundEnd = false;
        for (MotionEvent ev : earlyTouches) {
            count++;
            int a = ev.getActionMasked();
            if (a == MotionEvent.ACTION_UP || a == MotionEvent.ACTION_CANCEL) {
                foundEnd = true;
                break;
            }
        }
        if (!foundEnd || count >= earlyTouches.size()) return false;
        for (int i = 0; i < count; i++) {
            MotionEvent ev = earlyTouches.pollFirst();
            if (ev != null) ev.recycle();
        }
        return true;
    }

    private void cancelInFlightTouches() {
        clearEarlyTouches();
        if (!touchInFlight) return;
        touchInFlight = false;
        long now = SystemClock.uptimeMillis();
        MotionEvent cancel = MotionEvent.obtain(now, now, MotionEvent.ACTION_CANCEL, 0f, 0f, 0);
        try { super.dispatchTouchEvent(cancel); }
        finally { cancel.recycle(); }
    }

    private boolean dispatchTrackedTouch(MotionEvent event) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) touchInFlight = true;
        else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) touchInFlight = false;
        return super.dispatchTouchEvent(event);
    }

    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        if (event == null) return false;
        noteUserInteraction();
        if (pageOnScreen) return dispatchTrackedTouch(event);
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            dropCurrentEarlyGesture = false;
            if (earlyTouches.size() >= 64 && !evictEarliestEarlyMove() && !evictOldestCompletedEarlyGesture()) {
                dropCurrentEarlyGesture = true;
                return true;
            }
            earlyTouches.add(MotionEvent.obtain(event));
            return true;
        }
        if (dropCurrentEarlyGesture) {
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
                dropCurrentEarlyGesture = false;
            }
            return true;
        }
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL
                || action == MotionEvent.ACTION_POINTER_UP) {
            if (earlyTouches.isEmpty()) return true;
            if (earlyTouches.size() >= 64 && !evictEarliestEarlyMove() && !evictOldestCompletedEarlyGesture()) {
                if (action == MotionEvent.ACTION_CANCEL) {
                    clearEarlyTouches();
                    return true;
                }
                MotionEvent tail = earlyTouches.pollLast();
                if (tail != null) tail.recycle();
            }
            earlyTouches.add(MotionEvent.obtain(event));
            return true;
        }
        if (earlyTouches.size() < 64 || (action == MotionEvent.ACTION_MOVE && evictEarliestEarlyMove())) {
            earlyTouches.add(MotionEvent.obtain(event));
        }
        return true;
    }

    private void onPageOnScreen() {
        if (pageOnScreen) return;
        mainHandler.removeCallbacks(splashWatchdog);
        pageOnScreen = true;
        if (pageLoaded) evalJs("__onPageOnScreen", String.valueOf(splash != null));
        fadeSplash();
        if (foreground && hasWindowFocus()) {
            for (MotionEvent ev; (ev = earlyTouches.poll()) != null; ) {
                try { dispatchTrackedTouch(ev); }
                finally { ev.recycle(); }
            }
        } else {
            clearEarlyTouches();
        }
        if (foreground) {
            mainHandler.removeCallbacks(deferredResume);
            mainHandler.post(deferredResume);
        }
    }

    @JavascriptInterface public void pageReady() {
        runOnUiThread(() -> {
            if (webView == null) return;
            pageLoaded = true;
            if (Build.VERSION.SDK_INT >= 30 && root != null) updateInsets(root.getRootWindowInsets());
            pushInsets();
            installOverlayObserver();
            if (!discoveredBaseUrl.isEmpty()) {
                evalJs("__applyNativeRemoteConfig", "{\"baseUrl\":" + JSONObject.quote(discoveredBaseUrl) + "}");
            }
            if (pendingPairCandidate != null) {
                evalJs("__onNativeQrResult", pendingPairCandidate);
                pendingPairCandidate = null;
            }
            if (pageOnScreen) {
                evalJs("__onPageOnScreen", "false");
                if (updates != null) updates.publish();
                return;
            }
            webView.postVisualStateCallback(0, new WebView.VisualStateCallback() {
                @Override public void onComplete(long requestId) { followPageFrame(POST_VISUAL_FRAMES); }
            });
        });
    }

    private void followPageFrame(int framesLeft) {
        afterNextFrame(() -> {
            if (framesLeft <= 1) onPageOnScreen();
            else followPageFrame(framesLeft - 1);
        });
    }

    private void afterNextFrame(Runnable action) {
        if (webView == null) return;
        if (Build.VERSION.SDK_INT >= 29) {
            webView.getViewTreeObserver().registerFrameCommitCallback(() -> mainHandler.post(action));
        } else {
            webView.postOnAnimation(() -> mainHandler.post(action));
        }
        webView.invalidate();
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handlePairingIntent(intent);
    }

    private UpdateManager updates() {
        if (updates == null) {
            updates = new UpdateManager(this, getAppVersion(), json -> runOnUiThread(() ->
                    evalJs("__onNativeUpdateState", json.replace("\u2028", "\\u2028").replace("\u2029", "\\u2029"))));
        }
        return updates;
    }

    private void evalJs(String fn, String argsJs) {
        if (webView != null && pageLoaded) {
            webView.evaluateJavascript("window." + fn + " && window." + fn + "(" + argsJs + ");", null);
        }
    }

    @Override @SuppressWarnings("deprecation")
    public void onBackPressed() { handleBack(); }

    private void handleBack() {
        if (webView == null || !pageLoaded) { finish(); return; }
        webView.evaluateJavascript("window.__handleNativeBack ? window.__handleNativeBack() : false",
                val -> { if (!"true".equals(val)) finish(); });
    }

    private void onDeferredResume() {
        if (!foreground || !pageOnScreen) return;
        registerWifiCallback();
        if (nsd == null) nsd = getSystemService(NsdManager.class);
        syncRadioLocks();
        updates().publish();
        updates().onResume();
        if (shouldRunDiscovery()) startDiscovery(false);
    }

    @Override protected void onResume() {
        super.onResume();
        if (webView != null) webView.onResume();
        foreground = true;
        webKeepScreenOn = true;
        lastInteractionAt = SystemClock.elapsedRealtime();
        syncKeepScreenOn();
        mainHandler.removeCallbacks(deferredResume);
        if (pageOnScreen) mainHandler.post(deferredResume);
    }

    @Override protected void onPause() {
        foreground = false;
        mainHandler.removeCallbacks(deferredResume);
        mainHandler.removeCallbacks(wifiDebounceTask);
        mainHandler.removeCallbacks(discoveryLeaseTask);
        mainHandler.removeCallbacks(screenKeepOnWatchdog);
        cancelInFlightTouches();
        stopVolumeRepeat();
        unregisterWifiCallback();
        if (updates != null) updates.onPause();
        endDiscovery(true, false);
        if (webView != null) webView.onPause();
        super.onPause();
    }

    @Override public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (!hasFocus) {
            cancelInFlightTouches();
            stopVolumeRepeat();
        }
    }

    @Override protected void onDestroy() {
        foreground = false;
        clearEarlyTouches();
        mainHandler.removeCallbacksAndMessages(null);
        unregisterWifiCallback();
        if (updates != null) updates.close();
        endDiscovery(true, true);
        unbindBack(this, backCallback);
        backCallback = null;
        if (webView != null) {
            webView.removeJavascriptInterface("AndroidRemote");
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }

    private void syncKeepScreenOn() {
        mainHandler.removeCallbacks(screenKeepOnWatchdog);
        Window w = getWindow();
        if (w == null) return;
        boolean allowKeepOn = foreground && webKeepScreenOn;
        if (allowKeepOn) {
            long limit = linkConnected ? CONNECTED_IDLE_KEEP_ON_MS : DISCONNECTED_KEEP_ON_MS;
            long elapsed = SystemClock.elapsedRealtime() - lastInteractionAt;
            if (elapsed >= limit) {
                allowKeepOn = false;
            } else {
                mainHandler.postDelayed(screenKeepOnWatchdog, Math.max(1000L, limit - elapsed));
            }
        }
        if (allowKeepOn != keepScreenOnApplied) {
            keepScreenOnApplied = allowKeepOn;
            if (allowKeepOn) w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            else w.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        }
    }

    private static boolean isNonVpnWifi(NetworkCapabilities caps) {
        return caps != null
                && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                && !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN);
    }

    private NetworkCapabilities safeNetworkCapabilities(Network network) {
        if (connectivity == null || network == null) return null;
        try { return connectivity.getNetworkCapabilities(network); }
        catch (RuntimeException e) { return null; }
    }

    private Network readActiveWifiNetwork() {
        if (connectivity == null) return null;
        try {
            Network active = connectivity.getActiveNetwork();
            if (active == null) return null;
            return isNonVpnWifi(connectivity.getNetworkCapabilities(active)) ? active : null;
        } catch (RuntimeException e) {
            return null;
        }
    }

    private void registerWifiCallback() {
        if (wifiCallback != null) return;
        if (connectivity == null) connectivity = getSystemService(ConnectivityManager.class);
        if (connectivity == null) return;
        activeWifiNetworks.clear();
        Network activeWifi = readActiveWifiNetwork();
        String activeSnap = "lost";
        if (activeWifi != null) {
            try {
                activeSnap = formatWifiNetworkSig(activeWifi, connectivity.getLinkProperties(activeWifi));
            } catch (RuntimeException ignored) {
                activeWifi = null;
            }
        }
        if (!wifiInitialized) {
            wifiInitialized = true;
            appliedWifiSig = activeSnap;
            wifiAvailable = !"lost".equals(activeSnap);
        }
        var req = new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build();
        var cb = new ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(Network network) {
                if (wifiCallback != this || !foreground) return;
                if (!isNonVpnWifi(safeNetworkCapabilities(network))) {
                    if (activeWifiNetworks.remove(network) != null) scheduleWifiChange();
                    return;
                }
                LinkProperties lp = null;
                try { lp = connectivity.getLinkProperties(network); } catch (RuntimeException ignored) {}
                activeWifiNetworks.put(network, formatWifiNetworkSig(network, lp));
                scheduleWifiChange();
            }
            @Override public void onCapabilitiesChanged(Network network, NetworkCapabilities caps) {
                if (wifiCallback != this || !foreground) return;
                if (!isNonVpnWifi(caps)) {
                    if (activeWifiNetworks.remove(network) != null) scheduleWifiChange();
                }
            }
            @Override public void onLinkPropertiesChanged(Network network, LinkProperties lp) {
                if (wifiCallback != this || !foreground) return;
                if (!isNonVpnWifi(safeNetworkCapabilities(network))) {
                    if (activeWifiNetworks.remove(network) != null) scheduleWifiChange();
                    return;
                }
                activeWifiNetworks.put(network, formatWifiNetworkSig(network, lp));
                scheduleWifiChange();
            }
            @Override public void onLost(Network network) {
                if (wifiCallback != this || !foreground) return;
                activeWifiNetworks.remove(network);
                scheduleWifiChange();
            }
        };
        try {
            connectivity.registerNetworkCallback(req, cb, mainHandler);
            wifiCallback = cb;
            if (activeWifi != null && !"lost".equals(activeSnap)) {
                activeWifiNetworks.put(activeWifi, activeSnap);
            }
            if (!activeSnap.equals(appliedWifiSig)) scheduleWifiChange();
        } catch (RuntimeException ex) {
            Log.w(TAG, "Unable to register Wi-Fi callback", ex);
            wifiCallback = null;
        }
    }

    private void unregisterWifiCallback() {
        var cb = wifiCallback;
        wifiCallback = null;
        activeWifiNetworks.clear();
        if (cb != null && connectivity != null) {
            try { connectivity.unregisterNetworkCallback(cb); } catch (RuntimeException ignored) {}
        }
    }

    private String readActiveWifiSignature() {
        Network active = readActiveWifiNetwork();
        if (active == null) return "lost";
        try {
            return formatWifiNetworkSig(active, connectivity.getLinkProperties(active));
        } catch (RuntimeException e) {
            return "lost";
        }
    }

    private static String formatWifiNetworkSig(Network network, LinkProperties lp) {
        if (network == null) return "lost";
        var sb = new StringBuilder().append(network.getNetworkHandle());
        if (lp != null) {
            sb.append('|').append(lp.getInterfaceName());
            var ips = new ArrayList<String>();
            for (LinkAddress la : lp.getLinkAddresses()) {
                InetAddress addr = la == null ? null : la.getAddress();
                if (addr == null || addr.isLinkLocalAddress() || addr.isLoopbackAddress()) continue;
                ips.add(PairingPayload.stripZoneId(addr.getHostAddress()));
            }
            Collections.sort(ips);
            for (String ip : ips) sb.append(',').append(ip);
        }
        return sb.toString();
    }

    private String combinedWifiSignature() {
        if (activeWifiNetworks.isEmpty()) return "lost";
        var list = new ArrayList<>(activeWifiNetworks.values());
        Collections.sort(list);
        return String.join(";", list);
    }

    private void scheduleWifiChange() {
        mainHandler.removeCallbacks(wifiDebounceTask);
        mainHandler.postDelayed(wifiDebounceTask, WIFI_DEBOUNCE_MS);
    }

    private void applyWifiChange() {
        if (!foreground) return;
        String nextSig = combinedWifiSignature();
        if (nextSig.equals(appliedWifiSig)) return;
        appliedWifiSig = nextSig;
        wifiAvailable = !"lost".equals(nextSig);
        if (!wifiAvailable) {
            forceDiscoverUntilMs = 0L;
            endDiscovery(true, true);
            evalJs("__onNativeNetworkChanged", "");
            return;
        }
        grantDiscoveryLease();
        endDiscovery(true, true);
        startDiscovery(true);
        evalJs("__onNativeNetworkChanged", "");
    }

    private void grantDiscoveryLease() {
        forceDiscoverUntilMs = SystemClock.elapsedRealtime() + REDISCOVER_LEASE_MS;
        mainHandler.removeCallbacks(discoveryLeaseTask);
        mainHandler.postDelayed(discoveryLeaseTask, REDISCOVER_LEASE_MS + 50L);
    }

    private void checkDiscoveryLease() {
        if (!shouldRunDiscovery()) endDiscovery(true, false);
    }

    private boolean shouldRunDiscovery() {
        return foreground && pageOnScreen && wifiAvailable
                && (!linkConnected || SystemClock.elapsedRealtime() < forceDiscoverUntilMs);
    }

    @SuppressWarnings("deprecation")
    private void updateVolumeEdgeExclusion() {
        if (Build.VERSION.SDK_INT < 29 || webView == null) return;
        if (!linkConnected || railCovered) {
            webView.setSystemGestureExclusionRects(Collections.emptyList());
            return;
        }
        int w = webView.getWidth(), h = webView.getHeight();
        WindowInsets in = webView.getRootWindowInsets();
        int strip = in == null ? 0 : (Build.VERSION.SDK_INT >= 30
                ? in.getInsets(WindowInsets.Type.systemGestures()).right : in.getSystemGestureInsets().right);
        if (w <= 0 || h <= 0 || strip <= 0) {
            webView.setSystemGestureExclusionRects(Collections.emptyList());
            return;
        }
        int zoneTop = insetTopPx + dp(54);
        int zoneBottom = Math.max(zoneTop, h - insetBottomPx - dp(92));
        int band = Math.min(dp(200), Math.max(0, zoneBottom - zoneTop));
        if (band <= 0) {
            webView.setSystemGestureExclusionRects(Collections.emptyList());
            return;
        }
        int top = zoneBottom - band;
        webView.setSystemGestureExclusionRects(Collections.singletonList(new Rect(w - strip, top, w, zoneBottom)));
    }

    @SuppressWarnings("deprecation")
    private void syncRadioLocks() {
        boolean wantWifi = foreground && wifiAvailable;
        boolean wantMcast = wantWifi && discoveryListener != null;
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
        try {
            if (wifiLock != null && wantWifi != wifiLock.isHeld()) {
                if (wantWifi) wifiLock.acquire();
                else wifiLock.release();
            }
        } catch (Throwable ignored) {}
        try {
            if (multicastLock != null && wantMcast != multicastLock.isHeld()) {
                if (wantMcast) multicastLock.acquire();
                else multicastLock.release();
            }
        } catch (Throwable ignored) {}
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
        noteUserInteraction();
        int code = event.getKeyCode();
        if (code != KeyEvent.KEYCODE_VOLUME_UP && code != KeyEvent.KEYCODE_VOLUME_DOWN) {
            return super.dispatchKeyEvent(event);
        }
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

    private void clearPreferredDiscoveryLock(boolean clearBaseUrl) {
        discoveredServices.clear();
        discoveredServiceName = "";
        if (clearBaseUrl) discoveredBaseUrl = "";
    }

    private void startDiscovery(boolean force) {
        if (!shouldRunDiscovery()) return;
        if (nsd == null) nsd = getSystemService(NsdManager.class);
        if (nsd == null) return;
        if (discoveryListener != null) {
            if (!force && SystemClock.elapsedRealtime() - lastDiscoveryStartAt < 1200L) return;
            endDiscovery(true, force);
        } else if (force) {
            clearPreferredDiscoveryLock(true);
        }
        clearPreferredDiscoveryLock(false);
        resolveRestartBudget = true;
        var listener = new NsdManager.DiscoveryListener() {
            private void fail() { inDiscovery(this, () -> endDiscovery(false, false)); }
            @Override public void onStartDiscoveryFailed(String t, int e) { fail(); }
            @Override public void onStopDiscoveryFailed(String t, int e) { fail(); }
            @Override public void onDiscoveryStarted(String t) {}
            @Override public void onDiscoveryStopped(String t) { fail(); }
            @Override public void onServiceFound(NsdServiceInfo info) {
                inDiscovery(this, () -> handleServiceFound(this, info));
            }
            @Override public void onServiceLost(NsdServiceInfo info) {
                inDiscovery(this, () -> {
                    if (isTargetService(info)) handleServiceLost(info.getServiceName());
                });
            }
        };
        discoveryListener = listener;
        syncRadioLocks();
        lastDiscoveryStartAt = SystemClock.elapsedRealtime();
        try {
            nsd.discoverServices("_http._tcp.", NsdManager.PROTOCOL_DNS_SD, listener);
        } catch (RuntimeException ex) {
            Log.w(TAG, "Unable to start NSD", ex);
            endDiscovery(false, false);
        }
    }

    private void handleServiceFound(NsdManager.DiscoveryListener owner, NsdServiceInfo info) {
        if (!isTargetService(info) || nsd == null) return;
        String name = info.getServiceName();
        if (Build.VERSION.SDK_INT >= 34) {
            if (serviceInfoCallbacks.containsKey(name) || serviceInfoCallbacks.size() >= 8) return;
            var cb = new NsdManager.ServiceInfoCallback() {
                @Override public void onServiceInfoCallbackRegistrationFailed(int err) {
                    inDiscovery(owner, () -> serviceInfoCallbacks.remove(name));
                }
                @Override public void onServiceUpdated(NsdServiceInfo updated) {
                    inDiscovery(owner, () -> applyResolved(updated));
                }
                @Override public void onServiceLost() {
                    inDiscovery(owner, () -> handleServiceLost(name));
                }
                @Override public void onServiceInfoCallbackUnregistered() {}
            };
            serviceInfoCallbacks.put(name, cb);
            try {
                nsd.registerServiceInfoCallback(info, mainHandler::post, cb);
            } catch (RuntimeException ex) {
                serviceInfoCallbacks.remove(name);
            }
            return;
        }
        for (NsdServiceInfo queued : resolveQueue) {
            if (name.equals(queued.getServiceName())) return;
        }
        resolveQueue.add(info);
        pumpResolve();
    }

    private void handleServiceLost(String lostName) {
        if (lostName == null) return;
        String removedUrl = discoveredServices.remove(lostName);
        if (!lostName.equals(discoveredServiceName)
                && (removedUrl == null || !removedUrl.equals(discoveredBaseUrl))) {
            return;
        }
        selectBestDiscoveredService(!linkConnected);
    }

    private void selectBestDiscoveredService(boolean pushIfPresent) {
        String bestName = "";
        String bestUrl = "";
        boolean bestIsV4 = false;
        for (Map.Entry<String, String> entry : discoveredServices.entrySet()) {
            String url = entry.getValue();
            boolean isV4 = url != null && !url.contains("[");
            if (bestUrl.isEmpty() || (isV4 && !bestIsV4)) {
                bestName = entry.getKey();
                bestUrl = url == null ? "" : url;
                bestIsV4 = isV4;
                if (bestIsV4) break;
            }
        }
        discoveredServiceName = bestName;
        String prev = discoveredBaseUrl;
        discoveredBaseUrl = bestUrl;
        if (pushIfPresent && !bestUrl.isEmpty() && !bestUrl.equals(prev)) {
            evalJs("__applyNativeRemoteConfig", "{\"baseUrl\":" + JSONObject.quote(bestUrl) + "}");
        }
    }

    private void endDiscovery(boolean requestStop, boolean clearDiscovered) {
        var prev = discoveryListener;
        discoveryListener = null;
        ++resolveGen;
        if (Build.VERSION.SDK_INT >= 34 && !serviceInfoCallbacks.isEmpty()) {
            for (Object raw : serviceInfoCallbacks.values()) {
                if (nsd != null) {
                    try { nsd.unregisterServiceInfoCallback((NsdManager.ServiceInfoCallback) raw); }
                    catch (RuntimeException ignored) {}
                }
            }
            serviceInfoCallbacks.clear();
        }
        if (Build.VERSION.SDK_INT == 33 && resolving && activeResolveListener != null && nsd != null) {
            try { nsd.stopServiceResolution((NsdManager.ResolveListener) activeResolveListener); }
            catch (RuntimeException ignored) {}
        }
        activeResolveListener = null;
        resolving = false;
        resolveQueue.clear();
        clearPreferredDiscoveryLock(clearDiscovered);
        if (requestStop && prev != null && nsd != null) {
            try { nsd.stopServiceDiscovery(prev); } catch (RuntimeException ignored) {}
        }
        syncRadioLocks();
    }

    @SuppressWarnings("deprecation")
    private void pumpResolve() {
        if (resolving || discoveryListener == null || nsd == null || resolveQueue.isEmpty()) return;
        var owner = discoveryListener;
        NsdServiceInfo target = resolveQueue.poll();
        if (target == null) return;
        resolving = true;
        int token = ++resolveGen;
        var listener = new NsdManager.ResolveListener() {
            @Override public void onResolveFailed(NsdServiceInfo s, int err) {
                inDiscovery(owner, () -> {
                    if (token != resolveGen) return;
                    activeResolveListener = null;
                    resolving = false;
                    if (err == NsdManager.FAILURE_ALREADY_ACTIVE && resolveRestartBudget && !resolveQueue.isEmpty()) {
                        resolveRestartBudget = false;
                        startDiscovery(true);
                        return;
                    }
                    pumpResolve();
                });
            }
            @Override public void onServiceResolved(NsdServiceInfo res) {
                inDiscovery(owner, () -> {
                    if (token != resolveGen) return;
                    activeResolveListener = null;
                    applyResolved(res);
                    resolving = false;
                    pumpResolve();
                });
            }
        };
        activeResolveListener = listener;
        mainHandler.postDelayed(() -> {
            if (token != resolveGen || owner != discoveryListener || !foreground || !resolving) return;
            if (Build.VERSION.SDK_INT == 33 && nsd != null) {
                try { nsd.stopServiceResolution(listener); } catch (RuntimeException ignored) {}
            }
            activeResolveListener = null;
            resolving = false;
            ++resolveGen;
            if (!resolveQueue.isEmpty()) pumpResolve();
        }, RESOLVE_TIMEOUT_MS);
        try {
            nsd.resolveService(target, listener);
        } catch (Throwable t) {
            activeResolveListener = null;
            resolving = false;
            ++resolveGen;
            mainHandler.post(this::pumpResolve);
        }
    }

    @SuppressWarnings("deprecation")
    private void applyResolved(NsdServiceInfo res) {
        if (res == null || !PairingPayload.isValidPort(res.getPort())) return;
        String serviceName = res.getServiceName();
        if (serviceName == null || serviceName.isEmpty()) return;
        List<InetAddress> addrs = Build.VERSION.SDK_INT >= 34
                ? res.getHostAddresses() : Collections.singletonList(res.getHost());
        String bestHost = null;
        boolean bestIsV4 = false;
        for (InetAddress a : addrs) {
            if (a == null || a.isLoopbackAddress() || a.isLinkLocalAddress()
                    || a.isAnyLocalAddress() || a.isMulticastAddress()) {
                continue;
            }
            String clean = PairingPayload.stripZoneId(a.getHostAddress());
            if (!PairingPayload.isDirectHost(clean)) continue;
            if (a instanceof Inet4Address) {
                bestHost = clean;
                bestIsV4 = true;
                break;
            }
            if (bestHost == null) bestHost = clean;
        }
        if (bestHost == null) return;
        String url = "http://" + PairingPayload.formatUrlHost(bestHost) + ":" + res.getPort();
        String existing = discoveredServices.get(serviceName);
        if (!bestIsV4 && existing != null && !existing.contains("[")) return;
        if (url.equals(existing)) return;
        boolean alreadySeenUrl = discoveredServices.containsValue(url);
        discoveredServices.put(serviceName, url);
        boolean currentIsV4 = !discoveredBaseUrl.isEmpty() && !discoveredBaseUrl.contains("[");
        if (!linkConnected) {
            if (bestIsV4 || !currentIsV4) {
                discoveredServiceName = serviceName;
                discoveredBaseUrl = url;
            }
            if (!alreadySeenUrl) {
                evalJs("__applyNativeRemoteConfig", "{\"baseUrl\":" + JSONObject.quote(url) + "}");
            }
            return;
        }
        if (discoveredBaseUrl.isEmpty() || serviceName.equals(discoveredServiceName) || (bestIsV4 && !currentIsV4)) {
            discoveredServiceName = serviceName;
            discoveredBaseUrl = url;
            evalJs("__applyNativeRemoteConfig", "{\"baseUrl\":" + JSONObject.quote(url) + "}");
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

    @JavascriptInterface public void setLinkConnected(boolean connected) {
        runOnUiThread(() -> {
            if (linkConnected == connected) {
                if (connected && discoveryListener != null) {
                    forceDiscoverUntilMs = 0L;
                    mainHandler.removeCallbacks(discoveryLeaseTask);
                    endDiscovery(true, false);
                }
                return;
            }
            linkConnected = connected;
            updateVolumeEdgeExclusion();
            syncKeepScreenOn();
            if (connected) {
                forceDiscoverUntilMs = 0L;
                mainHandler.removeCallbacks(discoveryLeaseTask);
                endDiscovery(true, false);
            } else {
                clearPreferredDiscoveryLock(true);
                if (shouldRunDiscovery()) startDiscovery(true);
            }
        });
    }

    @JavascriptInterface public void setKeepScreenOn(boolean keepOn) {
        runOnUiThread(() -> {
            webKeepScreenOn = keepOn;
            if (keepOn) lastInteractionAt = SystemClock.elapsedRealtime();
            syncKeepScreenOn();
        });
    }

    @JavascriptInterface public String readClipboard() {
        if (!foreground) return "";
        try {
            ClipboardManager cm = getSystemService(ClipboardManager.class);
            if (cm == null || !cm.hasPrimaryClip()) return "";
            ClipData clip = cm.getPrimaryClip();
            if (clip == null || clip.getItemCount() <= 0) return "";
            for (int i = 0, n = clip.getItemCount(); i < n; i++) {
                ClipData.Item item = clip.getItemAt(i);
                if (item == null) continue;
                CharSequence text = item.getText();
                if (text == null) text = item.coerceToText(this);
                if (text != null) {
                    String s = text.toString().trim();
                    if (!s.isEmpty()) return s;
                }
            }
        } catch (Throwable ignored) {}
        return "";
    }

    @JavascriptInterface public void setRailCovered(boolean covered) {
        runOnUiThread(() -> {
            if (railCovered != covered) {
                railCovered = covered;
                updateVolumeEdgeExclusion();
            }
        });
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
        pendingEndpoint = prefs.edit().putString("host", PairingPayload.normalizeHost(host))
                .putInt("port", port).putString("scheme", scheme);
        if (PairingPayload.isLocalMdnsHost(localHost)) {
            pendingEndpoint.putString("local_host", PairingPayload.normalizeHost(localHost));
        }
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
            try {
                startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", getPackageName(), null)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            } catch (Throwable ignored) {}
        });
    }
    @JavascriptInterface public void vibrate(long ms) {
        long clamped = Math.max(1L, Math.min(500L, ms));
        vibrateTouch(this, v -> createOneShot(clamped, DEFAULT_AMPLITUDE));
    }
    @JavascriptInterface public void vibratePattern(String csv) {
        if (csv == null || csv.trim().isEmpty()) return;
        String[] parts = csv.split(",");
        long[] timings = new long[parts.length + 1];
        try {
            for (int i = 0; i < parts.length; i++) {
                timings[i + 1] = Math.max(1L, Math.min(500L, Long.parseLong(parts[i].trim())));
            }
        } catch (NumberFormatException ignored) {
            return;
        }
        vibrateTouch(this, v -> createWaveform(timings, -1));
    }
    @JavascriptInterface public void haptic(String kind) {
        String k = kind == null ? "tick" : kind;
        vibrateTouch(this, v -> {
            switch (k) {
                case "detent": return buildHapticEffect(v, PRIMITIVE_LOW_TICK, 0.7f, 0f, 0, EFFECT_TICK, 5, 60, null);
                case "tick": return buildHapticEffect(v, PRIMITIVE_TICK, 0.55f, 0f, 0, EFFECT_TICK, 8, 100, null);
                case "confirm": return buildHapticEffect(v, PRIMITIVE_CLICK, 0.7f, 0f, 0, EFFECT_CLICK, 14, 150, null);
                case "heart": return buildHapticEffect(v, PRIMITIVE_CLICK, 0.55f, 0.9f, 70, EFFECT_DOUBLE_CLICK, 0, 0, new long[]{0, 10, 50, 14});
                case "hold": return buildHapticEffect(v, PRIMITIVE_THUD, 0.6f, 0f, 0, EFFECT_HEAVY_CLICK, 22, 200, null);
                case "warn": return buildHapticEffect(v, PRIMITIVE_CLICK, 0.5f, 0.5f, 90, -1, 0, 0, new long[]{0, 24, 60, 24});
                case "heavy": return buildHapticEffect(v, PRIMITIVE_THUD, 0.9f, 0.9f, 70, EFFECT_HEAVY_CLICK, 0, 0, new long[]{0, 30, 50, 30});
                default: return buildHapticEffect(v, -1, 0f, 0f, 0, -1, 8, 100, null);
            }
        });
    }
    @JavascriptInterface @SuppressWarnings("deprecation") public void setSystemBarStyle(boolean dark) {
        runOnUiThread(() -> {
            int bg = getColor(dark ? R.color.bg_dark : R.color.bg_light);
            Window w = getWindow();
            View decor = w.getDecorView();
            decor.setBackgroundColor(bg);
            root.setBackgroundColor(bg);
            if (webView != null) webView.setBackgroundColor(bg);
            if (Build.VERSION.SDK_INT >= 30) {
                w.setStatusBarColor(Color.TRANSPARENT);
                w.setNavigationBarColor(Color.TRANSPARENT);
                w.setStatusBarContrastEnforced(false);
                w.setNavigationBarContrastEnforced(false);
                WindowInsetsController ctrl = w.getInsetsController();
                int bars = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                        | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                if (ctrl != null) ctrl.setSystemBarsAppearance(dark ? 0 : bars, bars);
            } else {
                w.setStatusBarColor(bg);
                w.setNavigationBarColor(bg);
                int light = View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
                int flags = decor.getSystemUiVisibility();
                decor.setSystemUiVisibility(dark ? (flags & ~light) : (flags | light));
            }
        });
    }
    @JavascriptInterface public void setThemePreference(String pref) {
        if (!"light".equals(pref) && !"dark".equals(pref)) return;
        prefs.edit().putString("theme_pref", pref).apply();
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
    @JavascriptInterface public void rediscoverMac() {
        runOnUiThread(() -> {
            grantDiscoveryLease();
            startDiscovery(false);
        });
    }
    @JavascriptInterface public void rediscover() {
        runOnUiThread(() -> {
            grantDiscoveryLease();
            startDiscovery(true);
        });
    }
}
