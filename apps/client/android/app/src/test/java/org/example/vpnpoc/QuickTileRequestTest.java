package org.example.vpnpoc;

import static org.junit.Assert.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import org.junit.Test;

/** TEST ONLY. Fresh native facts, no VPN/Android service or user data. */
public class QuickTileRequestTest {
    @Test public void activeOnlyOnVerifiedStateAndNeverLatchedOnReopen() {
        var facts = new ConnectionState.Facts();
        facts.desired = facts.tunnelUp = facts.networkUsable = true;
        facts.windowAgeMs = 100;
        assertFalse(QuickTileRequest.active(ConnectionState.of(facts).kind));
        facts.handshakeAgeSeconds = 1;
        assertTrue(QuickTileRequest.active(ConnectionState.of(facts).kind));
        facts.tunnelUp = false;
        assertFalse(QuickTileRequest.active(ConnectionState.of(facts).kind));
        facts.desired = false;
        for (String reason : new String[] {"vpn_revoked", "user_stop"}) {
            facts.lastStop = reason;
            ConnectionState.Kind fresh = ConnectionState.of(facts).kind;
            assertFalse(QuickTileRequest.active(fresh));
            assertEquals("connect", QuickTileRequest.action(fresh));
        }
        assertFalse(QuickTileRequest.active(null));
        assertNull(QuickTileRequest.action(null));
    }

    @Test public void stopDuringHandshakeOrRecoveryNeverStartsAnotherConnection() {
        for (ConnectionState.Kind kind : new ConnectionState.Kind[] {
                ConnectionState.Kind.CONNECTED, ConnectionState.Kind.CONNECTING,
                ConnectionState.Kind.RECOVERING}) {
            assertEquals("disconnect", QuickTileRequest.action(kind));
        }
    }

    @Test public void onceOnlyWithDebounceAndNoStaleActionAcrossLockOrGeneration() {
        var request = new QuickTileRequest();
        assertTrue(request.offer("disconnect", 3, 0));
        assertFalse(request.offer("connect", 3, 200));
        assertEquals("disconnect", request.take(true, 3, 300));
        assertNull(request.take(true, 3, 400));
        assertTrue(request.offer("connect", 3, 600));
        assertNull(request.take(false, 3, 601));
        assertNull(request.take(true, 3, 602));
        assertTrue(request.offer("connect", 3, 1200));
        assertNull(request.take(true, 4, 1201));
        assertTrue(request.offer("connect", 4, 1800));
        assertNull(request.take(true, 4, 1800 + QuickTileRequest.VALID_MS));
    }

    @Test public void systemBindingOnlyAndListeningReadsNativeState() throws Exception {
        String manifest = new String(Files.readAllBytes(Paths.get("src/main/AndroidManifest.xml")),
                StandardCharsets.UTF_8);
        int service = manifest.indexOf("org.example.vpnpoc.VpnTileService");
        assertTrue(service > 0);
        String tile = manifest.substring(service, manifest.indexOf("</service>", service));
        assertTrue(tile.contains("android.permission.BIND_QUICK_SETTINGS_TILE"));
        assertTrue(tile.contains("android.service.quicksettings.action.QS_TILE"));
        String source = new String(Files.readAllBytes(
                Paths.get("src/main/java/org/example/vpnpoc/VpnTileService.java")), StandardCharsets.UTF_8);
        assertTrue(source.substring(source.indexOf("void onStartListening()"),
                source.indexOf("void onStopListening()")).contains("refresh.run();"));
        assertTrue(source.contains("app.connectionState().kind"));
        assertTrue(source.contains("unlockAndRun("));
        assertTrue(source.contains("PendingIntent.FLAG_IMMUTABLE"));
        assertFalse(source.contains("putExtra("));
    }
}
