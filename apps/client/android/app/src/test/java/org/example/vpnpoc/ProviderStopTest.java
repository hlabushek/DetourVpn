package org.example.vpnpoc;

import static org.junit.Assert.*;

import java.util.concurrent.atomic.AtomicBoolean;
import org.junit.Test;

/** Fake local provider callbacks. No tunnel is established. */
public class ProviderStopTest {
    @Test public void neitherASuccessReturnNorAnExceptionProvesTheHandleStopped() {
        assertFalse(ProviderStop.confirmed(() -> {}, () -> true));
        assertFalse(ProviderStop.confirmed(() -> { throw new Exception(); }, () -> true));
        assertFalse(ProviderStop.confirmed(() -> { throw new LinkageError(); }, () -> true));
        assertFalse(ProviderStop.confirmed(() -> {}, () -> { throw new IllegalStateException(); }));
    }

    @Test public void failureAfterActualShutdownDoesNotStrandAClosedWindow() {
        var up = new AtomicBoolean(true);
        assertTrue(ProviderStop.confirmed(() -> {
            up.set(false);
            throw new Exception();
        }, up::get));
        assertTrue(ProviderStop.confirmed(() -> {}, up::get));
    }
}
