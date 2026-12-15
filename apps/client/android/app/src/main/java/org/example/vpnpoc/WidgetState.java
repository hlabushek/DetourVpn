package org.example.vpnpoc;

/** ADR-215. Only these presentation fields may be sent to a home screen host. */
final class WidgetState {
    final ConnectionState.Kind kind;
    final String location;

    WidgetState(ConnectionState.Kind kind, String current, String reported, String label) {
        this.kind = kind;
        location = kind == ConnectionState.Kind.CONNECTED && current != null
                && current.equals(reported) && label != null && label.length() <= 48
                && label.matches("[A-Za-zА-Яа-яЁё -]+( · [A-Za-zА-Яа-яЁё -]+)?") ? label : null;
    }

    String status() {
        if (kind == null) return "Открыть VPN";
        switch (kind) {
            case CONNECTED: return "Подключено";
            case CONNECTING: return "Подключение";
            case RECOVERING: return "Восстановление";
            case DISCONNECTED: return "Отключено";
            default: return "Ошибка";
        }
    }

    String action() { return QuickTileRequest.action(kind); }

    String hint() {
        if (kind == null) return "Открыть DetourVPN";
        return "connect".equals(action()) ? "Включить VPN" : "Отключить VPN";
    }

    boolean matches(String requested) {
        return requested != null && requested.equals(action());
    }
}
