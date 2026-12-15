package org.example.vpnpoc;

import android.app.PendingIntent;
import android.content.ComponentName;
import android.content.Intent;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

/** ADR-213. One explicit action. A stale tile never changes the meaning of the tap. */
public final class VpnTileService extends TileService {
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable refresh = this::readState;
    private String displayedAction;

    private ClientApplication app() { return (ClientApplication) getApplication(); }

    @Override public void onStartListening() {
        super.onStartListening();
        app().tileRefresh = refresh;
        refresh.run();
    }

    @Override public void onStopListening() {
        if (app().tileRefresh == refresh) app().tileRefresh = null;
        displayedAction = null;
        super.onStopListening();
    }

    @Override public void onClick() {
        super.onClick();
        var app = app();
        var tap = new QuickLaunch.Tap(displayedAction, app.generation.get(), SystemClock.elapsedRealtime());
        Runnable unlocked = () -> {
            if (tap.action() == null) {
                refresh.run(); // System UI invoked onClick before the first fresh render.
                return;
            }
            QuickActions.submit(app, tap, () -> true, open -> {
                if (open && !isLocked()) openApp();
            });
        };
        if (isLocked()) unlockAndRun(unlocked);
        else unlocked.run();
    }

    private void readState() {
        ClientApplication app = app();
        app.worker.execute(() -> {
            ConnectionState.Kind kind = null;
            try {
                if (app.provider != null && (!app.provider.isUp()
                        || app.deadline > SystemClock.elapsedRealtime()))
                    kind = app.connectionState().kind;
            } catch (RuntimeException | LinkageError unavailable) {
                // Unknown state is never permission to start.
            }
            final ConnectionState.Kind state = kind;
            main.post(() -> {
                if (app.tileRefresh == refresh) render(state);
            });
        });
    }

    private void render(ConnectionState.Kind state) {
        Tile tile = getQsTile();
        if (tile == null) return;
        displayedAction = QuickTileRequest.action(state);
        String status = "Открыть приложение";
        if (state != null) {
            switch (state) {
                case CONNECTED: status = "Подключено"; break;
                case CONNECTING: status = "Подключение"; break;
                case RECOVERING: status = "Восстановление связи"; break;
                case DISCONNECTED: status = "Отключено"; break;
                case FAILED: status = "Ошибка подключения"; break;
            }
        }
        tile.setState(QuickTileRequest.active(state) ? Tile.STATE_ACTIVE : Tile.STATE_INACTIVE);
        if (Build.VERSION.SDK_INT >= 29) tile.setSubtitle(status);
        tile.setContentDescription("DetourVPN. " + status);
        tile.updateTile();
    }

    // The PendingIntent overload is available only on Android 14 and later.
    @android.annotation.SuppressLint("StartActivityAndCollapseDeprecated")
    @SuppressWarnings("deprecation")
    private void openApp() {
        Intent intent = Intent.makeMainActivity(new ComponentName(this, ClientActivity.class))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE));
        } else {
            startActivityAndCollapse(intent);
        }
    }
}
