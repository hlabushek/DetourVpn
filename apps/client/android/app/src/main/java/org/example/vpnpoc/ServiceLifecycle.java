package org.example.vpnpoc;

/** ADR-227. Pure gates. No system callback, alarm or old tap is a fresh connect request. */
final class ServiceLifecycle {
    private ServiceLifecycle() {}

    static boolean restoreAllowed(boolean desired, boolean saved, String stop) {
        return desired && saved && !ConnectionSupervisor.terminal(stop);
    }

    static boolean orphaned(boolean tunnel, long deadline, boolean serviceOwned,
            boolean restoring, boolean closing) {
        return !tunnel && deadline <= 0 && !serviceOwned && !restoring && !closing;
    }

    /** Before API 34 an upgrade may itself have been recorded as USER_REQUESTED. */
    static boolean stoppedByUser(boolean requested, boolean ownProcess,
            long exitMs, long connectedMs, long updateMs, long nowMs) {
        return requested && ownProcess && connectedMs > 0 && exitMs >= connectedMs
                && exitMs > updateMs && exitMs <= nowMs;
    }
}
