package com.melomei.couchswipe;

import java.io.UnsupportedEncodingException;
import java.net.*;
import java.util.*;
import java.util.regex.*;

/** Shared parser and LAN/mDNS validator for QR codes, deep links, and pasted pairing text. */
final class PairingPayload {
    static final int DEFAULT_PORT = 17890;
    private static final Pattern TOKEN = Pattern.compile("[0-9a-fA-F]{32}");
    private static final Pattern AUTHORITY = Pattern.compile("(\\[[a-fA-F0-9:.]+\\]|[a-zA-Z0-9.-]+)(?::([0-9]+))?");
    private static final Pattern LOCAL_NAME = Pattern.compile("(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+local");
    private static final Pattern IPV4_BYTE = Pattern.compile("0|[1-9][0-9]{0,2}");

    final String scheme, host, token;
    final int port;

    private PairingPayload(String scheme, String host, int port, String token) {
        this.scheme = scheme;
        this.host = host;
        this.port = port;
        this.token = token;
    }

    String toJson() {
        String base = "{\"host\":\"" + host + "\",\"port\":" + port
                + ",\"token\":\"" + token + "\",\"isLocal\":" + isLocalMdnsHost(host);
        return "https".equals(scheme) ? base + ",\"scheme\":\"https\"}" : base + "}";
    }

    static boolean isValidToken(String token) { return token != null && TOKEN.matcher(token).matches(); }
    static boolean isValidPort(int port) { return port >= 1 && port <= 65535; }
    static String formatUrlHost(String host) {
        String c = normalizeHost(host);
        return c.contains(":") ? "[" + c + "]" : c;
    }

    static String normalizeHost(String host) {
        if (host == null) return "";
        String c = host.toLowerCase(Locale.ROOT);
        if (c.startsWith("[") && c.endsWith("]") && c.contains(":")) return c.substring(1, c.length() - 1);
        return c.endsWith(".local.") ? c.substring(0, c.length() - 1) : c;
    }

    static boolean isLocalMdnsHost(String host) {
        String c = normalizeHost(host);
        return c.length() <= 253 && LOCAL_NAME.matcher(c).matches();
    }

    static boolean isDirectHost(String host) {
        String c = normalizeHost(host);
        if ("localhost".equals(c)) return true;
        if (c.contains(":")) {
            if (!c.matches("[0-9a-f:.]+")) return false;
            try {
                InetAddress a = InetAddress.getByName(c);
                return a instanceof Inet6Address && (a.isLoopbackAddress() || (a.getAddress()[0] & 0xfe) == 0xfc);
            } catch (UnknownHostException e) { return false; }
        }
        String[] p = c.split("\\.", -1);
        if (p.length != 4) return false;
        int[] o = new int[4];
        for (int i = 0; i < 4; i++) {
            if (!IPV4_BYTE.matcher(p[i]).matches() || (o[i] = Integer.parseInt(p[i])) > 255) return false;
        }
        return o[0] == 10 || o[0] == 127 || (o[0] == 172 && o[1] >= 16 && o[1] <= 31)
                || (o[0] == 192 && o[1] == 168) || (o[0] == 100 && o[1] >= 64 && o[1] <= 127);
    }

    static PairingPayload parse(String raw) {
        if (raw == null) return null;
        String value = raw.trim();
        if (isValidToken(value)) return new PairingPayload("http", "", 0, value);
        try {
            URI uri = URI.create(value);
            String path = uri.getRawPath();
            if (!("".equals(path) || "/".equals(path) || "/pair".equals(path))) return null;
            Map<String, String> params = new HashMap<>(4);
            readParams(params, uri.getRawQuery());
            readParams(params, uri.getRawFragment());
            String token = params.get("t"), scheme = uri.getScheme(), host;
            if (!isValidToken(token)) return null;
            int port;
            if ("couchswipe".equalsIgnoreCase(scheme)) {
                if (!"pair".equalsIgnoreCase(uri.getRawAuthority())) return null;
                host = normalizeHost(params.get("host"));
                String rp = params.get("port");
                port = rp == null ? DEFAULT_PORT : (rp.matches("[0-9]+") ? Integer.parseInt(rp) : 0);
                scheme = "http";
            } else if ("http".equalsIgnoreCase(scheme) || "https".equalsIgnoreCase(scheme)) {
                Matcher auth = uri.getRawAuthority() == null ? null : AUTHORITY.matcher(uri.getRawAuthority());
                if (auth == null || !auth.matches()) return null;
                scheme = scheme.toLowerCase(Locale.ROOT);
                host = normalizeHost(auth.group(1));
                port = auth.group(2) != null ? Integer.parseInt(auth.group(2)) : ("https".equals(scheme) ? 443 : 80);
            } else return null;
            return isValidPort(port) && (isDirectHost(host) || isLocalMdnsHost(host))
                    ? new PairingPayload(scheme, host, port, token) : null;
        } catch (IllegalArgumentException | UnsupportedEncodingException e) { return null; }
    }

    private static void readParams(Map<String, String> params, String raw) throws UnsupportedEncodingException {
        if (raw == null) return;
        for (String part : raw.split("&")) {
            int sep = part.indexOf('=');
            String key = URLDecoder.decode(sep < 0 ? part : part.substring(0, sep), "UTF-8");
            if ("token".equals(key)) key = "t";
            if (("t".equals(key) || "host".equals(key) || "port".equals(key))
                    && params.put(key, sep < 0 ? "" : URLDecoder.decode(part.substring(sep + 1), "UTF-8")) != null) {
                throw new IllegalArgumentException();
            }
        }
    }
}
