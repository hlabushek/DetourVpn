package org.example.vpnpoc;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.function.BiConsumer;
import java.util.function.LongSupplier;

/**
 * ADR-226. Worker-only adapter for Android's passive all-networks listener (API 24–30,
 * or best-match registration refused). A per-UID default is only a preference, never
 * proof: it can be the VPN itself. This is a recovery signal, not a binding decision.
 */
final class PhysicalCandidates<T> {
    private static final class Path {
        boolean physical, internet, captive, validated;
        Set<String> addresses;

        int rank() {
            if (!physical) return 0;
            if (!internet || (captive && !validated)) return 1;
            return validated ? 3 : 2;
        }
    }

    private final Map<T, Path> paths = new LinkedHashMap<>();
    private final NetworkCallbacks callbacks;
    private final BiConsumer<T, NetworkCallbacks.Outcome> dispatch;
    private final LongSupplier elapsed;
    private T preferred, selected;

    PhysicalCandidates(NetworkCallbacks callbacks, BiConsumer<T, NetworkCallbacks.Outcome> dispatch,
            LongSupplier elapsed) {
        this.callbacks = callbacks;
        this.dispatch = dispatch;
        this.elapsed = elapsed;
    }

    void preferred(T network) {
        preferred = network;
        select(null);
    }

    void preferenceLost(T network) {
        if (network.equals(preferred)) preferred(null);
    }

    void available(T network) { paths.putIfAbsent(network, new Path()); }

    void capabilities(T network, boolean physical, boolean internet, boolean captive,
            boolean validated) {
        Path path = paths.get(network);
        if (path == null) return; // lost before this update
        path.physical = physical;
        path.internet = internet;
        path.captive = captive;
        path.validated = validated;
        select(network);
    }

    void addresses(T network, Set<String> addresses) {
        Path path = paths.get(network);
        if (path == null) return;
        path.addresses = addresses;
        if (network.equals(selected))
            dispatch.accept(network, callbacks.reportedLinkAddresses(network.toString(), addresses));
    }

    void lost(T network) {
        if (paths.remove(network) == null) return;
        if (network.equals(preferred)) preferred = null;
        select(null);
    }

    private int rank(T network) {
        Path path = paths.get(network);
        return path == null ? 0 : path.rank();
    }

    private void select(T updated) {
        // Keep equal candidates sticky. The real physical default, if known, outranks guesses.
        T best = rank(selected) > 0 ? selected : null;
        if (rank(preferred) > 0) {
            best = preferred;
        } else {
            for (T network : paths.keySet())
                if (rank(network) > rank(best)) best = network;
        }
        T previous = selected;
        selected = best;
        if (best == null) {
            if (previous != null)
                dispatch.accept(previous, callbacks.reportedLost(previous.toString(), elapsed.getAsLong()));
            return;
        }
        boolean changed = !best.equals(previous);
        if (!changed && !best.equals(updated)) return;
        Path path = paths.get(best);
        if (changed) callbacks.reportedAvailable(best.toString());
        dispatch.accept(best, callbacks.reportedCapabilities(best.toString(),
                path.physical, path.internet, path.captive, path.validated));
        if (changed && path.addresses != null)
            dispatch.accept(best, callbacks.reportedLinkAddresses(best.toString(), path.addresses));
    }
}
