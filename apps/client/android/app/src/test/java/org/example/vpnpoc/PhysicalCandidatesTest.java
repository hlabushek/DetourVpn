package org.example.vpnpoc;

import static org.junit.Assert.*;

import java.util.Set;
import org.junit.Test;

/** Passive adapter with synthetic callback order; no Android device, network or HTTP. */
public class PhysicalCandidatesTest {
    private final PhysicalNetwork physical = new PhysicalNetwork();
    private final NetworkCallbacks callbacks = new NetworkCallbacks(physical);
    private String selected;
    private int changes;
    private long now;
    private final PhysicalCandidates<String> paths =
            new PhysicalCandidates<>(callbacks, (network, out) -> {
                if (out.setDefault) selected = network;
                if (out.clearDefault) selected = null;
                if (out.pathChanged) changes++;
            }, () -> now);

    private void online(String id) {
        paths.available(id);
        paths.capabilities(id, true, true, false, true);
    }

    @Test public void vpnDefaultCannotMaskLossOrReturnOfTheOnlyPhysicalNetwork() {
        online("wifi");
        paths.preferred("wifi");
        paths.preferred("vpn");
        paths.available("vpn");
        paths.capabilities("vpn", false, true, false, true);
        assertEquals("wifi", selected);
        now = 5_000;
        paths.lost("wifi");
        assertNull(selected);
        assertFalse(physical.usable());
        assertTrue(callbacks.lossTimerDue(now + NetworkCallbacks.LOSS_TIMER_MS));
        paths.capabilities("wifi", true, true, false, true);
        paths.addresses("wifi", Set.of("old"));
        assertNull(selected);
        online("mobile");
        assertEquals("mobile", selected);
        assertTrue(physical.usable());
        assertFalse(callbacks.lossTimerArmed());
        assertEquals(1, changes);
    }

    @Test public void previouslySeenBackupTakesOverWithoutAnotherAvailableOrFalseLoss() {
        online("wifi");
        online("mobile");
        paths.preferred("vpn");
        assertEquals("wifi", selected);
        paths.addresses("mobile", Set.of("a"));
        paths.lost("wifi");
        assertEquals("mobile", selected);
        assertFalse(callbacks.lossTimerArmed());
        assertEquals(1, changes);
        paths.addresses("mobile", Set.of("b"));
        assertEquals(2, changes);
        paths.lost("wifi");
        paths.lost("vpn");
        assertEquals("mobile", selected);
    }

    @Test public void physicalDefaultBreaksTiesButPreferenceAloneIsNotEvidence() {
        paths.preferred("mobile");
        paths.available("mobile");
        assertNull(selected);
        online("wifi");
        assertEquals("wifi", selected);
        paths.capabilities("mobile", true, true, false, true);
        assertEquals("mobile", selected);
        paths.preferred("wifi");
        paths.preferenceLost("mobile"); // stale
        assertEquals("wifi", selected);
        paths.preferred("vpn");
        for (int repeat = 0; repeat < 20; repeat++) {
            online("mobile");
            online("wifi");
        }
        assertEquals("wifi", selected);
        assertEquals(2, changes);
    }

    @Test public void aPortalCannotHideAnAvailableAlternativeUnderTheVpn() {
        paths.preferred("vpn");
        paths.available("wifi");
        paths.capabilities("wifi", true, true, true, false);
        assertTrue(physical.captivePortalBlocking());
        paths.available("mobile");
        paths.capabilities("mobile", true, true, false, false);
        assertEquals("mobile", selected);
        assertTrue(physical.usable());
        assertFalse(physical.validated());
        online("wifi");
        assertEquals("wifi", selected);
        assertTrue(physical.validated());
    }

    @Test public void losingPhysicalProofWithoutLostNeverLeavesAVpnSelected() {
        online("wifi");
        paths.preferred("wifi");
        paths.capabilities("wifi", false, true, false, true);
        assertFalse(physical.usable());
        assertNull(selected);
        assertTrue(callbacks.lossTimerArmed());
        paths.available("vpn");
        paths.addresses("vpn", Set.of("ignored"));
        paths.capabilities("vpn", false, true, false, true);
        assertNull(selected);
        assertEquals(0, changes);
    }

    @Test public void mixedCallbackOrdersNeverPromoteAVpnOrRetainALostCandidate() {
        var random = new java.util.Random(226);
        String[] ids = {"wifi", "mobile", "ethernet", "vpn"};
        var available = new java.util.HashSet<String>();
        var physicalIds = new java.util.HashSet<String>();
        for (int step = 0; step < 10_000; step++) {
            now += random.nextInt(100);
            String id = ids[random.nextInt(ids.length)];
            switch (random.nextInt(6)) {
                case 0:
                    available.add(id);
                    paths.available(id);
                    break;
                case 1:
                    if (available.contains(id) && !"vpn".equals(id)) physicalIds.add(id);
                    paths.capabilities(id, !"vpn".equals(id), true, false, true);
                    break;
                case 2:
                    available.remove(id);
                    physicalIds.remove(id);
                    paths.lost(id);
                    break;
                case 3: paths.preferred(id); break;
                case 4: paths.preferenceLost(id); break;
                default: paths.addresses(id, Set.of("a" + step)); break;
            }
            assertEquals(!physicalIds.isEmpty(), physical.usable());
            assertEquals(physical.usable(), selected != null);
            if (selected != null) {
                assertTrue(physicalIds.contains(selected));
                assertFalse(callbacks.lossTimerArmed());
            }
        }
    }
}
