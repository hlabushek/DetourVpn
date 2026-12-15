package org.example.vpnpoc;

import org.junit.Test;
import static org.junit.Assert.*;

public class LibboxCrashDigestTest {
    @Test public void extractsKnownFramesButNeverEmitsPanicPayloadOrArguments() {
        var result = LibboxCrashDigest.summarize("panic: account_secret 198.51.100.1\n"
                + "runtime.gopanic(secret_arguments)\n"
                + "github.com/sagernet/sing-tun.(*task).run(secret_arguments)\n"
                + "\t/private/storage/secret_file.go:19\n"
                + "attacker.example(AccountToken)\n");
        assertEquals(java.util.Set.of("panic", "runtime.gopanic",
                "github.com/sagernet/sing-tun.(*task).run"), result);
    }
}
