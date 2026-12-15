package org.example.vpnpoc;

/** Retains ownership across a failed native close. Never replaces an unclosed instance. */
final class LibboxCloseFence<T> {
    interface Closer<T> { void close(T value) throws Exception; }
    private volatile T value;
    T current() { return value; }

    synchronized void adopt(T next) {
        if (value != null || next == null) throw new IllegalStateException("libbox_owner_exists");
        value = next;
    }

    synchronized void close(Closer<T> closer) throws Exception {
        T current = value;
        if (current == null) return;
        closer.close(current);
        value = null;
    }
}
