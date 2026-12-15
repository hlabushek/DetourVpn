package org.example.vpnpoc;

/** Pure monotonic v3 fencing. Replays cannot reset a deadline or revive a stopped VPN. */
final class WindowDeadline {
    /** Mirrors the server's 3600s v3 window bound (ADR-150). */
    static final long MAX_MS = 3600000;
    String connection;
    String runtime;
    long generation;
    long deadline;
    /** A local teardown is unresolved. Retain the fence but never extend or reuse it. */
    boolean closing;
    void start(String id, String epoch, long version, long end, long now) {
        if (closing || connection != null || version != 1 || end <= now || end - now > MAX_MS)
            throw new IllegalStateException();
        connection = id; runtime = epoch; generation = version; deadline = end;
    }
    void advance(String id, String epoch, long version, long end, long now) {
        if (closing || connection == null || !connection.equals(id) || !runtime.equals(epoch)
                || now >= deadline || end <= now || end - now > MAX_MS)
            throw new IllegalStateException();
        if (version == generation) return;
        if (version != generation + 1 || end <= deadline) throw new IllegalStateException();
        generation = version; deadline = end;
    }
    void clear() {
        closing = false;
        connection = null;
        runtime = null;
        generation = 0;
        deadline = 0;
    }
}
