package org.example.vpnpoc;

import android.app.Activity;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;

/** ADR-215. Non-exported, invoked by the immutable widget PendingIntent, not a deep link. */
public final class WidgetActionActivity extends Activity {
    private final Handler main = new Handler(Looper.getMainLooper());
    private volatile boolean live = true;
    private void close() { live = false; finish(); }
    private final Runnable timeout = this::close;

    @Override protected void onDestroy() {
        live = false;
        main.removeCallbacks(timeout);
        super.onDestroy();
    }

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        String action = getIntent().getAction();
        if (saved != null || !QuickActions.unlocked(this)
                || (!"connect".equals(action) && !"disconnect".equals(action))) {
            close();
            return;
        }
        ClientApplication app = (ClientApplication) getApplication();
        main.postDelayed(timeout, 4_000); // Never leave an invisible Activity over the launcher.
        var tap = new QuickLaunch.Tap(action, app.generation.get(), SystemClock.elapsedRealtime());
        QuickActions.submit(app, tap, () -> live, open -> {
            if (live && open && !isFinishing() && !isDestroyed() && QuickActions.unlocked(this))
                startActivity(DetourWidgets.launcher(this));
            close();
        });
    }
}
