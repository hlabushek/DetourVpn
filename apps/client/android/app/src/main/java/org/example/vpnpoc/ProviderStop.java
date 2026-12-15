package org.example.vpnpoc;

import java.util.function.BooleanSupplier;

/** Local shutdown is complete only when the serialized provider actually reports DOWN. */
final class ProviderStop {
    private ProviderStop() {}

    interface Disconnect { void run() throws Exception; }

    static boolean confirmed(Disconnect disconnect, BooleanSupplier isUp) {
        try {
            disconnect.run();
        } catch (Exception | LinkageError failed) {
            // The SDK can fail before or after taking the handle down. Consult the handle.
        }
        try {
            return !isUp.getAsBoolean();
        } catch (RuntimeException | LinkageError unknown) {
            return false;
        }
    }
}
