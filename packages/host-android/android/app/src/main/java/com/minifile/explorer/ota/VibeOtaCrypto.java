package com.minifile.explorer.ota;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.Signature;
import java.security.spec.X509EncodedKeySpec;
import java.util.Arrays;

/**
 * ECDSA P-256 (SHA256withECDSA) manifest verification and streaming SHA-256 helpers.
 * Pure Java (API 24+ and JVM compatible without {@code java.util.Base64} or Android stubs).
 */
public final class VibeOtaCrypto {
    private static final char[] HEX = "0123456789abcdef".toCharArray();
    private static final int[] B64_DECODE = new int[128];

    static {
        Arrays.fill(B64_DECODE, -1);
        for (int i = 'A'; i <= 'Z'; i++) B64_DECODE[i] = i - 'A';
        for (int i = 'a'; i <= 'z'; i++) B64_DECODE[i] = 26 + (i - 'a');
        for (int i = '0'; i <= '9'; i++) B64_DECODE[i] = 52 + (i - '0');
        B64_DECODE['+'] = 62;
        B64_DECODE['/'] = 63;
    }

    private VibeOtaCrypto() {}

    /**
     * Canonical deterministic payload signed by the release script and verified by both Android
     * and iOS clients.
     */
    public static byte[] canonicalSigningPayload(
        String appId,
        String webVersion,
        int minNativeBridgeVersion,
        String bundleUrl,
        String sha256,
        long sizeBytes,
        String publishedAt
    ) {
        String text =
            "vibe-ota-v1\n"
                + "appId=" + appId + "\n"
                + "webVersion=" + webVersion + "\n"
                + "minNativeBridgeVersion=" + minNativeBridgeVersion + "\n"
                + "bundleUrl=" + bundleUrl + "\n"
                + "sha256=" + sha256 + "\n"
                + "sizeBytes=" + sizeBytes + "\n"
                + "publishedAt=" + publishedAt + "\n";
        return text.getBytes(StandardCharsets.UTF_8);
    }

    public static PublicKey parseSpkiPublicKey(String publicKeySpkiBase64) throws Exception {
        byte[] pubDer = decodeBase64Strict(publicKeySpkiBase64);
        KeyFactory kf = KeyFactory.getInstance("EC");
        return kf.generatePublic(new X509EncodedKeySpec(pubDer));
    }

    public static boolean verifyP256Signature(
        String publicKeySpkiBase64,
        byte[] payload,
        String signatureDerBase64
    ) {
        if (publicKeySpkiBase64 == null
            || publicKeySpkiBase64.isEmpty()
            || payload == null
            || signatureDerBase64 == null
            || signatureDerBase64.isEmpty()) {
            return false;
        }
        try {
            PublicKey pub = parseSpkiPublicKey(publicKeySpkiBase64);
            byte[] sigDer = decodeBase64Strict(signatureDerBase64);
            Signature sig = Signature.getInstance("SHA256withECDSA");
            sig.initVerify(pub);
            sig.update(payload);
            return sig.verify(sigDer);
        } catch (Exception e) {
            return false;
        }
    }

    static byte[] decodeBase64Strict(String raw) {
        if (raw == null) throw new IllegalArgumentException("Base64 input is null");
        String s = raw.trim();
        int len = s.length();
        if (len == 0 || (len & 3) != 0) {
            throw new IllegalArgumentException("Invalid Base64 length");
        }
        int pad = 0;
        if (s.charAt(len - 1) == '=') pad++;
        if (s.charAt(len - 2) == '=') pad++;
        byte[] out = new byte[(len / 4) * 3 - pad];
        int outPos = 0;
        for (int i = 0; i < len; i += 4) {
            int c0 = decodeBase64Char(s.charAt(i));
            int c1 = decodeBase64Char(s.charAt(i + 1));
            char ch2 = s.charAt(i + 2);
            char ch3 = s.charAt(i + 3);
            boolean lastQuad = (i + 4 == len);
            if (!lastQuad && (ch2 == '=' || ch3 == '=')) {
                throw new IllegalArgumentException("Unexpected Base64 padding before end");
            }
            if (ch2 == '=') {
                if (ch3 != '=') {
                    throw new IllegalArgumentException("Malformed Base64 padding");
                }
                if ((c1 & 0x0F) != 0) {
                    throw new IllegalArgumentException("Non-canonical Base64 padding bits");
                }
                out[outPos++] = (byte) ((c0 << 2) | (c1 >>> 4));
            } else if (ch3 == '=') {
                int c2 = decodeBase64Char(ch2);
                if ((c2 & 0x03) != 0) {
                    throw new IllegalArgumentException("Non-canonical Base64 padding bits");
                }
                out[outPos++] = (byte) ((c0 << 2) | (c1 >>> 4));
                out[outPos++] = (byte) (((c1 & 0x0F) << 4) | (c2 >>> 2));
            } else {
                int c2 = decodeBase64Char(ch2);
                int c3 = decodeBase64Char(ch3);
                out[outPos++] = (byte) ((c0 << 2) | (c1 >>> 4));
                out[outPos++] = (byte) (((c1 & 0x0F) << 4) | (c2 >>> 2));
                out[outPos++] = (byte) (((c2 & 0x03) << 6) | c3);
            }
        }
        return out;
    }

    private static int decodeBase64Char(char c) {
        if (c >= 128) {
            throw new IllegalArgumentException("Invalid Base64 character");
        }
        int v = B64_DECODE[c];
        if (v < 0) {
            throw new IllegalArgumentException("Invalid Base64 character: " + c);
        }
        return v;
    }

    public static String sha256Hex(File file) throws IOException {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] buf = new byte[32_768];
            try (FileInputStream in = new FileInputStream(file)) {
                int n;
                while ((n = in.read(buf)) >= 0) {
                    if (n > 0) md.update(buf, 0, n);
                }
            }
            return toHex(md.digest());
        } catch (IOException e) {
            throw e;
        } catch (Exception e) {
            throw new IOException("SHA-256 unavailable", e);
        }
    }

    public static String sha256Hex(byte[] bytes) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            return toHex(md.digest(bytes));
        } catch (Exception e) {
            throw new IllegalStateException("SHA-256 unavailable", e);
        }
    }

    public static boolean isValidSha256Hex(String value) {
        if (value == null || value.length() != 64) return false;
        for (int i = 0; i < 64; i++) {
            char c = value.charAt(i);
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
        }
        return true;
    }

    public static boolean constantTimeEquals(String a, String b) {
        if (a == null || b == null || a.length() != b.length()) return false;
        int diff = 0;
        for (int i = 0; i < a.length(); i++) {
            diff |= a.charAt(i) ^ b.charAt(i);
        }
        return diff == 0;
    }

    private static String toHex(byte[] bytes) {
        char[] out = new char[bytes.length * 2];
        for (int i = 0; i < bytes.length; i++) {
            int v = bytes[i] & 0xFF;
            out[i * 2] = HEX[v >>> 4];
            out[i * 2 + 1] = HEX[v & 0x0F];
        }
        return new String(out);
    }
}
