package org.example.vpnpoc;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashSet;
import java.util.Set;
import java.util.regex.Pattern;

/** Local release-candidate diagnostics. Never forward raw native stderr. */
final class LibboxCrashDigest {
    private static final int LIMIT = 128 * 1024;
    private static final Pattern FRAME = Pattern.compile(
            "^((?:runtime\\.|internal/runtime/|net\\.|net/netip\\.|"
            + "github\\.com/(?:amnezia-vpn|sagernet|SagerNet|nekohasekai)/)"
            + "[A-Za-z0-9_.$*/()\\[\\]-]{1,144})\\(");

    private LibboxCrashDigest() {}

    static Set<String> read(File file) throws IOException {
        if (!file.isFile()) return java.util.Collections.emptySet();
        try (FileInputStream in = new FileInputStream(file);
                ByteArrayOutputStream bytes = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[4096];
            for (int n; bytes.size() < LIMIT
                    && (n = in.read(buffer, 0, Math.min(buffer.length, LIMIT - bytes.size()))) > 0;) {
                bytes.write(buffer, 0, n);
            }
            return summarize(new String(bytes.toByteArray(), StandardCharsets.UTF_8));
        }
    }

    static Set<String> summarize(String stderr) {
        Set<String> result = new LinkedHashSet<>();
        for (String line : stderr.split("\\r?\\n")) {
            if (line.startsWith("fatal error: ")) {
                result.add("fatal");
                if (line.equals("fatal error: bulkBarrierPreWrite: unaligned arguments")) result.add("cgo_unaligned");
                if (line.contains("unexpected signal")) result.add("runtime_signal");
                if (line.contains("stack")) result.add("runtime_stack");
                if (line.contains("pointer")) result.add("runtime_pointer");
                if (line.contains("concurrent map")) result.add("concurrent_map");
            }
            if (line.startsWith("panic: ")) {
                result.add("panic");
                if (line.contains("index out of range")) result.add("index_bounds");
                if (line.contains("nil pointer")) result.add("nil_pointer");
                if (line.contains("closed channel")) result.add("closed_channel");
            }
            if (line.startsWith("SIGSEGV:")) result.add("sigsegv");
            if (line.startsWith("SIGABRT:")) result.add("sigabrt");
            var frame = FRAME.matcher(line);
            if (frame.find()) result.add(frame.group(1));
            if (result.size() >= 26) break;
        }
        return result;
    }
}
