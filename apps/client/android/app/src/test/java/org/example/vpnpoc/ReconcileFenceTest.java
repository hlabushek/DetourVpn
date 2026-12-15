package org.example.vpnpoc;

import java.util.Map;
import org.junit.Test;
import static org.junit.Assert.*;

public final class ReconcileFenceTest {
    @Test public void delayedStopCannotStopReplacement() {
        var current = Map.<String, Object>of("up", true, "connection", "second",
                "windowGeneration", 7L, "restoreActive", false);
        assertFalse(ReconcileFence.matches(6L, 7L, true, "second", 7, false, current));
        assertFalse(ReconcileFence.matches(7L, 7L, true, "first", 7, false, current));
        assertFalse(ReconcileFence.matches(7L, 7L, true, "second", 6, false, current));
        assertFalse(ReconcileFence.matches(7L, 7L, true, "second", 7, true, current));
        assertTrue(ReconcileFence.matches(7L, 7L, true, "second", 7, false, current));
    }

    @Test public void nullTokenCannotAuthorizeStopAndDownCanBecomeLive() {
        var down = Map.<String, Object>of("up", false, "restoreActive", false);
        assertFalse(ReconcileFence.matches(null, 4L, false, null, null, false, down));
        assertTrue(ReconcileFence.matches(4L, 4L, false, null, null, false, down));
        assertFalse(ReconcileFence.matches(4L, 4L, false, null, null, false,
                Map.of("up", true, "restoreActive", true)));
    }
}
