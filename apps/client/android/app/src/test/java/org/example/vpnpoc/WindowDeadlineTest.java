package org.example.vpnpoc;
import org.junit.Test;
import static org.junit.Assert.*;

public class WindowDeadlineTest {
    @Test public void renewalKeepsBindingAndReplayDoesNotExtend() {
        var lease = new WindowDeadline();
        lease.start("connection", "runtime", 1, 80000, 0);
        lease.advance("connection", "runtime", 2, 110000, 30000);
        lease.advance("connection", "runtime", 2, 120000, 40000);
        assertEquals(110000, lease.deadline);
    }
    @Test public void wrongConnectionRuntimeAndGenerationFail() {
        var lease = new WindowDeadline(); lease.start("a", "r", 1, 80000, 0);
        assertThrows(IllegalStateException.class, () -> lease.advance("b", "r", 2, 100000, 30000));
        assertThrows(IllegalStateException.class, () -> lease.advance("a", "s", 2, 100000, 30000));
        assertThrows(IllegalStateException.class, () -> lease.advance("a", "r", 3, 100000, 30000));
    }
    @Test public void expiredOrStoppedCannotBeRevived() {
        var lease = new WindowDeadline(); lease.start("a", "r", 1, 80000, 0);
        assertThrows(IllegalStateException.class, () -> lease.advance("a", "r", 2, 160000, 80000));
        lease.clear();
        assertThrows(IllegalStateException.class, () -> lease.advance("a", "r", 2, 100000, 30000));
    }
    @Test public void boundsAndNonIncreasingDeadlineFail() {
        var lease = new WindowDeadline();
        assertThrows(IllegalStateException.class, () -> lease.start("a", "r", 1, 3600001, 0));
        new WindowDeadline().start("a", "r", 1, 3600000, 0);
        lease.start("a", "r", 1, 80000, 0);
        assertThrows(IllegalStateException.class, () -> lease.advance("a", "r", 2, 80000, 30000));
    }

    @Test public void aClosingWindowCannotBeAdvancedOrReplacedBeforeCleanup() {
        var lease = new WindowDeadline();
        lease.start("a", "r", 1, 80_000, 0);
        lease.closing = true;
        assertThrows(IllegalStateException.class, () -> lease.advance("a", "r", 2, 100_000, 30_000));
        assertThrows(IllegalStateException.class, () -> lease.start("b", "s", 1, 100_000, 30_000));
        assertEquals(80_000, lease.deadline);
        assertEquals(1, lease.generation);
        assertEquals("a", lease.connection);
        lease.clear();
        assertFalse(lease.closing);
        lease.start("b", "s", 1, 100_000, 30_000);
    }
}
