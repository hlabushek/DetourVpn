package org.example.vpnpoc;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.os.Build;
import android.os.IBinder;
import org.amnezia.awg.config.Config;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** libbox-backed AWG provider. Calls are serialized by ClientApplication.worker. */
final class LibboxProviderV1 implements TunnelProviderV1 {
    private final Context context;
    private volatile LibboxVpnService.LocalBinder binder;
    private ServiceConnection connection;
    private boolean bound;
    private boolean activePolicyAllowsDirect;
    private String activeConfiguration; // worker only; immutable for the running lease

    LibboxProviderV1(Context context) { this.context = context.getApplicationContext(); }

    @Override public Set<String> capabilities() {
        return Set.of("awg3", "userspace", "ipv4-full-route", "ephemeral-device-key",
                "traffic-stats-advisory.v1", "domain-routing.v1", "package-routing.v1", "domain-lab.v1");
    }

    @Override public void connect(Config config) throws Exception {
        var stored = VpnProfileSettings.read(context);
        var settings = VpnProfileSettings.validate(stored.wire(), context.getPackageName(),
                true, name -> {
                    try {
                        context.getPackageManager().getApplicationInfo(name, 0);
                        return true;
                    } catch (android.content.pm.PackageManager.NameNotFoundException missing) {
                        return false;
                    }
                });
        String engineConfig = LibboxConfigFactory.create(config, settings.mode(), settings.packages(),
                settings.domains(), context.getPackageName());
        Intent intent = new Intent(context, LibboxVpnService.class).setAction(LibboxVpnService.ACTION_START);
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent);
            else context.startService(intent);
            bind(intent);
            boolean allowsDirect = !settings.mode().equals("all") &&
                    (settings.mode().equals("include") || !settings.packages().isEmpty() || !settings.domains().isEmpty());
            binder.connect(engineConfig, allowsDirect);
            activePolicyAllowsDirect = allowsDirect;
            activeConfiguration = engineConfig;
        } catch (Exception | LinkageError failure) {
            try { disconnect(); }
            catch (Exception | LinkageError cleanup) { failure.addSuppressed(cleanup); }
            throw failure;
        }
    }

    private void bind(Intent intent) throws Exception {
        if (binder != null && bound) return;
        CountDownLatch connected = new CountDownLatch(1);
        ServiceConnection attempt = new ServiceConnection() {
            @Override public void onServiceConnected(ComponentName name, IBinder service) {
                synchronized (LibboxProviderV1.this) {
                    if (connection == this && service instanceof LibboxVpnService.LocalBinder local)
                        binder = local;
                    connected.countDown();
                }
            }
            @Override public void onNullBinding(ComponentName name) {
                connected.countDown();
            }
            @Override public void onServiceDisconnected(ComponentName name) {
                synchronized (LibboxProviderV1.this) {
                    if (connection == this) binder = null;
                }
            }
        };
        synchronized (this) { connection = attempt; }
        bound = context.bindService(intent, attempt, Context.BIND_AUTO_CREATE);
        if (!bound || !connected.await(15, TimeUnit.SECONDS) || binder == null)
            throw new IllegalStateException("vpn_service_unavailable");
    }

    @Override public void disconnect() throws Exception {
        final LibboxVpnService.LocalBinder active = binder;
        final ServiceConnection previous = connection;
        if (active != null) active.disconnect(); // keep binding/owner on an uncertain teardown
        synchronized (this) {
            binder = null;
            connection = null;
            activeConfiguration = null;
            activePolicyAllowsDirect = false;
        }
        if (bound && previous != null)
            try { context.unbindService(previous); } catch (IllegalArgumentException ignored) { }
        bound = false;
        context.stopService(new Intent(context, LibboxVpnService.class));
    }

    @Override public void restartInPlace() throws Exception {
        var active = binder;
        var configuration = activeConfiguration;
        if (active == null || configuration == null || !active.isUp())
            throw new IllegalStateException("domain_restart_without_live_owner");
        try {
            active.connect(configuration, activePolicyAllowsDirect);
            if (binder != active || !active.isUp())
                throw new IllegalStateException("domain_restart_owner_changed");
        } catch (Exception | LinkageError failed) {
            try { disconnect(); }
            catch (Exception | LinkageError cleanup) { failed.addSuppressed(cleanup); }
            throw failed;
        }
    }

    @Override public boolean isUp() {
        LibboxVpnService.LocalBinder active = binder;
        return active != null && active.isUp();
    }

    @Override public long lastHandshakeSeconds() {
        try {
            org.json.JSONObject stats = stats();
            return stats.getLong("last_handshake_time_sec");
        } catch (Exception unavailable) { return 0; }
    }

    @Override public long lastHandshakeEpochMillis() {
        try {
            var reading = stats();
            long seconds = reading.getLong("last_handshake_time_sec");
            long nanos = reading.optLong("last_handshake_time_nsec", -1);
            // Old binding / missing fractional data is not fresh-path proof.
            if (reading.getInt("peer_count") != 1 || seconds <= 0 || nanos < 0 || nanos >= 1_000_000_000)
                return -1;
            return Math.addExact(Math.multiplyExact(seconds, 1000), nanos / 1_000_000);
        } catch (Exception | LinkageError unavailable) { return -1; }
    }

    @Override public DirectionalBytes directionalBytes() {
        try {
            var reading = stats();
            long rx = reading.getLong("rx_bytes"), tx = reading.getLong("tx_bytes");
            return reading.getInt("peer_count") == 1 && rx >= 0 && tx >= 0
                    ? new DirectionalBytes(rx, tx) : null;
        } catch (Exception | LinkageError unavailable) { return null; }
    }

    @Override public long transferBytes() {
        try {
            org.json.JSONObject stats = stats();
            if (stats.getInt("peer_count") != 1) return -1;
            return Math.addExact(stats.getLong("rx_bytes"), stats.getLong("tx_bytes"));
        } catch (Exception unavailable) { return -1; }
    }

    @Override public long receivedBytes() {
        try {
            org.json.JSONObject stats = stats();
            return stats.getInt("peer_count") == 1 ? stats.getLong("rx_bytes") : -1;
        } catch (Exception unavailable) { return -1; }
    }

    private org.json.JSONObject stats() throws Exception {
        LibboxVpnService.LocalBinder active = binder;
        if (active == null || !active.isUp()) throw new IllegalStateException("vpn_not_active");
        return new org.json.JSONObject(active.peerStats());
    }
}
