package org.example.vpnpoc;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertThrows;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.junit.Test;

public final class VpnProfileSettingsTest {
    private static final String OWN = "com.detourvpn.client";
    private static final String TG = "org.telegram.messenger";

    private static Map<String, Object> input(String mode, List<String> apps) {
        var value = new HashMap<String, Object>();
        value.put("node", "11111111-1111-4111-8111-111111111111");
        value.put("dns", "1.1.1.1");
        value.put("mode", mode);
        value.put("packages", apps);
        value.put("domains", List.of());
        return value;
    }

    @Test public void appliedSnapshotPreservesOnlyExplicitIncludedApps() {
        var settings = VpnProfileSettings.validate(input("include", List.of(TG)),
                OWN, false, TG::equals);
        assertEquals("include", settings.mode());
        assertEquals("1.1.1.1", settings.dns());
        assertEquals(List.of(TG), ClientProfile.packagesForMode(
                settings.mode(), settings.packages(), OWN));
    }

    @Test public void lostAppsAndEmptyIncludeFailRatherThanBroadeningRouting() {
        assertThrows(IllegalArgumentException.class, () -> VpnProfileSettings.validate(
                input("include", List.of()), OWN, false, p -> true));
        assertThrows(IllegalArgumentException.class, () -> VpnProfileSettings.validate(
                input("include", List.of(TG)), OWN, false, p -> false));
        assertThrows(IllegalArgumentException.class, () -> VpnProfileSettings.validate(
                input("exclude", List.of(OWN)), OWN, false, p -> true));
        assertEquals("all", VpnProfileSettings.validate(input("all", List.of(TG)),
                OWN, false, p -> false).mode());
    }

    @Test public void invalidServerDnsAndUnsupportedDomainsFailClosed() {
        var node = input("all", List.of());
        node.put("node", "unknown");
        assertThrows(IllegalArgumentException.class, () ->
                VpnProfileSettings.validate(node, OWN, false, p -> true));
        var dns = input("all", List.of());
        dns.put("dns", "127.0.0.1");
        assertThrows(IllegalArgumentException.class, () ->
                VpnProfileSettings.validate(dns, OWN, false, p -> true));
        var rule = input("all", List.of());
        rule.put("domains", List.of("example.invalid"));
        assertThrows(IllegalArgumentException.class, () ->
                VpnProfileSettings.validate(rule, OWN, false, p -> true));
    }
    @Test public void domainOnlyIncludeRequiresCapableEngineAndAtLeastOneValidRule() {
        var rule = input("include", List.of());
        rule.put("domains", List.of("developers.example.test", "*.suffix.example.test"));
        var result = VpnProfileSettings.validate(rule, OWN, true, pkg -> false);
        assertEquals("include", result.mode());
        assertEquals(List.of(), result.packages());
        assertEquals(List.of("*.suffix.example.test", "developers.example.test"), result.domains());
        assertThrows(IllegalArgumentException.class,
                () -> VpnProfileSettings.validate(rule, OWN, false, pkg -> false));
        rule.put("domains", List.of());
        assertThrows(IllegalArgumentException.class,
                () -> VpnProfileSettings.validate(rule, OWN, true, pkg -> false));
        rule.put("domains", List.of("https://developers.example.test"));
        assertThrows(IllegalArgumentException.class,
                () -> VpnProfileSettings.validate(rule, OWN, true, pkg -> false));
    }
}
