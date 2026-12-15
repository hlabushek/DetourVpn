package org.example.vpnpoc;

import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.UnknownHostException;

/** Converts Android scoped interface addresses to the unscoped CIDRs expected by netip.ParsePrefix. */
final class AndroidInterfaceCidr {
    private AndroidInterfaceCidr() { }

    static String format(InetAddress address, int bits) throws UnknownHostException {
        byte[] raw = address.getAddress();
        if (bits < 0 || bits > raw.length * Byte.SIZE) throw new IllegalArgumentException("prefix_length");
        // A zone belongs to an IPv6 socket address, not a CIDR prefix. The other
        // PlatformInterface fields already identify the interface by name and index.
        InetAddress unscoped = raw.length == 16
                ? Inet6Address.getByAddress(null, raw, -1) : InetAddress.getByAddress(raw);
        return unscoped.getHostAddress() + "/" + bits;
    }
}
