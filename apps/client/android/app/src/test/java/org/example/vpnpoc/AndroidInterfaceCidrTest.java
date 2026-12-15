package org.example.vpnpoc;

import java.net.Inet6Address;
import java.net.InetAddress;
import org.junit.Test;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertThrows;
import static org.junit.Assert.assertTrue;

public final class AndroidInterfaceCidrTest {
    @Test public void ipv6ScopeIsNotSerializedInPrefix() throws Exception {
        byte[] raw = new byte[16];
        raw[0] = (byte) 0xfe;
        raw[1] = (byte) 0x80;
        raw[15] = 1;
        var link = Inet6Address.getByAddress(null, raw, 3);
        assertTrue(link.getHostAddress().contains("%"));
        String cidr = AndroidInterfaceCidr.format(link, 64);
        assertFalse(cidr.contains("%"));
        assertEquals(InetAddress.getByAddress(raw).getHostAddress() + "/64", cidr);
    }

    @Test public void retainsV4AndRejectsOutOfRangePrefix() throws Exception {
        var address = InetAddress.getByAddress(new byte[] {10, 4, 8, 2});
        assertEquals("10.4.8.2/24", AndroidInterfaceCidr.format(address, 24));
        assertThrows(IllegalArgumentException.class, () -> AndroidInterfaceCidr.format(address, -1));
        assertThrows(IllegalArgumentException.class, () -> AndroidInterfaceCidr.format(address, 33));
    }

    @Test public void retainsIpv6FamilyForV4MappedAddress() throws Exception {
        byte[] raw = new byte[16];
        raw[10] = raw[11] = (byte) 0xff;
        raw[12] = 10;
        raw[15] = 1;
        String text = AndroidInterfaceCidr.format(Inet6Address.getByAddress(null, raw, 3), 128);
        assertTrue(text.contains(":"));
        assertTrue(text.endsWith("/128"));
        assertFalse(text.contains("%"));
    }
}
