package org.example.vpnpoc;

/** ADR-213. One short-lived, process-local, explicit action. Never invert a later state. */
final class QuickTileRequest {
    static final long VALID_MS = 15_000;
    private long issued = -1;
    private long generation;
    private String pending;
    private boolean bound;

    static boolean active(ConnectionState.Kind kind) {
        return kind == ConnectionState.Kind.CONNECTED;
    }

    static String action(ConnectionState.Kind kind) {
        if (kind == null) return null;
        switch (kind) {
            case CONNECTED:
            case CONNECTING:
            case RECOVERING: return "disconnect";
            case DISCONNECTED:
            case FAILED: return "connect";
            default: return null;
        }
    }

    boolean offer(String action, long currentGeneration, long now) {
        return offer(action, currentGeneration, now, false);
    }

    boolean offer(String action, long currentGeneration, long now, boolean addressed) {
        if (action == null || (issued >= 0 && now - issued < 600)) return false;
        issued = now;
        pending = action;
        bound = addressed;
        generation = currentGeneration;
        return true;
    }

    void cancel(long at) {
        if (issued == at) pending = null;
    }

    String take(boolean unlocked, long currentGeneration, long now) {
        return take(unlocked, currentGeneration, now, null);
    }

    String take(boolean unlocked, long currentGeneration, long now, Object at) {
        if (bound ? !(at instanceof Number) || ((Number) at).longValue() != issued : at != null)
            return null;
        String result = pending;
        pending = null;
        return unlocked && generation == currentGeneration && now >= issued
                && now - issued < VALID_MS ? result : null;
    }
}
