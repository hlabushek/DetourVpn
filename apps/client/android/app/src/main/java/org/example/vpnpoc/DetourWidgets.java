package org.example.vpnpoc;

import android.app.PendingIntent;
import android.animation.ValueAnimator;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.Build;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.text.SpannableString;
import android.text.Spanned;
import android.text.style.ForegroundColorSpan;
import android.widget.RemoteViews;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.example.vpnclient.R;

/** ADR-215. No timers, account reads or networking. Native owns every displayed state. */
public abstract class DetourWidgets extends AppWidgetProvider {
    public static final class Orbit extends DetourWidgets { }
    public static final class Route extends DetourWidgets { }
    private static final ExecutorService HOST = Executors.newSingleThreadExecutor();
    // HOST only. Remember a successful render, never a requested connection or a tap.
    private static ConnectionState.Kind compactKind;
    private static boolean compactBound;

    @Override public void onUpdate(Context context, AppWidgetManager manager, int[] ids) {
        ClientApplication app = (ClientApplication) context.getApplicationContext();
        PendingResult result = goAsync();
        // A tunnel start may occupy the worker longer than a broadcast is allowed to live.
        // Bound the receiver lifetime only; never poll or interrupt the native owner.
        Handler main = new Handler(Looper.getMainLooper());
        var finished = new java.util.concurrent.atomic.AtomicBoolean();
        Runnable done = () -> {
            if (finished.compareAndSet(false, true)) result.finish();
        };
        main.postDelayed(done, 4_000);
        app.worker.execute(() -> render(app, read(app), () -> {
            main.removeCallbacks(done);
            done.run();
        }));
    }

    /** Worker only, including after process restart or a stale tap. Never publish from a tap. */
    static WidgetState read(ClientApplication app) {
        try {
            if (app.provider != null) return snapshot(app, app.connectionState().kind);
        } catch (RuntimeException | LinkageError unavailable) { /* Unknown. */ }
        return snapshot(app, null);
    }

    private static WidgetState snapshot(ClientApplication app, ConnectionState.Kind kind) {
        if (kind == ConnectionState.Kind.CONNECTED && app.deadline <= SystemClock.elapsedRealtime())
            kind = null;
        return new WidgetState(kind, app.window.connection, app.widgetConnection, app.widgetLocation);
    }

    /** Worker only. Launcher IPC must never block the tunnel worker or propagate launcher errors. */
    static void changed(ClientApplication app, ConnectionState.Kind kind) {
        render(app, snapshot(app, kind), null);
    }

    private static void render(ClientApplication app, WidgetState state, Runnable done) {
        HOST.execute(() -> {
            try {
                var manager = AppWidgetManager.getInstance(app);
                for (Class<?> provider : new Class<?>[] {Orbit.class, Route.class}) {
                    int[] ids = manager.getAppWidgetIds(new ComponentName(app, provider));
                    boolean wide = provider == Route.class;
                    if (ids.length == 0) {
                        if (!wide) compactBound = false;
                        continue;
                    }
                    // A location hint or lease renewal can follow CONNECTED almost immediately.
                    // Neither should restart (or cut short) the compact animation.
                    boolean hostUpdate = done != null;
                    if (!wide && compactBound && !hostUpdate && compactKind == state.kind) continue;
                    ConnectionState.Kind previous = !wide && compactBound && !hostUpdate ? compactKind : null;
                    manager.updateAppWidget(ids, views(app, wide, state, previous));
                    if (!wide) {
                        compactBound = true;
                        compactKind = state.kind;
                    }
                }
            } catch (RuntimeException unavailable) {
                // A removed widget or unavailable launcher cannot affect the VPN.
            } finally {
                if (done != null) done.run();
            }
        });
    }

    static Intent launcher(Context context) {
        return Intent.makeMainActivity(new ComponentName(context, ClientActivity.class))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
    }

    private static RemoteViews views(Context context, boolean wide, WidgetState state,
            ConnectionState.Kind previous) {
        var view = new RemoteViews(context.getPackageName(),
                wide ? R.layout.widget_route : R.layout.widget_orbit);
        PendingIntent open = PendingIntent.getActivity(context, 0, launcher(context), PendingIntent.FLAG_IMMUTABLE);
        if (wide) {
            view.setTextViewText(R.id.widget_status, state.status());
            int icon = R.drawable.widget_power_off;
            if (state.kind == ConnectionState.Kind.CONNECTED) icon = R.drawable.widget_power_on;
            if (state.kind == ConnectionState.Kind.CONNECTING || state.kind == ConnectionState.Kind.RECOVERING)
                icon = R.drawable.widget_power_waiting;
            view.setImageViewResource(R.id.widget_power, icon);
            view.setTextViewText(R.id.widget_location, state.location != null
                    ? state.location : context.getString(R.string.widget_open));
            view.setOnClickPendingIntent(R.id.widget_card, open);
        } else {
            eclipse(context, view, state, previous);
        }
        // Intent.action participates in identity. A stale launcher view cannot invert a newer state.
        Intent tap = new Intent(context, WidgetActionActivity.class).setAction(state.action())
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        int button = wide ? R.id.widget_power : R.id.widget_card;
        view.setContentDescription(button, wide ? state.hint() : "DetourVPN. " + state.status() + ". " + state.hint());
        view.setOnClickPendingIntent(button, state.action() == null ? open
                : PendingIntent.getActivity(context, 1, tap, PendingIntent.FLAG_IMMUTABLE));
        return view;
    }

    private static boolean motionEnabled(Context context) {
        if (Build.VERSION.SDK_INT < 26) return false;
        try {
            var power = context.getSystemService(PowerManager.class);
            return power != null && !power.isPowerSaveMode() && ValueAnimator.areAnimatorsEnabled();
        } catch (RuntimeException unavailable) { return false; }
    }

    private static void eclipse(Context context, RemoteViews view, WidgetState state,
            ConnectionState.Kind previous) {
        EclipseMotion pose = EclipseMotion.pose(state.kind);
        boolean connecting = state.kind == ConnectionState.Kind.CONNECTING;
        String text = connecting ? "Подключение…" : state.status();
        var title = new SpannableString("● " + text);
        title.setSpan(new ForegroundColorSpan(pose.accent), 0, 1, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        view.setTextViewText(R.id.widget_status, title);
        view.setTextViewText(R.id.eclipse_hint, connecting ? "Ждём ответа VPN" : state.hint());
        int image = pose.resource(previous, state.kind != null && state.kind != ConnectionState.Kind.FAILED
                && motionEnabled(context));
        // Only the non-interactive image changes drawable state. The outer card remains clickable.
        // Full RemoteViews updates preserve action order; no frame broadcasts or polling.
        if (image != pose.still) view.setBoolean(R.id.widget_power, "setEnabled", false);
        view.setImageViewResource(R.id.widget_power, image);
        if (image != pose.still) view.setBoolean(R.id.widget_power, "setEnabled", true);
    }
}
