package org.example.vpnpoc;

/** ADR-214: pure, advisory rate calculation from two snapshots of the same VPN data path. */
final class TrafficRateSample {
    static final long SAMPLE_MS = 10_000;
    private static final long MAX_SAMPLE_MS = 14_000;
    private static final long MIN_DATA_BYTES = 4096;
    /** A deliberately generous limit to reject a broken or reassigned counter as a spike. */
    private static final long MAX_KBIT_PER_SECOND = 10_000_000;

    record Fence(long commandGeneration, long startedAt, int restarts, long networkChangedAt,
            String connection, String runtime) {}
    record Reading(Fence fence, long elapsedMs, long received, long sent) {}
    record Result(String status, long downKbit, long upKbit) {
        static Result status(String code) { return new Result(code, 0, 0); }
    }

    private TrafficRateSample() {}

    static Result compare(Reading start, Reading end) {
        if (start == null || end == null || start.fence == null || !start.fence.equals(end.fence)
                || start.elapsedMs < 0 || end.elapsedMs < start.elapsedMs
                || start.received < 0 || start.sent < 0
                || end.received < start.received || end.sent < start.sent) {
            return Result.status("interrupted");
        }
        long elapsed = end.elapsedMs - start.elapsedMs;
        if (elapsed < SAMPLE_MS || elapsed > MAX_SAMPLE_MS) return Result.status("interrupted");
        long rx = end.received - start.received;
        long tx = end.sent - start.sent;
        long down = Math.round(rx * 8.0 / elapsed); // bits/ms = decimal kbit/s.
        long up = Math.round(tx * 8.0 / elapsed);
        if (down > MAX_KBIT_PER_SECOND || up > MAX_KBIT_PER_SECOND) {
            return Result.status("interrupted");
        }
        if (rx < MIN_DATA_BYTES && tx < MIN_DATA_BYTES - rx) return Result.status("idle");
        return new Result("ok", down, up);
    }
}
