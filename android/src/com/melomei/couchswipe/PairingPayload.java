package com.melomei.couchswipe;

import android.net.Uri;

import java.util.Locale;
import java.util.regex.Pattern;

/** Single parser and .local mDNS guard shared by MainActivity and QrScannerActivity. */
final class PairingPayload {

    private static final Pattern PURE_HEX_TOKEN = Pattern.compile("^[0-9a-fA-F]{32}$");
    private static final Pattern PLAUSIBLE_QUERY_TOKEN = Pattern.compile("^[0-9A-Za-z_-]{16,128}$");

    final String scheme;
    final String host;
    final int port;
    final String token;
    final String raw;

    private PairingPayload(String scheme, String host, int port, String token, String raw) {
        this.scheme = scheme;
        this.host = host;
        this.port = port;
        this.token = token;
        this.raw = raw;
    }

    /** Returns true if host refers to a .local mDNS hostname (case-insensitive, trailing dots ignored). */
    static boolean isLocalMdnsHost(String host) {
        String normalized = normalizeHost(host);
        return !normalized.isEmpty() && normalized.toLowerCase(Locale.ROOT).endsWith(".local");
    }

    /** Strips brackets, IPv6 zone suffixes, whitespace, and trailing DNS dots. */
    static String normalizeHost(String host) {
        if (host == null) {
            return "";
        }
        String clean = host.trim();
        if (clean.startsWith("[") && clean.endsWith("]") && clean.length() >= 2) {
            clean = clean.substring(1, clean.length() - 1).trim();
        }
        int zoneIdx = clean.indexOf('%');
        if (zoneIdx >= 0) {
            clean = clean.substring(0, zoneIdx).trim();
        }
        while (clean.endsWith(".")) {
            clean = clean.substring(0, clean.length() - 1).trim();
        }
        return clean;
    }

    static String formatUrlHost(String host) {
        String clean = normalizeHost(host);
        if (clean.isEmpty()) {
            return "";
        }
        return clean.contains(":") ? "[" + clean + "]" : clean;
    }

    static PairingPayload parse(String raw) {
        if (raw == null) {
            return null;
        }
        String trimmed = raw.trim();
        if (trimmed.isEmpty()) {
            return null;
        }
        if (PURE_HEX_TOKEN.matcher(trimmed).matches()) {
            return new PairingPayload("http", "", -1, trimmed, trimmed);
        }

        String lower = trimmed.toLowerCase(Locale.ROOT);
        if (lower.startsWith("couchswipe://")) {
            return parseDeepLink(trimmed);
        }
        if (lower.startsWith("http://") || lower.startsWith("https://")) {
            return parseHttpUrl(trimmed);
        }
        return null;
    }

    private static PairingPayload parseDeepLink(String trimmed) {
        Uri uri;
        try {
            uri = Uri.parse(trimmed);
        } catch (Throwable ignored) {
            return null;
        }
        if (uri == null || !"couchswipe".equalsIgnoreCase(uri.getScheme())) {
            return null;
        }
        String hostSeg = uri.getHost();
        String path = uri.getPath();
        boolean isPairRoute = "pair".equalsIgnoreCase(hostSeg)
                || (hostSeg == null && "/pair".equalsIgnoreCase(path));
        if (!isPairRoute) {
            return null;
        }
        String token = extractToken(uri);
        if (!isPlausibleToken(token)) {
            return null;
        }
        String targetHost = normalizeHost(extractParam(uri, "host"));
        int targetPort = parsePort(extractParam(uri, "port"), -1);
        return new PairingPayload("http", targetHost, targetPort, token, trimmed);
    }

    private static PairingPayload parseHttpUrl(String trimmed) {
        Uri uri;
        try {
            uri = Uri.parse(trimmed);
        } catch (Throwable ignored) {
            return null;
        }
        if (uri == null || uri.getScheme() == null) {
            return null;
        }
        String scheme = uri.getScheme().toLowerCase(Locale.ROOT);
        if (!"http".equals(scheme) && !"https".equals(scheme)) {
            return null;
        }
        String host = normalizeHost(uri.getHost());
        if (host.isEmpty()) {
            return null;
        }
        String token = extractToken(uri);
        if (!isPlausibleToken(token)) {
            return null;
        }
        int defaultPort = "https".equals(scheme) ? 443 : 80;
        int rawPort = uri.getPort();
        int port = (rawPort > 0 && rawPort <= 65535) ? rawPort : defaultPort;
        return new PairingPayload(scheme, host, port, token, trimmed);
    }

    private static String extractToken(Uri uri) {
        String value = extractParam(uri, "t");
        if (value == null || value.isEmpty()) {
            value = extractParam(uri, "token");
        }
        return value == null ? "" : value.trim();
    }

    private static String extractParam(Uri uri, String key) {
        try {
            String value = uri.getQueryParameter(key);
            if (value != null && !value.trim().isEmpty()) {
                return value.trim();
            }
            String fragment = uri.getEncodedFragment();
            if (fragment != null && !fragment.isEmpty()) {
                String fragVal = Uri.parse("http://placeholder/?" + fragment).getQueryParameter(key);
                if (fragVal != null && !fragVal.trim().isEmpty()) {
                    return fragVal.trim();
                }
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    private static boolean isPlausibleToken(String token) {
        return token != null && PLAUSIBLE_QUERY_TOKEN.matcher(token).matches();
    }

    private static int parsePort(String rawPort, int fallback) {
        if (rawPort == null || rawPort.isEmpty()) {
            return fallback;
        }
        try {
            int parsed = Integer.parseInt(rawPort.trim());
            return (parsed > 0 && parsed <= 65535) ? parsed : fallback;
        } catch (NumberFormatException ignored) {
            return fallback;
        }
    }
}
