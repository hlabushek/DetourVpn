package org.example.vpnpoc;

import static org.junit.Assert.*;
import java.nio.file.Files;
import java.nio.file.Path;
import org.junit.Test;

/** TEST ONLY. Explicit tap policy and wiring; no device, session or OS service. */
public class QuickLaunchTest {
    private static final QuickLaunch.Tap ON = new QuickLaunch.Tap("connect", 2, 100);
    private static final QuickLaunch.Tap OFF = new QuickLaunch.Tap("disconnect", 2, 100);

    private static WidgetState state(ConnectionState.Kind kind) {
        return new WidgetState(kind, null, null, null);
    }

    @Test public void coldStartsOnlyWithSetupAndWithoutAnotherOwner() {
        var off = state(ConnectionState.Kind.DISCONNECTED);
        assertEquals(QuickLaunch.Route.HEADLESS, ON.route(off, false, false, false));
        assertEquals(QuickLaunch.Route.CONTROLLER, ON.route(off, true, false, false));
        assertEquals(QuickLaunch.Route.SETUP, ON.route(off, false, false, true));
        assertEquals(QuickLaunch.Route.SETUP, ON.route(off, true, false, true));
        assertEquals(QuickLaunch.Route.IGNORE, ON.route(off, false, true, false));
        assertEquals(QuickLaunch.Route.IGNORE, OFF.route(off, false, false, false));
        assertEquals(QuickLaunch.Route.IGNORE, ON.route(state(null), false, false, false));
    }

    @Test public void delayedServiceAndUnlockDoNotResurrectAnOldStart() {
        assertTrue(ON.admit(2, 120, true, false));
        assertFalse(ON.admit(3, 120, true, false)); // explicit stop
        assertFalse(ON.admit(2, 120, false, false)); // relock
        assertFalse(ON.admit(2, 120, true, true)); // UI or another engine
        assertFalse(ON.admit(2, 99, true, false));
        assertFalse(ON.admit(2, 100 + QuickTileRequest.VALID_MS, true, false));
        assertFalse(OFF.admit(2, 120, true, false));
    }

    @Test public void simultaneousWidgetAndTileTapsCannotInvertOrDuplicate() {
        var starting = state(ConnectionState.Kind.RECOVERING);
        assertEquals(QuickLaunch.Route.IGNORE, ON.route(starting, false, true, false));
        assertEquals(QuickLaunch.Route.CANCEL, OFF.route(starting, false, true, false));
        var requests = new QuickTileRequest();
        assertTrue(requests.offer("connect", 2, 100, true));
        assertFalse(requests.offer("connect", 2, 101, true));
        assertNull(requests.take(true, 2, 105)); // unrelated cold UI session
        assertTrue(requests.offer("disconnect", 2, 900, true));
        assertNull(requests.take(true, 2, 910, 100)); // late reply from first command
        requests.cancel(100);
        assertEquals("disconnect", requests.take(true, 2, 920, 900));
        assertNull(requests.take(true, 2, 930, 900));
    }

    @Test public void launcherAndTileShareTheSameFencedOwner() throws Exception {
        Path root = java.nio.file.Paths.get("src/main/java/org/example/vpnpoc");
        for (String file : new String[] {"WidgetActionActivity.java", "VpnTileService.java"}) {
            String code = new String(Files.readAllBytes(root.resolve(file)), java.nio.charset.StandardCharsets.UTF_8);
            assertTrue(code.contains("QuickActions.submit("));
            assertFalse(code.contains("provider.connect("));
            assertFalse(code.contains("tileChannel == null"));
        }
        String app = new String(Files.readAllBytes(root.resolve("ClientApplication.java")), java.nio.charset.StandardCharsets.UTF_8);
        assertTrue(app.contains("mainThread.post(() -> launchRestoreEngine(owner))"));
        assertTrue(app.contains("if (bootstrapOwner != owner || recoveryEngine != engine) return"));
        assertTrue(app.contains("if (sender != recoveryEngine)"));
        assertTrue(app.contains("own.put(\"restoreActive\", false)"));
        assertTrue(app.contains("value.put(\"restoreActive\", restoreEngineAlive())"));
    }
}
