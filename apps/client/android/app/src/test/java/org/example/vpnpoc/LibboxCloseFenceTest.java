package org.example.vpnpoc;

import static org.junit.Assert.*;
import org.junit.Test;

public final class LibboxCloseFenceTest {
    @Test public void failedCloseRetainsTheOriginalAndPreventsReplacement() throws Exception {
        var gate = new LibboxCloseFence<Object>();
        var original = new Object();
        gate.adopt(original);
        assertThrows(IllegalStateException.class, () -> gate.close(value -> {
            assertSame(original, value);
            throw new IllegalStateException("synthetic close failure");
        }));
        assertSame(original, gate.current());
        assertThrows(IllegalStateException.class, () -> gate.adopt(new Object()));
        gate.close(value -> assertSame(original, value));
        assertNull(gate.current());
    }

    @Test public void successfulCloseHasOneOwnerAndCanBeRepeated() throws Exception {
        var gate = new LibboxCloseFence<Object>();
        gate.adopt(new Object());
        var calls = new int[] {0};
        gate.close(value -> calls[0]++);
        gate.close(value -> calls[0]++);
        assertEquals(1, calls[0]);
        var next = new Object();
        gate.adopt(next);
        assertSame(next, gate.current());
    }
}
