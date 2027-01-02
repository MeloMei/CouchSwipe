package com.melomei.couchswipe;

import java.io.UnsupportedEncodingException;
import java.net.URI;
import java.net.URLDecoder;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Shared parser and LAN/mDNS validator for QR codes, deep links, and pasted pairing text.
 * Uses pure string literal validation without DNS resolution so it is safe on any thread and offline.
 */
final class PairingPayload {
    static final int DEFAULT_PORT = 17890;
    private static final Pattern TOKEN = Pattern.compile("[0-9a-fA-F]{32}");
    private static final Pattern AUTHORITY = Pattern.compile("(\\[[a-fA-F0-9:.]+\\]|[a-zA-Z0-9.-]+)(?::([0-9]{1,5}))?");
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

    static String stripZoneId(String host) {
        if (host == null) return "";
        int pct = host.indexOf('%');
        return pct >= 0 ? host.substring(0, pct) : host;
    }

    static String formatUrlHost(String host) {
        String c = normalizeHost(host);
        return c.contains(":") ? "[" + c + "]" : c;
    }

    static String normalizeHost(String host) {
        if (host == null) return "";
        String c = host.trim().toLowerCase(Locale.ROOT);
        if (c.startsWith("[") && c.endsWith("]") && c.contains(":")) return c.substring(1, c.length() - 1);
        return c.endsWith(".local.") ? c.substring(0, c.length() - 1) : c;
    }

    static boolean isLocalMdnsHost(String host) {
        String c = normalizeHost(host);
        return c.length() <= 253 && LOCAL_NAME.matcher(c).matches();
    }

    static boolean isPrivateOrLoopbackIpv4(String host) {
        int[] o = parseIpv4(normalizeHost(host));
        return o != null && (o[0] == 10 || o[0] == 127 || (o[0] == 172 && o[1] >= 16 && o[1] <= 31)
                || (o[0] == 192 && o[1] == 168) || (o[0] == 100 && o[1] >= 64 && o[1] <= 127));
    }

    static boolean isDirectHost(String host) {
        String c = normalizeHost(host);
        if (c.isEmpty()) return false;
        if ("localhost".equals(c)) return true;
        if (c.indexOf(':') >= 0) {
            byte[] v6 = parseIpv6(c);
            return v6 != null && (isIpv6Loopback(v6) || (v6[0] & 0xfe) == 0xfc);
        }
        return isPrivateOrLoopbackIpv4(c);
    }

    private static boolean isIpv6Loopback(byte[] v6) {
        for (int i = 0; i < 15; i++) {
            if (v6[i] != 0) return false;
        }
        return v6[15] == 1;
    }

    static int[] parseIpv4(String s) {
        if (s == null || s.isEmpty() || s.length() > 15) return null;
        String[] p = s.split("\\.", -1);
        if (p.length != 4) return null;
        int[] o = new int[4];
        for (int i = 0; i < 4; i++) {
            if (!IPV4_BYTE.matcher(p[i]).matches() || (o[i] = Integer.parseInt(p[i])) > 255) return null;
        }
        return o;
    }

    static byte[] parseIpv6(String s) {
        if (s == null || s.length() < 2 || s.length() > 45 || s.indexOf(':') < 0) return null;
        int dbl = s.indexOf("::");
        if (dbl >= 0 && s.indexOf("::", dbl + 1) >= 0) return null;
        if ((s.charAt(0) == ':' && dbl != 0) || (s.charAt(s.length() - 1) == ':' && dbl != s.length() - 2)) {
            return null;
        }
        String[] head = dbl == 0 ? new String[0] : (dbl < 0 ? s : s.substring(0, dbl)).split(":", -1);
        String[] tail = (dbl < 0 || dbl + 2 == s.length()) ? new String[0] : s.substring(dbl + 2).split(":", -1);

        int[] tailV4 = null;
        if (s.indexOf('.') >= 0) {
            String[] lastSide = (dbl >= 0 && tail.length > 0) ? tail : (dbl < 0 ? head : null);
            if (lastSide == null || lastSide.length == 0) return null;
            tailV4 = parseIpv4(lastSide[lastSide.length - 1]);
            if (tailV4 == null) return null;
            lastSide = stripLast(lastSide);
            if (dbl >= 0) tail = lastSide;
            else head = lastSide;
        }

        int extraGroups = tailV4 != null ? 2 : 0;
        int totalGroups = head.length + tail.length + extraGroups;
        if (dbl >= 0 ? totalGroups >= 8 : totalGroups != 8) return null;

        byte[] out = new byte[16];
        int pos = 0;
        for (String seg : head) {
            int val = parseHex16(seg);
            if (val < 0) return null;
            out[pos++] = (byte) (val >>> 8);
            out[pos++] = (byte) val;
        }
        pos = 16 - (tail.length + extraGroups) * 2;
        for (String seg : tail) {
            int val = parseHex16(seg);
            if (val < 0) return null;
            out[pos++] = (byte) (val >>> 8);
            out[pos++] = (byte) val;
        }
        if (tailV4 != null) {
            out[pos++] = (byte) tailV4[0];
            out[pos++] = (byte) tailV4[1];
            out[pos++] = (byte) tailV4[2];
            out[pos] = (byte) tailV4[3];
        }
        return out;
    }

    private static String[] stripLast(String[] arr) {
        String[] res = new String[arr.length - 1];
        System.arraycopy(arr, 0, res, 0, res.length);
        return res;
    }

    private static int parseHex16(String seg) {
        int len = seg == null ? 0 : seg.length();
        if (len < 1 || len > 4) return -1;
        int val = 0;
        for (int i = 0; i < len; i++) {
            int d = Character.digit(seg.charAt(i), 16);
            if (d < 0) return -1;
            val = (val << 4) | d;
        }
        return val;
    }

    static PairingPayload parse(String raw) {
        if (raw == null) return null;
        String value = raw.trim();
        if (value.isEmpty()) return null;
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
                port = rp == null ? DEFAULT_PORT : (rp.matches("[0-9]{1,5}") ? Integer.parseInt(rp) : 0);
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
        if (raw == null || raw.isEmpty()) return;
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
