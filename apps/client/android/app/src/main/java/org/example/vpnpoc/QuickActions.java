package org.example.vpnpoc;

import android.app.KeyguardManager;
import android.content.Context;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.net.VpnService;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.widget.Toast;
import io.flutter.plugin.common.MethodChannel;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;

/** ADR-219. Shared private widget / system tile dispatcher. The worker decides, never the launcher. */
final class QuickActions {
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private QuickActions() { }

    static boolean unlocked(Context context) {
        var guard = context.getSystemService(KeyguardManager.class);
        return guard != null && !guard.isDeviceLocked() && !guard.isKeyguardLocked();
    }

    /** Never request consent or replace an observable running VPN from a shortcut. */
    @SuppressWarnings("deprecation")
    static String consent(ClientApplication app) {
        try {
            var manager = app.getSystemService(ConnectivityManager.class);
            if (manager == null) return "state";
            for (var network : manager.getAllNetworks()) {
                var caps = manager.getNetworkCapabilities(network);
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN))
                    return "another";
            }
            if (VpnService.prepare(app) != null) return "consent";
            return null;
        } catch (RuntimeException unavailable) {
            return "state";
        }
    }

    static void submit(ClientApplication app, QuickLaunch.Tap tap, BooleanSupplier live,
            Consumer<Boolean> complete) {
        app.worker.execute(() -> {
            WidgetState state = DetourWidgets.read(app);
            DetourWidgets.changed(app, state.kind);
            if (!live.getAsBoolean() || !tap.fresh(app.generation.get(), SystemClock.elapsedRealtime(),
                    unlocked(app)) || !state.matches(tap.action())) {
                MAIN.post(() -> complete.accept(false));
                return;
            }
            String needed = "connect".equals(tap.action()) ? consent(app) : null;
            var route = tap.route(state, app.uiAttached, app.quickStarting(), needed != null);
            if (route == QuickLaunch.Route.HEADLESS) {
                String result = app.beginQuickStart(tap);
                MAIN.post(() -> finish(app, tap, result, live, complete));
                return;
            }
            if (route == QuickLaunch.Route.CANCEL || "disconnect".equals(tap.action())
                    && app.restoreEngineAlive()) {
                app.stopQuickOwner();
                MAIN.post(() -> complete.accept(false));
                return;
            }
            MAIN.post(() -> {
                if (!live.getAsBoolean() || !tap.fresh(app.generation.get(),
                        SystemClock.elapsedRealtime(), unlocked(app))) {
                    complete.accept(false);
                    return;
                }
                if (route == QuickLaunch.Route.SETUP) {
                    finish(app, tap, needed, live, complete);
                    return;
                }
                if (route == QuickLaunch.Route.IGNORE || !app.tileRequest.offer(
                        tap.action(), tap.generation(), tap.at(), app.tileChannel != null)) {
                    complete.accept(false);
                    return;
                }
                var channel = app.tileChannel;
                if (channel == null) {
                    // A cold stop with a live lease still needs normal controller settlement.
                    if (route == QuickLaunch.Route.CLOSE) complete.accept(true);
                    else {
                        app.tileRequest.cancel(tap.at());
                        complete.accept(false);
                    }
                    return;
                }
                channel.invokeMethod("dispatch", tap.at(), new MethodChannel.Result() {
                    private void done(String outcome) {
                        app.tileRequest.cancel(tap.at());
                        finish(app, tap, outcome, live, complete);
                    }
                    @Override public void success(Object value) {
                        done(value instanceof String ? (String) value : "busy");
                    }
                    @Override public void error(String code, String message, Object details) { done("busy"); }
                    @Override public void notImplemented() { done("busy"); }
                });
            });
        });
    }

    private static void finish(ClientApplication app, QuickLaunch.Tap tap, String why,
            BooleanSupplier live, Consumer<Boolean> complete) {
        if (why == null || "accepted".equals(why) || "ignore".equals(why) ||
                !live.getAsBoolean() || !tap.fresh(app.generation.get(),
                        SystemClock.elapsedRealtime(), unlocked(app))) {
            complete.accept(false);
            return;
        }
        String text = switch (why) {
            case "another" -> "Уже активно VPN-подключение. Сначала отключите его.";
            case "consent" -> "Подтвердите разрешение VPN в приложении.";
            case "auth" -> "Войдите в DetourVPN для подключения.";
            case "quota" -> "Проверьте баланс трафика в приложении.";
            case "server" -> "Выберите доступный сервер в приложении.";
            case "close_wait" -> "VPN отключён. Повторите подключение через несколько секунд.";
            case "close" -> "Завершите предыдущее подключение в приложении.";
            case "refused" -> "Android не разрешил фоновый запуск. Подключитесь в приложении.";
            case "busy" -> "Подождите, пока DetourVPN завершит запуск.";
            default -> "Не удалось проверить состояние VPN. Откройте DetourVPN.";
        };
        Toast.makeText(app, text, Toast.LENGTH_SHORT).show();
        app.log("quick_action", why);
        complete.accept(!"another".equals(why) && !"busy".equals(why) && !"close_wait".equals(why));
    }
}
