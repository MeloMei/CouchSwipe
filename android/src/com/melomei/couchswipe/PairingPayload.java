package com.melomei.couchswipe;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.UnsupportedEncodingException;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.URI;
import java.net.URLDecoder;
import java.net.UnknownHostException;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** The scanner, Android deep links and WebView paste all use this parser. */
final class PairingPayload {
    static final int DEFAULT_PORT = 17890;
    private static final Pattern TOKEN = Pattern.compile("[0-9a-fA-F]{32}");
    private static final Pattern AUTHORITY = Pattern.compile(
            "(\\[[a-fA-F0-9:.]+\\]|[a-zA-Z0-9.-]+)(?::([0-9]+))?");
    private static final Pattern LOCAL_NAME = Pattern.compile(
            "(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+local");
    private static final Pattern IPV4_BYTE = Pattern.compile("0|[1-9][0-9]{0,2}");

    final String scheme;
    final String host;
    final int port;
    final String token;

    private PairingPayload(String scheme, String host, int port, String token) {
        this.scheme = scheme;
        this.host = host;
        this.port = port;
        this.token = token;
    }

    String toJson() {
        try {
            JSONObject obj = new JSONObject().put("host", host).put("port", port)
                    .put("token", token).put("isLocal", isLocalMdnsHost(host));
            if ("https".equals(scheme)) obj.put("scheme", scheme);
            return obj.toString();
        } catch (JSONException impossible) {
            throw new IllegalStateException(impossible);
        }
    }

    static boolean isValidToken(String token) {
        return token != null && TOKEN.matcher(token).matches();
    }

    static boolean isValidPort(int port) {
        return port >= 1 && port <= 65535;
    }

    static String normalizeHost(String host) {
        if (host == null) return "";
        String clean = host.toLowerCase(Locale.ROOT);
        if (clean.startsWith("[") && clean.endsWith("]") && clean.contains(":")) {
            return clean.substring(1, clean.length() - 1);
        }
        if (clean.endsWith(".local.")) return clean.substring(0, clean.length() - 1);
        return clean;
    }

    static boolean isLocalMdnsHost(String host) {
        String clean = normalizeHost(host);
        return clean.length() <= 253 && LOCAL_NAME.matcher(clean).matches();
    }

    static boolean isDirectHost(String host) {
        String clean = normalizeHost(host);
        if ("localhost".equals(clean)) return true;
        if (clean.contains(":")) {
            // Only IPv6 literals may reach InetAddress. Never resolve a scanned DNS name.
            if (!clean.matches("[0-9a-f:.]+")) return false;
            try {
                InetAddress address = InetAddress.getByName(clean);
                return address instanceof Inet6Address
                        && (address.isLoopbackAddress() || (address.getAddress()[0] & 0xfe) == 0xfc);
            } catch (UnknownHostException ignored) {
                return false;
            }
        }
        String[] parts = clean.split("\\.", -1);
        if (parts.length != 4) return false;
        for (String part : parts) {
            if (!IPV4_BYTE.matcher(part).matches() || Integer.parseInt(part) > 255) return false;
        }
        int a = Integer.parseInt(parts[0]);
        int b = Integer.parseInt(parts[1]);
        return a == 10 || a == 127 || (a == 172 && b >= 16 && b <= 31)
                || (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127);
    }

    static String formatUrlHost(String host) {
        String clean = normalizeHost(host);
        return clean.contains(":") ? "[" + clean + "]" : clean;
    }

    static PairingPayload parse(String raw) {
        if (raw == null) return null;
        String value = raw.trim();
        if (isValidToken(value)) return new PairingPayload("http", "", 0, value);
        try {
            URI uri = URI.create(value);
            String path = uri.getRawPath();
            if (!("".equals(path) || "/".equals(path) || "/pair".equals(path))) return null;
            Map<String, String> params = new HashMap<>();
            readParams(params, uri.getRawQuery());
            readParams(params, uri.getRawFragment());
            String token = params.get("t");
            if (!isValidToken(token)) return null;

            String scheme = uri.getScheme();
            String host;
            int port;
            if ("couchswipe".equalsIgnoreCase(scheme)) {
                if (!"pair".equalsIgnoreCase(uri.getRawAuthority())) return null;
                host = normalizeHost(params.get("host"));
                String rawPort = params.get("port");
                if (rawPort != null && !rawPort.matches("[0-9]+")) return null;
                port = rawPort == null ? DEFAULT_PORT : Integer.parseInt(rawPort);
                scheme = "http";
            } else {
                if (!"http".equalsIgnoreCase(scheme) && !"https".equalsIgnoreCase(scheme)) return null;
                if (uri.getRawAuthority() == null) return null;
                Matcher authority = AUTHORITY.matcher(uri.getRawAuthority());
                if (!authority.matches()) return null;
                scheme = scheme.toLowerCase(Locale.ROOT);
                host = normalizeHost(authority.group(1));
                int defaultPort = "https".equals(scheme) ? 443 : 80;
                port = authority.group(2) == null ? defaultPort : Integer.parseInt(authority.group(2));
            }
            if (!isValidPort(port) || !(isDirectHost(host) || isLocalMdnsHost(host))) return null;
            return new PairingPayload(scheme, host, port, token);
        } catch (IllegalArgumentException malformed) {
            return null;
        }
    }

    private static void readParams(Map<String, String> params, String raw) {
        if (raw == null) return;
        for (String part : raw.split("&")) {
            int sep = part.indexOf('=');
            String key = decode(sep < 0 ? part : part.substring(0, sep));
            if ("token".equals(key)) key = "t";
            if (!"t".equals(key) && !"host".equals(key) && !"port".equals(key)) continue;
            if (params.containsKey(key)) throw new IllegalArgumentException();
            params.put(key, sep < 0 ? "" : decode(part.substring(sep + 1)));
        }
    }

    private static String decode(String value) {
        try {
            return URLDecoder.decode(value, "UTF-8");
        } catch (UnsupportedEncodingException impossible) {
            throw new AssertionError(impossible);
        }
    }
}
