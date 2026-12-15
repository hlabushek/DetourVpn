package org.example.vpnpoc;

import org.junit.Test;
import static org.junit.Assert.assertEquals;

public final class TrafficRateSampleTest {
    private static final TrafficRateSample.Fence SAME =
            new TrafficRateSample.Fence(3, 35, 0, 12, "test-connection", "test-runtime");

    private static TrafficRateSample.Reading read(long elapsed, long rx, long tx) {
        return new TrafficRateSample.Reading(SAME, elapsed, rx, tx);
    }

    @Test public void actualElapsedAndPairedDeltasGiveDirectionalRates() {
        var result = TrafficRateSample.compare(read(28_000, 700_000, 30_000),
                read(40_000, 15_100_000, 2_430_000));
        assertEquals("ok", result.status());
        assertEquals(9_600, result.downKbit());
        assertEquals(1_600, result.upKbit());
    }

    @Test public void idleAndUploadOnlyAreDifferent() {
        assertEquals("idle", TrafficRateSample.compare(read(0, 8, 24),
                read(10_000, 9, 300)).status());
        var upload = TrafficRateSample.compare(read(0, 8, 24),
                read(10_000, 8, 1_000_024));
        assertEquals("ok", upload.status());
        assertEquals(0, upload.downKbit());
        assertEquals(800, upload.upKbit());
    }

    @Test public void resetsAndWeirdTimesDoNotBecomeResults() {
        var baseline = read(50_000, 5000, 9000);
        for (var end : new TrafficRateSample.Reading[] {
                null, read(60_000, 4999, 20_000), read(60_000, 20_000, 8999),
                read(59_000, 90_000, 90_000), read(70_000, 90_000, 90_000),
                read(60_000, Long.MAX_VALUE, 90_000)
        }) {
            assertEquals("interrupted", TrafficRateSample.compare(baseline, end).status());
        }
    }

    @Test public void differentPeerPathOrRestartRejectEvenMonotonicByteCounters() {
        var baseline = read(5000, 1000, 1000);
        for (var changed : new TrafficRateSample.Fence[] {
                new TrafficRateSample.Fence(4, 35, 0, 12, "test-connection", "test-runtime"),
                new TrafficRateSample.Fence(3, 36, 0, 12, "test-connection", "test-runtime"),
                new TrafficRateSample.Fence(3, 35, 1, 12, "test-connection", "test-runtime"),
                new TrafficRateSample.Fence(3, 35, 0, 13, "test-connection", "test-runtime"),
                new TrafficRateSample.Fence(3, 35, 0, 12, "test-new-link", "test-runtime"),
                new TrafficRateSample.Fence(3, 35, 0, 12, "test-connection", "test-new-runtime")
        }) {
            var later = new TrafficRateSample.Reading(changed, 15_000, 8000, 9000);
            assertEquals("interrupted", TrafficRateSample.compare(baseline, later).status());
        }
    }
}
