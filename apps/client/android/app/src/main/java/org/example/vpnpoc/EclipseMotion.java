package org.example.vpnpoc;

import org.example.vpnclient.R;

/** ADR-216. Presentation only: an amber wait is not a verified connection. */
enum EclipseMotion {
    OFF(R.drawable.widget_eclipse_off, 0xFFFF8FA6),
    WAITING(R.drawable.widget_eclipse_waiting, 0xFFFFC17D),
    ON(R.drawable.widget_eclipse_on, 0xFF75E2EC);

    final int still;
    final int accent;

    EclipseMotion(int still, int accent) {
        this.still = still;
        this.accent = accent;
    }

    static EclipseMotion pose(ConnectionState.Kind kind) {
        if (kind == ConnectionState.Kind.CONNECTED) return ON;
        if (kind == ConnectionState.Kind.CONNECTING || kind == ConnectionState.Kind.RECOVERING)
            return WAITING;
        return OFF;
    }

    int resource(ConnectionState.Kind previous, boolean motion) {
        if (!motion || previous == null || pose(previous) == this) return still;
        switch (pose(previous)) {
            case OFF: return this == WAITING
                    ? R.drawable.widget_eclipse_off_to_waiting : R.drawable.widget_eclipse_off_to_on;
            case WAITING: return this == ON
                    ? R.drawable.widget_eclipse_waiting_to_on : R.drawable.widget_eclipse_waiting_to_off;
            case ON: return this == WAITING
                    ? R.drawable.widget_eclipse_on_to_waiting : R.drawable.widget_eclipse_on_to_off;
            default: return still;
        }
    }
}
