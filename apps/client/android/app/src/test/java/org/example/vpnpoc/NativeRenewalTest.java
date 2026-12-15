package org.example.vpnpoc;

import org.junit.Test;
import static org.junit.Assert.*;

public class NativeRenewalTest {
    static final String C = "11111111-1111-1111-1111-111111111111";
    static final String R = "22222222-2222-2222-2222-222222222222";
    static final String W = "33333333-3333-3333-3333-333333333333";

    static NativeRenewal plan(int seconds) {
        return new NativeRenewal(C, R, W, 1, 16777216, seconds);
    }

    /** ADR-142: long windows renew 2 min after the grant; 90 s windows keep 55 s. */
    /** ADR-152: a slow worker is "try again"; anything else still ends the renewal. */
    @Test public void aTimedOutRenewalViewIsBusyAndEveryOtherFailureStopsTheRenewal() {
        assertTrue(NativeRenewal.viewBusy(new java.util.concurrent.TimeoutException()));
        assertFalse(NativeRenewal.viewBusy(new IllegalStateException()));
        assertFalse(NativeRenewal.viewBusy(new java.util.concurrent.ExecutionException(
                new IllegalStateException())));
        assertFalse(NativeRenewal.viewBusy(new InterruptedException()));
        assertFalse(NativeRenewal.viewBusy(null));
        assertTrue(NativeRenewal.WORKER_BUSY_RETRY_MS > 0
                && NativeRenewal.WORKER_BUSY_RETRY_MS < NativeRenewal.AWAKE_CHECK_MS);
    }

    @Test public void longWindowsRenewTwoMinutesAfterGrantAndShortOnesKeepLegacyThreshold() {
        assertEquals(780000, plan(900).renewBeforeMs());
        assertEquals(55000, plan(90).renewBeforeMs());
        assertEquals(55000, plan(120).renewBeforeMs());
        NativeRenewal p = plan(900);
        assertFalse(p.due(780001, -1));
        assertTrue(p.due(780000, -1));
        assertEquals(1000, p.idleDelayMs(780500));
        assertEquals(120000, p.idleDelayMs(900000));
    }

    /**
     * ADR-142: when the planned check runs on time and its burst fails, at least 12 minutes of the
     * window are left for retries (was about 9.5); when that check is deferred by a 9-minute Doze
     * gap measured from the planned time, a failed burst still leaves time for another wake-up.
     */
    @Test public void marginLeavesRoomForRetriesAfterAFailedBurst() {
        NativeRenewal p = plan(900);
        long window = 900000 - NativeRenewal.SAFETY_MS;
        long planned = p.idleDelayMs(window);
        assertTrue(window - planned - NativeRenewal.BURST_BUDGET_MS >= 12 * 60000);
        long deferred = planned + 9 * 60000;
        assertTrue(window - deferred - NativeRenewal.BURST_BUDGET_MS > 3 * 60000);
    }

    @Test public void halfTheBudgetTriggersRenewalAndCounterResetRebaselines() {
        NativeRenewal p = plan(900);
        assertFalse(p.due(890000, 1000));
        assertFalse(p.due(890000, 1000 + 8388607));
        assertTrue(p.due(890000, 1000 + 8388608));
        assertFalse(p.due(890000, 10)); // reset counter starts a fresh baseline
    }

    @Test public void confirmedPostResumesGetOnlyUntilBoundedFallback() {
        var p = plan(3600);
        String key = p.beginIntent(1000);
        assertTrue(p.needsPost(1000));
        p.noteAccepted(C, R, key, 2, 1200);
        assertFalse(p.needsPost(3200));
        assertEquals(key, p.beginIntent(3200));
        assertEquals(1000, p.intentAtElapsed);
        assertEquals(1, p.generation); // POST is never authority to advance.
        assertEquals(W, p.windowId);
        assertFalse(p.needsPost(41199));
        assertTrue(p.needsPost(41200)); // Node never acknowledged; allow same-key replay.
        assertEquals(key, p.beginIntent(41200));
        p.noteAccepted(C, R, key, 2, 41400);
        p.forgetAcceptance(); // Old generation still active.
        assertTrue(p.needsPost(41401));
        assertEquals(key, p.beginIntent(41401));
    }

    @Test public void unconfirmedOrWrongHoldCannotSuppressTheRequest() {
        var p = plan(3600);
        String key = p.beginIntent(1000);
        p.noteAccepted(R, R, key, 2, 1500);
        p.noteAccepted(C, C, key, 2, 1500);
        p.noteAccepted(C, R, W, 2, 1500);
        p.noteAccepted(C, R, key, 1, 1500);
        p.noteAccepted(C, R, key, 2, 999);
        assertTrue(p.needsPost(2000));
        assertEquals(key, p.beginIntent(2000));
        assertEquals(1000, p.intentAtElapsed);
    }

    @Test public void rateLimitSurvivesQueuedWakesAndAdoptionClearsIntentState() {
        var p = plan(3600);
        String key = p.beginIntent(1000);
        assertEquals(0, p.rateLimitWaitMs(1000));
        p.rateLimited(1200, 0);
        assertEquals(4000, p.rateLimitWaitMs(1200));
        assertEquals(2000, p.rateLimitWaitMs(3200));
        assertEquals(0, p.rateLimitWaitMs(5200));
        assertTrue(p.needsPost(5200)); // POST rejected; retry same key.
        p.noteAccepted(C, R, key, 2, 5300);
        p.rateLimited(5400, 0);
        assertEquals(8000, p.rateLimitWaitMs(5400));
        assertFalse(p.needsPost(13400)); // GET rejected: do not repeat the accepted POST.
        p.rateLimited(13500, 1);
        assertEquals(20000, p.rateLimitWaitMs(13500));
        p.rateLimited(33600, 1);
        assertEquals(20000, p.rateLimitWaitMs(33600));
        assertEquals(key, p.beginIntent(53600));
        assertEquals(1000, p.intentAtElapsed);
        p.noteAccepted(C, R, key, 2, 53700);
        p.adopted(2, key, 0);
        assertTrue(p.needsPost(53800));
        assertEquals(0, p.rateLimitWaitMs(53800));
        assertNotEquals(key, p.beginIntent(53800));
        p.rateLimited(54000, 0);
        assertEquals(4000, p.rateLimitWaitMs(54000));
    }

    @Test public void throttleOrPendingNeverResurrectAnExpiredGrant() {
        var p = plan(90);
        String key = p.beginIntent(1000);
        p.noteAccepted(C, R, key, 2, 2000);
        p.rateLimited(84000, 0);
        assertEquals(key, p.beginIntent(88000));
        assertThrows(IllegalStateException.class, () -> p.adopt(C, R, key, 2,
                "2026-11-10T21:00:00Z", "2026-11-10T21:01:30Z", 88000,
                NativeRenewal.parseUtcMillis("2026-11-10T21:01:27Z")));
    }

    @Test public void intentKeyIsStableAcrossRetries() {
        NativeRenewal p = plan(900);
        String key = p.beginIntent(1000);
        assertEquals(key, p.beginIntent(5000));
        assertEquals(1000, p.intentAtElapsed);
        assertTrue(p.due(899000, -1));
    }

    @Test public void backoffGrowsIsCappedAndNeverPassesTheSafetyMargin() {
        NativeRenewal p = plan(900);
        assertEquals(1000, p.backoffMs(500000, 0));
        assertEquals(2000, p.backoffMs(500000, 0));
        for (int i = 0; i < 20; i++) p.backoffMs(500000, 0.999);
        assertTrue(p.backoffMs(500000, 0.999) <= NativeRenewal.MAX_BACKOFF_MS);
        assertEquals(4000, p.backoffMs(10000, 0.5));
        assertEquals(500, p.backoffMs(6100, 0.5));
    }

    @Test public void adoptsOnlyTheNextWindowOfThisIntent() {
        NativeRenewal p = plan(900);
        long wall = NativeRenewal.parseUtcMillis("2026-11-10T21:00:00Z");
        String key = p.beginIntent(100000);
        long end = p.adopt(C, R, key, 2, "2026-11-10T21:00:00.000000Z",
                "2026-11-10T21:15:00Z", 101000, wall);
        assertEquals(100000 + 900000 - 6000, end);
        assertThrows(IllegalStateException.class,
                () -> p.adopt(C, R, key, 3, "2026-11-10T21:00:00Z", "2026-11-10T21:15:00Z", 101000, wall));
        assertThrows(IllegalStateException.class,
                () -> p.adopt(C, W, key, 2, "2026-11-10T21:00:00Z", "2026-11-10T21:15:00Z", 101000, wall));
        assertThrows(IllegalStateException.class,
                () -> p.adopt(C, R, W, 2, "2026-11-10T21:00:00Z", "2026-11-10T21:15:00Z", 101000, wall));
        // Longer than requested, or a device clock more than 5 minutes off: refused.
        assertThrows(IllegalStateException.class,
                () -> p.adopt(C, R, key, 2, "2026-11-10T21:00:00Z", "2026-11-10T21:15:01Z", 101000, wall));
        assertThrows(IllegalStateException.class,
                () -> p.adopt(C, R, key, 2, "2026-11-10T20:00:00Z", "2026-11-10T20:10:00Z", 101000, wall));
        assertThrows(IllegalStateException.class,
                () -> p.adopt(C, R, key, 2, "2026-11-10T21:05:01Z", "2026-11-10T21:15:00Z", 101000, wall));
        // ADR-123: a clock a few seconds or minutes off still renews; the deadline is monotonic.
        assertEquals(100000 + 595000 - 6000, p.adopt(C, R, key, 2, "2026-11-10T21:00:05Z",
                "2026-11-10T21:10:00Z", 101000, wall));
        assertEquals(100000 + 900000 - 6000, p.adopt(C, R, key, 2, "2026-11-10T20:56:00Z",
                "2026-11-10T21:11:00Z", 101000, wall));
        p.adopted(2, key, 42);
        assertEquals(2, p.generation);
        assertNull(p.intentKey);
        assertEquals(0, p.failures);
    }

    @Test public void parsesOnlyUtcTimestamps() {
        assertEquals(1789074000190L, NativeRenewal.parseUtcMillis("2026-09-10T21:00:00.190912Z"));
        assertEquals(1789074000000L, NativeRenewal.parseUtcMillis("2026-09-10T21:00:00+00:00"));
        assertThrows(IllegalStateException.class,
                () -> NativeRenewal.parseUtcMillis("2026-09-10T21:00:00+03:00"));
        assertThrows(IllegalStateException.class,
                () -> NativeRenewal.parseUtcMillis("2026-02-30T21:00:00Z"));
        assertThrows(IllegalStateException.class, () -> NativeRenewal.parseUtcMillis(null));
    }

    @Test public void rejectsInvalidConfiguration() {
        assertThrows(IllegalArgumentException.class,
                () -> new NativeRenewal("x", R, W, 1, 16777216, 900));
        assertThrows(IllegalArgumentException.class,
                () -> new NativeRenewal(C, R, W, 1, 1024, 900));
        assertThrows(IllegalArgumentException.class,
                () -> new NativeRenewal(C, R, W, 1, 16777216, 3601));
        new NativeRenewal(C, R, W, 1, 16777216, 3600); // ADR-150 upper bound accepted
    }

    /** ADR-118: retries inside one wake-up, bounded by count, time and the window margin. */
    @Test public void burstRetriesStayInsideTheWakeUp() {
        assertEquals(2000, NativeRenewal.burstDelayMs(1, 0, 600000));
        assertEquals(4000, NativeRenewal.burstDelayMs(2, 5000, 600000));
        assertEquals(8000, NativeRenewal.burstDelayMs(3, 15000, 600000));
        // Fourth attempt was the last one.
        assertEquals(-1, NativeRenewal.burstDelayMs(4, 20000, 600000));
        // No attempt may start at or after the 30 s budget.
        assertEquals(-1, NativeRenewal.burstDelayMs(1, 28000, 600000));
        assertEquals(2000, NativeRenewal.burstDelayMs(1, 27999, 600000));
        // Never sleep into the 6 s safety margin of the window.
        assertEquals(-1, NativeRenewal.burstDelayMs(1, 0, 8000));
        assertEquals(2000, NativeRenewal.burstDelayMs(1, 0, 8001));
        // Nonsense input never yields a retry.
        assertEquals(-1, NativeRenewal.burstDelayMs(0, 0, 600000));
        assertEquals(-1, NativeRenewal.burstDelayMs(1, -1, 600000));
    }

    /** ADR-121: restore-engine wake-ups every 4 minutes, never into the window's safety margin. */
    @Test public void restoreWakeUpsStayInsideTheWindow() {
        assertEquals(240000, NativeRenewal.restoreWakeDelayMs(900000));
        assertEquals(240000, NativeRenewal.restoreWakeDelayMs(246000));
        assertEquals(100000, NativeRenewal.restoreWakeDelayMs(106000));
        assertEquals(1000, NativeRenewal.restoreWakeDelayMs(7000));
        assertEquals(-1, NativeRenewal.restoreWakeDelayMs(6999));
        assertEquals(-1, NativeRenewal.restoreWakeDelayMs(0));
    }

    @Test public void burstTriggersBeforeHalfBudgetWithOneSecondAwakeSample() {
        var p = plan(3600);
        assertFalse(p.due(3_600_000, 0, true, 0));
        long first = p.awakeDelayMs(3_600_000, true, true, true, 0);
        assertEquals(1000, first);
        // 50 Mbps after one second; only 1.68 s remains before the modeled 16 MiB ceiling.
        long traffic = 6_250_000;
        assertTrue(traffic < p.budgetBytes / 2);
        assertTrue(p.due(3_599_000, traffic, true, first));
        String intent = p.beginIntent(first);
        assertEquals(intent, p.beginIntent(first + 1));
    }

    @Test public void tinyOrOldSamplesDoNotReserveEarly() {
        var small = plan(3600);
        assertFalse(small.due(3_600_000, 0, true, 0));
        assertFalse(small.due(3_599_900, 2_000_000, true, 100));

        var old = plan(3600);
        assertFalse(old.due(3_600_000, 0, true, 0));
        assertFalse(old.due(3_597_999, 6_250_000, true, 2001));
        assertTrue(old.due(3_597_000, 8_388_608, true, 3000));
    }

    @Test public void unknownOrResetCountersDoNotCreateForecasts() {
        var p = plan(3600);
        assertFalse(p.due(3_600_000, 1_000_000, true, 0));
        assertFalse(p.due(3_599_000, 3_000_000, true, 1000));
        assertFalse(p.due(3_598_000, 2_000_000, true, 2000)); // Reset above the old baseline.
        assertEquals(2_000_000, p.trafficBaseline);
        assertFalse(p.due(3_597_000, -1, true, 3000));
        assertFalse(p.due(3_596_000, 7_000_000, true, 4000)); // First valid sample after gap.
        assertEquals(30_000, p.awakeDelayMs(3_596_000, true, true, false, 4000));
        assertTrue(p.due(600_000, -1, true, 5000)); // Deadline fallback still works.
    }

    @Test public void fastSamplingTracksActiveTransferButLeavesIdleAndDeadlineAlarmsAlone() {
        var p = plan(3600);
        assertFalse(p.due(3_600_000, 0, true, 0));
        assertEquals(30_000, p.awakeDelayMs(3_600_000, true, false, true, 0));
        assertFalse(p.due(3_599_000, 1_000, true, 1000));
        assertEquals(1000, p.awakeDelayMs(3_599_000, true, false, true, 1000));
        assertEquals(30_000, p.awakeDelayMs(3_588_999, true, false, true, 11_001));
        assertEquals(5000, p.awakeDelayMs(605_000, true, false, true, 11_001));
        assertEquals(120_000, p.idleDelayMs(3_600_000, false));
    }

    @Test public void newGrantClearsRateButCountsBytesDuringRotation() {
        var p = plan(3600);
        assertFalse(p.due(3_600_000, 0, true, 0));
        assertTrue(p.due(3_599_000, 6_250_000, true, 1000));
        String next = p.beginIntent(1000);
        p.adopted(2, next, 6_250_000);
        assertFalse(p.due(3_600_000, 11_250_000, true, 1300));
        assertTrue(p.due(3_599_000, 14_638_608, true, 2300));
    }

    @Test public void armedAlarmIsReusedOnlyWhileFutureAndTargetIsStable() {
        assertTrue(NativeRenewal.sameAlarm(1500, 9000, 9100));
        assertFalse(NativeRenewal.sameAlarm(9000, 9000, 9100));
        assertFalse(NativeRenewal.sameAlarm(1500, 9000, 7500));
        assertFalse(NativeRenewal.sameAlarm(1500, -1, 9000));
    }

    @Test public void actualExactRefusalKeepsEarlierFallbackLeadThroughWake() {
        var p = plan(900);
        assertFalse(p.due(780_000, -1, p.useExactAlarm(true)));
        p.exactAlarmRefused();
        assertFalse(p.useExactAlarm(true));
        assertTrue(p.due(780_000, -1, p.useExactAlarm(true)));
        assertEquals(120_000, p.idleDelayMs(900_000, p.useExactAlarm(true)));
        String key = p.beginIntent(10);
        p.rateLimited(10, 0);
        // An early path signal still sees the same gate and cannot create another key.
        assertEquals(3_000, p.rateLimitWaitMs(1_010));
        assertEquals(key, p.beginIntent(1_010));
        p.adopted(2, key, 0);
        assertTrue(p.useExactAlarm(true));
        assertFalse(p.useExactAlarm(false));
    }

    @Test public void slowNetworkCannotSpendTheRetryMarginTwice() {
        long left = NativeRenewal.remainingAfterIo(17_000, 100, 10_100);
        assertEquals(7_000, left);
        assertEquals(-1, NativeRenewal.burstDelayMs(1, 10_000, left));
        assertEquals(1_000, plan(900).backoffMs(left, 0.9));
        assertEquals(0, NativeRenewal.remainingAfterIo(17_000, 100, 17_200));
    }
}
