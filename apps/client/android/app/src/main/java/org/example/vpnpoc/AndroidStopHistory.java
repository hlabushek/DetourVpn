package org.example.vpnpoc;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.os.Build;

/** Own-process history only, once per cold start while wanted; no descriptions, traces or logs. */
final class AndroidStopHistory {
    private AndroidStopHistory() {}

    static boolean stopped(Context app, long connectedMs) {
        if (Build.VERSION.SDK_INT < 30) return false;
        try {
            var manager = app.getSystemService(ActivityManager.class);
            if (manager == null) return false;
            if (Build.VERSION.SDK_INT >= 35 && forceStopped(manager)) return true;
            String name = app.getPackageName();
            var exits = manager.getHistoricalProcessExitReasons(name, 0, 1);
            if (exits.isEmpty()) return false;
            var exit = exits.get(0);
            long update = Build.VERSION.SDK_INT >= 34 ? 0
                    : app.getPackageManager().getPackageInfo(name, 0).lastUpdateTime;
            return ServiceLifecycle.stoppedByUser(
                    exit.getReason() == ApplicationExitInfo.REASON_USER_REQUESTED,
                    name.equals(exit.getProcessName()), exit.getTimestamp(), connectedMs, update,
                    System.currentTimeMillis());
        } catch (Exception | LinkageError unavailable) {
            // OEM history is best effort. Never infer a user stop from a missing record.
            return false;
        }
    }

    @android.annotation.TargetApi(35)
    private static boolean forceStopped(ActivityManager manager) {
        try {
            var starts = manager.getHistoricalProcessStartReasons(1);
            return !starts.isEmpty() && starts.get(0).getPid() == android.os.Process.myPid()
                    && starts.get(0).wasForceStopped();
        } catch (RuntimeException | LinkageError unavailable) {
            return false;
        }
    }
}
