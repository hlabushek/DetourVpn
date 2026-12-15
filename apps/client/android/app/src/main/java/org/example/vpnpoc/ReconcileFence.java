package org.example.vpnpoc;

import java.util.Map;
import java.util.Objects;

/** Automatic UI reconciliation cannot stop a tunnel owned by a newer worker state. */
final class ReconcileFence {
    private ReconcileFence() {}

    static boolean matches(Object expectedProcess, long actualProcess, Object up,
            Object connection, Object windowGeneration, Object restoring, Map<String, Object> live) {
        return expectedProcess instanceof Number expected && expected.longValue() == actualProcess
                && up instanceof Boolean && restoring instanceof Boolean
                && Objects.equals(up, live.get("up"))
                && Objects.equals(connection, live.get("connection"))
                && sameGeneration(windowGeneration, live.get("windowGeneration"))
                && Objects.equals(restoring, Boolean.TRUE.equals(live.get("restoreActive")));
    }

    private static boolean sameGeneration(Object expected, Object actual) {
        if (expected == null || actual == null) return expected == actual;
        return expected instanceof Number e && actual instanceof Number a
                && e.longValue() == a.longValue();
    }
}
