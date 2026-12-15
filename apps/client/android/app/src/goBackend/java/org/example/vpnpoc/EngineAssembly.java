package org.example.vpnpoc;

/** Shipping configuration: no dependency on libbox. */
final class EngineAssembly {
    static final boolean DOMAIN_LAB = false;
    static final boolean USES_LIBBOX = false;
    static final boolean DOMAIN_RECOVERY = false;
    static TunnelProviderV1 create(ClientApplication app) {
        return new AwgProviderV1(app, app);
    }
    static android.content.Intent recoveryIntent(android.content.Context app) {
        return new android.content.Intent(app, org.amnezia.awg.backend.GoBackend.VpnService.class)
                .setAction(org.amnezia.awg.backend.GoBackend.VpnService.RESTORE_ACTION);
    }
    static boolean usable(android.net.VpnService service) {
        return !(service instanceof org.amnezia.awg.backend.GoBackend.VpnService vpn) || vpn.usable();
    }
    static boolean revoked(android.net.VpnService service) {
        return service instanceof org.amnezia.awg.backend.GoBackend.VpnService vpn && vpn.wasRevoked();
    }
}
