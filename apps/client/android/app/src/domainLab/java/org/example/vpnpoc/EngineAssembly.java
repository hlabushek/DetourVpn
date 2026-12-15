package org.example.vpnpoc;

/** Android debug-only experiment: never substitute GoBackend after a libbox error. */
final class EngineAssembly {
    static final boolean USES_LIBBOX = true;
    static final boolean DOMAIN_RECOVERY = org.example.vpnclient.BuildConfig.DOMAIN_RECOVERY_CANDIDATE;
    static final boolean DOMAIN_LAB = !DOMAIN_RECOVERY;
    static TunnelProviderV1 create(ClientApplication app) {
        if (android.os.Build.VERSION.SDK_INT < 29)
            throw new IllegalStateException("domain_lab_android_10_required");
        // Force JNI loading here instead of advertising a capability without its native binary.
        if (io.nekohasekai.libbox.Libbox.version().isBlank())
            throw new IllegalStateException("domain_lab_engine_unavailable");
        return new LibboxProviderV1(app);
    }
    static android.content.Intent recoveryIntent(android.content.Context app) {
        return DOMAIN_RECOVERY ? new android.content.Intent(app, LibboxVpnService.class)
                .setAction(LibboxVpnService.ACTION_RESTORE) : null;
    }
    static boolean usable(android.net.VpnService service) {
        return service instanceof LibboxVpnService vpn && vpn.usable();
    }
    static boolean revoked(android.net.VpnService service) {
        return service instanceof LibboxVpnService vpn && vpn.wasRevoked();
    }
}
