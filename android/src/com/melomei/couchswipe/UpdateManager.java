package com.melomei.couchswipe;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.provider.Settings;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URI;
import java.net.SocketTimeoutException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

final class UpdateManager {
    private static final String API = "https://api.github.com/repos/MeloMei/CouchSwipe/releases/latest";
    private static final String RELEASES = "https://github.com/MeloMei/CouchSwipe/releases";
    private static final long COOLDOWN = TimeUnit.HOURS.toMillis(6);
    // Serialize file writes even if Android recreates the activity during a download.
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor();

    private enum State { idle, checking, upToDate, available, downloading, readyToInstall, permissionRequired, error }

    private final Activity activity;
    private final Consumer<String> listener;
    private final SharedPreferences cache;
    private final File apk;
    private final String currentVersion;
    private volatile boolean closed;
    private boolean foreground;
    private State state = State.idle;
    private Release release;
    private int progress;
    private String error = "";

    UpdateManager(Activity activity, Consumer<String> listener) {
        this.activity = activity;
        this.listener = listener;
        apk = ApkFileProvider.apk(activity);
        cache = activity.getSharedPreferences("app_updates", Context.MODE_PRIVATE);
        try {
            currentVersion = activity.getPackageManager().getPackageInfo(activity.getPackageName(), 0).versionName;
        } catch (PackageManager.NameNotFoundException impossible) {
            throw new IllegalStateException(impossible);
        }
        if (!currentVersion.equals(cache.getString("installed", ""))) {
            cache.edit().clear().apply();
        } else if (cache.contains("latest")) {
            release = new Release(cache.getString("latest", ""), cache.getString("page", RELEASES),
                    cache.getString("notes", ""), cache.getString("asset", ""), cache.getLong("size", 0));
            state = release.asset.isEmpty() ? State.upToDate : State.available;
            if (hasReadyApk()) {
                state = State.readyToInstall;
                progress = 100;
            }
        }
    }

    String getAppVersion() { return currentVersion; }

    void onResume() {
        foreground = true;
        if (state == State.permissionRequired || state == State.readyToInstall) {
            if (!hasReadyApk()) {
                progress = 0;
                transition(State.available);
            } else if (state == State.permissionRequired) {
                if (canInstall()) transition(State.readyToInstall);
                return;
            }
        }
        checkAppUpdate(false);
    }

    void onPause() { foreground = false; }

    void close() { closed = true; }

    // Only the UI thread owns the state and starts activities.
    private void post(Runnable action) {
        activity.runOnUiThread(() -> {
            if (!closed) action.run();
        });
    }

    private void transition(State next) {
        state = next;
        if (state != State.error) error = "";
        publish();
    }

    private void fail(String message) {
        error = message;
        transition(State.error);
    }

    void publish() {
        Map<String, Object> snapshot = new HashMap<>();
        snapshot.put("state", state.name());
        snapshot.put("currentVersion", currentVersion);
        snapshot.put("latestVersion", release == null ? "" : release.version);
        snapshot.put("releaseUrl", release == null ? RELEASES : release.page);
        snapshot.put("notes", release == null ? "" : release.notes);
        snapshot.put("progress", progress);
        snapshot.put("error", error);
        listener.accept(new JSONObject(snapshot).toString());
    }

    void checkAppUpdate(boolean manual) {
        if (closed || state == State.checking || state == State.downloading) return;
        long now = System.currentTimeMillis();
        long elapsed = now - cache.getLong("checked", 0);
        if (!manual && elapsed >= 0 && elapsed < COOLDOWN) return;
        cache.edit().putLong("checked", now).putString("installed", currentVersion).apply();
        progress = 0;
        release = null;
        transition(State.checking);
        WORKER.execute(() -> {
            try {
                Release latest = readRelease();
                post(() -> {
                    release = latest;
                    boolean sameApk = !latest.asset.isEmpty() && latest.asset.equals(cache.getString("asset", ""))
                            && latest.version.equals(cache.getString("latest", "")) && hasReadyApk();
                    cache.edit().putString("latest", latest.version).putString("page", latest.page)
                            .putString("notes", latest.notes).putString("asset", latest.asset)
                            .putLong("size", latest.size).putBoolean("ready", sameApk).apply();
                    if (sameApk) progress = 100;
                    transition(sameApk ? State.readyToInstall :
                            latest.asset.isEmpty() ? State.upToDate : State.available);
                });
            } catch (Exception e) {
                post(() -> fail(reason(e, "检查更新失败，请检查网络连接")));
            }
        });
    }

    void downloadAndInstallUpdate() {
        if (closed || !foreground || state == State.downloading || state == State.checking) return;
        if (release == null || release.asset.isEmpty()) {
            checkAppUpdate(true);
            return;
        }
        if (hasReadyApk()) {
            install();
            return;
        }
        Release target = release;
        cache.edit().putBoolean("ready", false).apply();
        progress = 0;
        transition(State.downloading);
        WORKER.execute(() -> {
            try {
                download(target);
                post(() -> {
                    cache.edit().putBoolean("ready", true).apply();
                    progress = 100;
                    transition(State.readyToInstall);
                    if (foreground) install();
                });
            } catch (Exception e) {
                post(() -> fail(reason(e, "下载失败，请检查网络和可用空间")));
            }
        });
    }

    private boolean hasReadyApk() {
        return cache.getBoolean("ready", false) && apk.isFile() && apk.length() > 0
                && (release.size <= 0 || release.size == apk.length());
    }

    private boolean canInstall() {
        return activity.getPackageManager().canRequestPackageInstalls();
    }

    private void install() {
        try {
            if (!canInstall()) {
                transition(State.permissionRequired);
                activity.startActivity(new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.fromParts("package", activity.getPackageName(), null)));
                return;
            }
            activity.startActivity(new Intent(Intent.ACTION_VIEW)
                    .setDataAndType(ApkFileProvider.URI, ApkFileProvider.MIME)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK));
        } catch (RuntimeException e) {
            fail(state == State.permissionRequired ? "无法打开安装权限设置" : "无法打开系统安装程序");
        }
    }

    private static boolean isReleasePage(String url) {
        return RELEASES.equals(url) || (url != null && url.startsWith(RELEASES + "/")
                && url.substring(RELEASES.length() + 1).matches("latest|tag/[vV]?[0-9][A-Za-z0-9.+-]*"));
    }

    void openReleasePage(String url) {
        if (closed || !foreground || !isReleasePage(url)) return;
        try {
            activity.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE));
        } catch (RuntimeException e) {
            fail("找不到可以打开发布页的浏览器");
        }
    }

    private static final class Release {
        final String version, page, notes, asset;
        final long size;

        Release(String version, String page, String notes, String asset, long size) {
            this.version = version;
            this.page = page;
            this.notes = notes;
            this.asset = asset;
            this.size = size;
        }
    }

    private Release readRelease() throws IOException, JSONException {
        HttpURLConnection connection = connect(URI.create(API));
        JSONObject json;
        try (InputStream in = connection.getInputStream()) {
            ByteArrayOutputStream body = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int count;
            while ((count = in.read(buffer)) != -1) {
                if (body.size() + count > 2 * 1024 * 1024) throw new UpdateError("版本信息过大");
                body.write(buffer, 0, count);
            }
            json = new JSONObject(body.toString(StandardCharsets.UTF_8.name()));
        } finally {
            connection.disconnect();
        }
        if (json.getBoolean("draft") || json.getBoolean("prerelease")) {
            return new Release("", RELEASES, "", "", 0);
        }
        String version = json.getString("tag_name").replaceFirst("^[vV]", "");
        Version latest = new Version(version);
        if (latest.prerelease) return new Release("", RELEASES, "", "", 0);
        String page = json.optString("html_url");
        if (!isReleasePage(page)) page = RELEASES;
        String notes = json.isNull("body") ? "" : json.optString("body");
        if (!latest.newerThan(new Version(currentVersion))) return new Release(version, page, notes, "", 0);
        JSONArray assets = json.getJSONArray("assets");
        for (int i = 0; i < assets.length(); i++) {
            JSONObject asset = assets.getJSONObject(i);
            if ("CouchSwipe.apk".equals(asset.getString("name"))) {
                String url = asset.getString("browser_download_url");
                downloadUri(url);
                return new Release(version, page, notes, url, asset.optLong("size", 0));
            }
        }
        throw new UpdateError("新版尚未提供 CouchSwipe.apk");
    }

    // Only stable releases are candidates. Build metadata does not affect precedence.
    private static final class Version {
        private static final String NUMBER = "(0|[1-9][0-9]*)";
        private static final String PRE = "(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)";
        private static final Pattern SEMVER = Pattern.compile(NUMBER + "[.]" + NUMBER + "[.]" + NUMBER
                + "(-" + PRE + "(?:[.]" + PRE + ")*)?(?:[+][0-9A-Za-z-]+(?:[.][0-9A-Za-z-]+)*)?");
        final String[] core;
        final boolean prerelease;

        Version(String version) throws UpdateError {
            Matcher match = SEMVER.matcher(version);
            if (!match.matches()) throw new UpdateError("版本号格式不正确");
            core = new String[]{match.group(1), match.group(2), match.group(3)};
            prerelease = match.group(4) != null;
        }

        boolean newerThan(Version installed) {
            for (int i = 0; i < core.length; i++) {
                String a = core[i], b = installed.core[i];
                if (a.length() != b.length()) return a.length() > b.length();
                if (!a.equals(b)) return a.compareTo(b) > 0;
            }
            return installed.prerelease;
        }
    }

    private static URI downloadUri(String url) throws UpdateError {
        try {
            URI uri = URI.create(url);
            String host = uri.getHost() == null ? "" : uri.getHost().toLowerCase(Locale.ROOT);
            if ("https".equalsIgnoreCase(uri.getScheme()) && uri.getRawUserInfo() == null
                    && (uri.getPort() == -1 || uri.getPort() == 443)
                    && ("github.com".equals(host) || host.endsWith(".githubusercontent.com"))) return uri;
        } catch (IllegalArgumentException ignored) {
        }
        throw new UpdateError("安装包下载地址不可信");
    }

    private HttpURLConnection connect(URI uri) throws IOException {
        boolean api = API.equals(uri.toString());
        for (int redirects = 0; redirects <= 5; redirects++) {
            HttpURLConnection connection = (HttpURLConnection) uri.toURL().openConnection();
            connection.setInstanceFollowRedirects(false);
            connection.setUseCaches(false);
            connection.setConnectTimeout(10000);
            connection.setReadTimeout(10000);
            connection.setRequestProperty("User-Agent", "CouchSwipe-Android/" + currentVersion);
            connection.setRequestProperty("Accept", api ? "application/vnd.github+json" : "application/octet-stream");
            boolean success = false;
            try {
                int code = connection.getResponseCode();
                if (code == HttpURLConnection.HTTP_OK) {
                    success = true;
                    return connection;
                }
                String location = connection.getHeaderField("Location");
                if (api || location == null || !(code == 301 || code == 302 || code == 303 || code == 307 || code == 308)) {
                    throw new UpdateError("GitHub 请求失败（HTTP " + code + "）");
                }
                uri = downloadUri(uri.resolve(location).toString());
            } finally {
                if (!success) connection.disconnect();
            }
        }
        throw new UpdateError("安装包下载跳转次数过多");
    }

    private void download(Release target) throws IOException, PackageManager.NameNotFoundException {
        Files.createDirectories(apk.getParentFile().toPath());
        File part = new File(apk.getPath() + ".part");
        HttpURLConnection connection = connect(downloadUri(target.asset));
        try {
            long length = connection.getContentLengthLong();
            long expected = target.size > 0 ? target.size : length;
            long received = 0;
            int lastPercent = 0;
            try (InputStream in = connection.getInputStream(); FileOutputStream out = new FileOutputStream(part)) {
                byte[] buffer = new byte[32768];
                int count;
                while ((count = in.read(buffer)) != -1) {
                    if (closed) return;
                    received += count;
                    if (expected > 0 && received > expected) throw new UpdateError("安装包大小不匹配");
                    out.write(buffer, 0, count);
                    int percent = expected > 0 ? (int) Math.min(99, received * 100 / expected) : 0;
                    if (percent != lastPercent) {
                        lastPercent = percent;
                        post(() -> { progress = percent; publish(); });
                    }
                }
            }
            if (received < 4 || (expected > 0 && received != expected) || (length >= 0 && received != length)) {
                throw new UpdateError("安装包下载不完整");
            }
            try (DataInputStream header = new DataInputStream(new FileInputStream(part))) {
                if (header.readInt() != 0x504b0304) throw new UpdateError("安装包格式错误");
            }
            Files.move(part.toPath(), apk.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            try {
                verifyPackage(target.version);
            } catch (Exception failure) {
                Files.deleteIfExists(apk.toPath());
                throw failure;
            }
        } finally {
            connection.disconnect();
            Files.deleteIfExists(part.toPath());
        }
    }

    @SuppressWarnings("deprecation")
    private void verifyPackage(String version) throws UpdateError, PackageManager.NameNotFoundException {
        PackageManager manager = activity.getPackageManager();
        PackageInfo installed = manager.getPackageInfo(activity.getPackageName(), PackageManager.GET_SIGNATURES);
        PackageInfo update = manager.getPackageArchiveInfo(apk.getPath(), PackageManager.GET_SIGNATURES);
        if (update == null || !installed.packageName.equals(update.packageName)
                || !version.equals(update.versionName) || update.versionCode <= installed.versionCode) {
            throw new UpdateError("安装包与当前应用或发布版本不匹配");
        }
        if (installed.signatures == null || installed.signatures.length == 0
                || !Arrays.equals(installed.signatures, update.signatures)) {
            throw new UpdateError("安装包签名与当前应用不同，无法覆盖安装");
        }
    }

    private static final class UpdateError extends IOException {
        UpdateError(String message) { super(message); }
    }

    private static String reason(Exception failure, String fallback) {
        if (failure instanceof UpdateError) return failure.getMessage();
        if (failure instanceof SocketTimeoutException) return "连接 GitHub 超时，请重试";
        if (failure instanceof JSONException) return "无法读取 GitHub 发布信息";
        return fallback;
    }
}
