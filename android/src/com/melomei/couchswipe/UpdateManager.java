package com.melomei.couchswipe;

import android.app.Activity;
import android.content.*;
import android.content.pm.*;
import android.net.Uri;
import android.os.*;
import android.provider.Settings;
import org.json.*;
import java.io.*;
import java.lang.ref.WeakReference;
import java.net.*;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.function.Consumer;

final class UpdateManager {
    private static final String API = "https://api.github.com/repos/MeloMei/CouchSwipe/releases/latest";
    private static final String RELEASES = "https://github.com/MeloMei/CouchSwipe/releases";
    private static final String SEMVER_PRE = "(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
            + "(?:\\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*";
    private static final long COOLDOWN = TimeUnit.HOURS.toMillis(6);
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor(r -> {
        var t = new Thread(r, "CouchSwipeUpdate");
        t.setDaemon(true);
        return t;
    });

    private enum State { idle, checking, upToDate, available, downloading, readyToInstall, permissionRequired, error }
    @FunctionalInterface private interface IoTask { void run() throws Exception; }
    @SuppressWarnings("serial") private static final class UpdateError extends IOException { UpdateError(String m) { super(m); } }

    private final Context appContext;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final WeakReference<Activity> activityRef;
    private Consumer<String> listener;
    private final SharedPreferences cache;
    private final File apk;
    private final File partApk;
    private final String currentVersion;
    private volatile boolean closed;
    private boolean foreground;
    private State state = State.idle;
    private JSONObject rel = new JSONObject();
    private String error = "";
    private int progress;

    UpdateManager(Activity activity, String currentVersion, Consumer<String> listener) {
        this.appContext = activity.getApplicationContext();
        this.activityRef = new WeakReference<>(activity);
        this.currentVersion = currentVersion;
        this.listener = listener;
        this.apk = ApkFileProvider.apk(appContext);
        this.partApk = new File(apk.getPath() + ".part");
        this.cache = appContext.getSharedPreferences("app_updates", Context.MODE_PRIVATE);
        deleteQuietly(partApk);

        if (!currentVersion.equals(cache.getString("installed", ""))) {
            cache.edit().clear().putString("installed", currentVersion).apply();
            deleteQuietly(apk);
        } else if (cache.contains("rel")) {
            try { rel = new JSONObject(cache.getString("rel", "{}")); } catch (JSONException ignored) {}
            if (!isCachedReleaseNewer(rel.optString("ver"))) {
                rel = new JSONObject();
                cache.edit().remove("rel").putBoolean("ready", false).apply();
                deleteQuietly(apk);
                state = State.upToDate;
            } else if (hasReadyApk()) {
                state = State.readyToInstall;
                progress = 100;
            } else {
                if (cache.getBoolean("ready", false)) cache.edit().putBoolean("ready", false).apply();
                deleteQuietly(apk);
                state = asset().isEmpty() ? State.upToDate : State.available;
            }
        } else {
            deleteQuietly(apk);
        }
    }

    private static void deleteQuietly(File f) {
        if (f != null) {
            try { Files.deleteIfExists(f.toPath()); } catch (IOException ignored) { f.delete(); }
        }
    }

    private boolean isCachedReleaseNewer(String ver) {
        if (ver == null || ver.isEmpty()) return false;
        try {
            String[] latest = parseVer(ver);
            return latest[1].isEmpty() && isNewer(latest[0], parseVer(currentVersion));
        } catch (UpdateError e) {
            return false;
        }
    }

    private String asset() { return rel.optString("asset"); }
    void onPause() { foreground = false; }

    void close() {
        closed = true;
        foreground = false;
        activityRef.clear();
        listener = null;
    }

    private void post(Runnable r) {
        mainHandler.post(() -> { if (!closed) r.run(); });
    }

    void onResume() {
        foreground = true;
        if ((state == State.permissionRequired || state == State.readyToInstall) && !hasReadyApk()) {
            cache.edit().putBoolean("ready", false).apply();
            deleteQuietly(apk);
            progress = 0;
            transition(asset().isEmpty() ? State.idle : State.available, "");
        } else if (state == State.permissionRequired) {
            if (appContext.getPackageManager().canRequestPackageInstalls()) {
                progress = 100;
                transition(State.readyToInstall, "");
                install();
            }
            return;
        }
        checkAppUpdate(false);
    }

    private void runAsync(String fallback, Runnable onFailureRestore, IoTask task) {
        WORKER.execute(() -> {
            if (closed) return;
            try {
                task.run();
            } catch (Exception e) {
                if (onFailureRestore != null) {
                    post(onFailureRestore);
                    return;
                }
                String msg = e instanceof UpdateError ? e.getMessage()
                        : e instanceof SocketTimeoutException ? "连接 GitHub 超时，请重试"
                        : e instanceof JSONException ? "无法读取 GitHub 发布信息" : fallback;
                post(() -> transition(State.error, msg));
            }
        });
    }

    private void transition(State next, String err) {
        state = next;
        error = next == State.error ? err : "";
        publish();
    }

    void publish() {
        Consumer<String> cb = listener;
        if (closed || cb == null) return;
        cb.accept("{\"state\":" + JSONObject.quote(state.name())
                + ",\"currentVersion\":" + JSONObject.quote(currentVersion)
                + ",\"latestVersion\":" + JSONObject.quote(rel.optString("ver"))
                + ",\"releaseUrl\":" + JSONObject.quote(rel.optString("page", RELEASES))
                + ",\"notes\":" + JSONObject.quote(rel.optString("notes"))
                + ",\"progress\":" + progress + ",\"error\":" + JSONObject.quote(error) + "}");
    }

    void checkAppUpdate(boolean manual) {
        if (closed || state == State.checking || state == State.downloading) return;
        long now = System.currentTimeMillis(), elapsed = now - cache.getLong("checked", 0);
        if (!manual && state != State.idle && elapsed >= 0 && elapsed < COOLDOWN) return;
        JSONObject prevRel = rel;
        String prevVer = prevRel.optString("ver"), prevAsset = prevRel.optString("asset");
        boolean hadReady = hasReadyApk();
        cache.edit().putLong("checked", now).putString("installed", currentVersion).apply();
        progress = 0;
        rel = new JSONObject();
        transition(State.checking, "");
        Runnable restoreReady = (!manual && hadReady) ? () -> {
            rel = prevRel;
            if (hasReadyApk()) {
                progress = 100;
                transition(State.readyToInstall, "");
            } else {
                transition(State.available, "");
            }
        } : null;
        runAsync("检查更新失败，请检查网络连接", restoreReady, () -> {
            JSONObject next = fetchLatest();
            post(() -> {
                rel = next;
                boolean same = hadReady && !asset().isEmpty() && asset().equals(prevAsset)
                        && rel.optString("ver").equals(prevVer) && apk.isFile();
                if (!same) deleteQuietly(apk);
                cache.edit().putString("rel", next.toString()).putBoolean("ready", same).apply();
                if (same) progress = 100;
                transition(same ? State.readyToInstall : (asset().isEmpty() ? State.upToDate : State.available), "");
            });
        });
    }

    private JSONObject fetchLatest() throws IOException, JSONException {
        HttpURLConnection conn = connect(URI.create(API));
        JSONObject json;
        try (InputStream in = conn.getInputStream()) {
            var body = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            for (int n; (n = in.read(buf)) != -1; body.write(buf, 0, n)) {
                if (body.size() + n > 2 * 1024 * 1024) throw new UpdateError("版本信息过大");
            }
            json = new JSONObject(body.toString("UTF-8"));
        } finally { conn.disconnect(); }
        var out = new JSONObject();
        if (json.getBoolean("draft") || json.getBoolean("prerelease")) return out;
        String tag = json.getString("tag_name").replaceFirst("^[vV]", "");
        String[] latest = parseVer(tag);
        if (!latest[1].isEmpty()) return out;
        String html = json.optString("html_url");
        out.put("ver", tag).put("page", isReleasePage(html) ? html : RELEASES)
                .put("notes", json.isNull("body") ? "" : json.optString("body"));
        if (!isNewer(latest[0], parseVer(currentVersion))) return out;
        JSONArray assets = json.getJSONArray("assets");
        for (int i = 0; i < assets.length(); i++) {
            JSONObject a = assets.getJSONObject(i);
            if ("CouchSwipe.apk".equals(a.getString("name"))) {
                return out.put("asset", downloadUri(a.getString("browser_download_url")).toString())
                        .put("size", a.optLong("size", 0));
            }
        }
        throw new UpdateError("新版尚未提供 CouchSwipe.apk");
    }

    void downloadAndInstallUpdate() {
        if (closed || !foreground || state == State.downloading || state == State.checking) return;
        if (asset().isEmpty()) { checkAppUpdate(true); return; }
        if (hasReadyApk()) {
            progress = 100;
            if (state != State.readyToInstall) transition(State.readyToInstall, "");
            install();
            return;
        }
        String url = asset(), version = rel.optString("ver");
        long expectedSize = rel.optLong("size");
        cache.edit().putBoolean("ready", false).apply();
        deleteQuietly(apk);
        progress = 0;
        transition(State.downloading, "");
        runAsync("下载失败，请检查网络和可用空间", null, () -> {
            Files.createDirectories(apk.getParentFile().toPath());
            deleteQuietly(partApk);
            HttpURLConnection conn = connect(downloadUri(url));
            boolean verified = false;
            try {
                long len = conn.getContentLengthLong(), exp = expectedSize > 0 ? expectedSize : len, rcv = 0;
                int lastPct = 0, hdrLen = 0;
                byte[] hdr = new byte[4], buf = new byte[32768];
                try (InputStream in = conn.getInputStream(); var out = new FileOutputStream(partApk)) {
                    for (int n; (n = in.read(buf)) != -1; ) {
                        if (closed) return;
                        for (int i = 0; hdrLen < 4 && i < n; i++) hdr[hdrLen++] = buf[i];
                        rcv += n;
                        if (exp > 0 && rcv > exp) throw new UpdateError("安装包大小不匹配");
                        out.write(buf, 0, n);
                        int pct = exp > 0 ? (int) Math.min(99, rcv * 100 / exp) : 0;
                        if (pct != lastPct) { lastPct = pct; post(() -> { progress = pct; publish(); }); }
                    }
                }
                if (rcv < 4 || (exp > 0 && rcv != exp) || (len >= 0 && rcv != len)) throw new UpdateError("安装包下载不完整");
                if (hdr[0] != 'P' || hdr[1] != 'K' || hdr[2] != 3 || hdr[3] != 4) throw new UpdateError("安装包格式错误");
                Files.move(partApk.toPath(), apk.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
                verifyDownloadedApk(version);
                verified = true;
            } finally {
                conn.disconnect();
                deleteQuietly(partApk);
                if (!verified) deleteQuietly(apk);
            }
            post(() -> {
                cache.edit().putBoolean("ready", true).apply();
                progress = 100;
                transition(State.readyToInstall, "");
                if (foreground) install();
            });
        });
    }

    @SuppressWarnings("deprecation")
    private void verifyDownloadedApk(String expectedVersion) throws PackageManager.NameNotFoundException, UpdateError {
        PackageManager pm = appContext.getPackageManager();
        String pkg = appContext.getPackageName();
        PackageInfo inst;
        PackageInfo upd;
        if (Build.VERSION.SDK_INT >= 33) {
            var flags = PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES);
            inst = pm.getPackageInfo(pkg, flags);
            upd = pm.getPackageArchiveInfo(apk.getPath(), flags);
        } else if (Build.VERSION.SDK_INT >= 28) {
            inst = pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES);
            upd = pm.getPackageArchiveInfo(apk.getPath(), PackageManager.GET_SIGNING_CERTIFICATES);
        } else {
            inst = pm.getPackageInfo(pkg, PackageManager.GET_SIGNATURES);
            upd = pm.getPackageArchiveInfo(apk.getPath(), PackageManager.GET_SIGNATURES);
        }
        long instCode = Build.VERSION.SDK_INT >= 28 ? inst.getLongVersionCode() : inst.versionCode;
        long updCode = upd == null ? -1L : (Build.VERSION.SDK_INT >= 28 ? upd.getLongVersionCode() : upd.versionCode);
        if (upd == null || !pkg.equals(upd.packageName)
                || !expectedVersion.equals(upd.versionName) || updCode <= instCode) {
            throw new UpdateError("安装包与当前应用或发布版本不匹配");
        }
        if (!sameSigningIdentity(inst, upd)) {
            throw new UpdateError("安装包签名与当前应用不同，无法覆盖安装");
        }
    }

    @SuppressWarnings("deprecation")
    private static boolean sameSigningIdentity(PackageInfo inst, PackageInfo upd) {
        if (Build.VERSION.SDK_INT >= 28) {
            SigningInfo instInfo = inst.signingInfo, updInfo = upd.signingInfo;
            if (instInfo == null || updInfo == null) return false;
            Signature[] instCurrent = instInfo.getApkContentsSigners();
            Signature[] updCurrent = updInfo.getApkContentsSigners();
            if (instCurrent == null || instCurrent.length == 0 || updCurrent == null || updCurrent.length == 0) {
                return false;
            }
            if (instInfo.hasMultipleSigners() || updInfo.hasMultipleSigners()) {
                return instInfo.hasMultipleSigners() == updInfo.hasMultipleSigners()
                        && new HashSet<>(Arrays.asList(instCurrent)).equals(new HashSet<>(Arrays.asList(updCurrent)));
            }
            if (instCurrent[0].equals(updCurrent[0])) return true;
            Signature[] lineage = updInfo.getSigningCertificateHistory();
            return lineage != null && Arrays.asList(lineage).contains(instCurrent[0]);
        }
        return inst.signatures != null && inst.signatures.length > 0
                && Arrays.equals(inst.signatures, upd.signatures);
    }

    private boolean hasReadyApk() {
        long size = rel.optLong("size");
        return !asset().isEmpty() && isCachedReleaseNewer(rel.optString("ver"))
                && cache.getBoolean("ready", false) && apk.isFile()
                && apk.length() > 0 && (size <= 0 || size == apk.length());
    }

    private void launch(Intent intent, String err) {
        Activity a = activityRef.get();
        if (a == null || a.isFinishing() || a.isDestroyed()) return;
        try { a.startActivity(intent); }
        catch (RuntimeException e) { transition(State.error, err); }
    }

    private void install() {
        if (!appContext.getPackageManager().canRequestPackageInstalls()) {
            transition(State.permissionRequired, "");
            launch(new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.fromParts("package", appContext.getPackageName(), null)), "无法打开安装权限设置");
        } else {
            launch(new Intent(Intent.ACTION_VIEW).setDataAndType(ApkFileProvider.URI, ApkFileProvider.MIME)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK), "无法打开系统安装程序");
        }
    }

    private static boolean isReleasePage(String url) {
        return RELEASES.equals(url) || (url != null && url.startsWith(RELEASES + "/")
                && url.substring(RELEASES.length() + 1).matches("latest|tag/[vV]?[0-9][A-Za-z0-9.+-]*"));
    }

    void openReleasePage(String url) {
        if (!closed && foreground && isReleasePage(url)) {
            launch(new Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE),
                    "找不到可以打开发布页的浏览器");
        }
    }

    private static String[] parseVer(String raw) throws UpdateError {
        String[] p = raw.split("\\+", 2)[0].split("-", 2);
        if (!p[0].matches("(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)")
                || (p.length == 2 && !p[1].matches(SEMVER_PRE))) throw new UpdateError("版本号格式不正确");
        return new String[]{p[0], p.length == 2 ? p[1] : ""};
    }

    private static boolean isNewer(String coreA, String[] b) {
        String[] x = coreA.split("\\."), y = b[0].split("\\.");
        for (int i = 0; i < 3; i++) {
            if (x[i].length() != y[i].length()) return x[i].length() > y[i].length();
            if (!x[i].equals(y[i])) return x[i].compareTo(y[i]) > 0;
        }
        return !b[1].isEmpty();
    }

    private static URI downloadUri(String url) throws UpdateError {
        try {
            URI uri = URI.create(url);
            String host = uri.getHost() == null ? "" : uri.getHost().toLowerCase(Locale.ROOT);
            if ("https".equalsIgnoreCase(uri.getScheme()) && uri.getRawUserInfo() == null
                    && (uri.getPort() == -1 || uri.getPort() == 443)
                    && ("github.com".equals(host) || host.endsWith(".githubusercontent.com"))) return uri;
        } catch (IllegalArgumentException ignored) {}
        throw new UpdateError("安装包下载地址不可信");
    }

    private HttpURLConnection connect(URI uri) throws IOException {
        boolean api = API.equals(uri.toString());
        for (int hops = 0; hops <= 5; hops++) {
            var conn = (HttpURLConnection) uri.toURL().openConnection();
            conn.setInstanceFollowRedirects(false);
            conn.setUseCaches(false);
            conn.setConnectTimeout(10000);
            conn.setReadTimeout(10000);
            conn.setRequestProperty("User-Agent", "CouchSwipe-Android/" + currentVersion);
            conn.setRequestProperty("Accept", api ? "application/vnd.github+json" : "application/octet-stream");
            try {
                int code = conn.getResponseCode();
                if (code == HttpURLConnection.HTTP_OK) return conn;
                String loc = conn.getHeaderField("Location");
                conn.disconnect();
                if (api || loc == null || (code != 301 && code != 302 && code != 303 && code != 307 && code != 308)) {
                    throw new UpdateError("GitHub 请求失败（HTTP " + code + "）");
                }
                uri = downloadUri(uri.resolve(loc).toString());
            } catch (IOException | RuntimeException e) {
                conn.disconnect();
                throw e;
            }
        }
        throw new UpdateError("安装包下载跳转次数过多");
    }
}
