package org.example.vpnpoc;

import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.net.VpnService;
import android.os.PowerManager;
import android.os.SystemClock;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.SocketTimeoutException;
import java.net.URI;
import java.net.URL;
import java.net.UnknownHostException;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import org.json.JSONObject;

/**
 * ADR-097: renews the current access window from the app process without the Flutter engine, so
 * Doze pausing Dart timers no longer ends the tunnel. It holds only a connection-scoped renew
 * token (never the refresh or access token), talks only to the API origin the app already uses,
 * and stops on any refusal. Doze wake-ups come from allow-while-idle alarms; a short wake lock
 * covers each attempt only.
 */
final class NativeRenewer {
    static final String ACTION = "org.example.vpnpoc.action.RENEW_WINDOW";
    private static final int TIMEOUT_MS = 10000;
    private static final int PENDING_POLLS = 15;
    private static final long PENDING_POLL_MS = 2000;
    /** No new pending poll this long after a wake-up began, so attempts fit the 60 s lock. */
    private static final long PENDING_BUDGET_MS = 40000;
    private static final long LOCK_MS = 60000;
    /** Overall bound for one HTTP call: connect, write and read each have TIMEOUT_MS. */
    private static final long CALL_DEADLINE_MS = 25000;
    /** Daemon thread that disconnects a call which outlives CALL_DEADLINE_MS. */
    private static final ScheduledExecutorService WATCHDOG =
            Executors.newSingleThreadScheduledExecutor(r -> {
                Thread t = new Thread(r, "detourvpn-renew-watchdog");
                t.setDaemon(true);
                return t;
            });

    private final ClientApplication app;
    private final ScheduledExecutorService io = Executors.newSingleThreadScheduledExecutor();
    private volatile State state;
    private ScheduledFuture<?> next;
    /** Last refusal code, shown in diagnostics; never contains the token. */
    volatile String stoppedReason = "";

    private static final class State {
        final NativeRenewal plan;
        final URI origin;
        final String token;
        final long appGeneration;
        long alarmAt = -1;
        boolean alarmIsExact;
        boolean recheckQueued;
        long lastRecheck = Long.MIN_VALUE / 2;
        State(NativeRenewal plan, URI origin, String token, long appGeneration) {
            this.plan = plan; this.origin = origin; this.token = token;
            this.appGeneration = appGeneration;
        }
    }

    NativeRenewer(ClientApplication app) { this.app = app; }

    boolean active() { return state != null; }

    /** Display only: time-based policy for this window; null when native does not renew. */
    Long statusRenewLeadMs() {
        State current = state;
        return current == null ? null
                : current.plan.renewBeforeMs(current.plan.useExactAlarm(exactAlarmAllowed()));
    }

    /** Called on the app worker thread right after connectWindow succeeded. */
    synchronized void start(Map<String, Object> args, long appGeneration) {
        URI origin = URI.create((String) args.get("origin"));
        if (!"https".equals(origin.getScheme()) || origin.getHost() == null
                || origin.getRawUserInfo() != null || origin.getRawQuery() != null
                || origin.getRawFragment() != null
                || (origin.getRawPath() != null && !origin.getRawPath().isEmpty()
                        && !origin.getRawPath().equals("/")))
            throw new IllegalArgumentException();
        String token = (String) args.get("token");
        if (token == null || token.length() < 32 || token.length() > 128
                || !token.matches("[A-Za-z0-9_-]+"))
            throw new IllegalArgumentException();
        var plan = new NativeRenewal((String) args.get("connection"), (String) args.get("runtime"),
                (String) args.get("windowId"), ((Number) args.get("generation")).longValue(),
                ((Number) args.get("budgetBytes")).longValue(),
                ((Number) args.get("windowSeconds")).intValue());
        stop();
        stoppedReason = "";
        State started = new State(plan, origin, token, appGeneration);
        state = started;
        io.execute(() -> tick(started));
    }

    // Serialize ownership and alarm changes only, never HTTP or a call into the app worker.
    // An obsolete finish must not stop a replacement, nor an old schedule re-arm after stop.
    synchronized void stop() {
        state = null;
        if (next != null) next.cancel(false);
        next = null;
        try { alarms().cancel(alarmIntent()); }
        catch (RuntimeException unavailable) {
            // State is already invalid. Alarm failure must not abort the caller's disconnect.
            app.log("renew_alarm_cancel_failed");
        }
    }

    /** Recheck a sleeping retry on a usable handover. Keep the same intent and HTTP 429 gate. */
    synchronized void pathRestored() {
        State current = state;
        if (current == null || current.recheckQueued) return;
        long now = SystemClock.elapsedRealtime();
        if (now - current.lastRecheck < ConnectionSupervisor.FRESH_GAP_MS) return;
        current.recheckQueued = true;
        current.lastRecheck = now;
        io.execute(() -> {
            synchronized (NativeRenewer.this) {
                current.recheckQueued = false;
            }
            tick(current);
        });
    }

    /**
     * Alarm receiver entry point. The wake lock is taken before the broadcast finishes, so the
     * CPU stays up for the attempt without holding the broadcast past its time limit.
     */
    void wake(Runnable done) {
        PowerManager.WakeLock lock = acquire();
        done.run();
        io.execute(() -> {
            try {
                State current = state;
                if (current != null) {
                    current.alarmAt = -1;
                    run(current, true);
                }
            } finally {
                release(lock);
            }
        });
    }

    private void tick(State s) {
        if (state == s) run(s, false);
    }

    private PowerManager.WakeLock acquire() {
        try {
            PowerManager power = (PowerManager) app.getSystemService(Context.POWER_SERVICE);
            PowerManager.WakeLock lock =
                    power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "detourvpn:renew");
            lock.setReferenceCounted(false);
            lock.acquire(LOCK_MS);
            return lock;
        } catch (RuntimeException ignored) {
            return null; // Best effort; the attempt still runs while the CPU happens to be awake.
        }
    }

    private static void release(PowerManager.WakeLock lock) {
        try { if (lock != null && lock.isHeld()) lock.release(); }
        catch (RuntimeException ignored) { /* Released by its timeout. */ }
    }

    /** A local idle sample does not need a wake lock; network attempts and retries do. */
    private final class AttemptWake implements AutoCloseable {
        private boolean covered;
        private PowerManager.WakeLock own;
        AttemptWake(boolean alarmAlreadyHoldsLock) { covered = alarmAlreadyHoldsLock; }
        void cover() {
            if (!covered) {
                covered = true;
                own = acquire();
            }
        }
        @Override public void close() { release(own); }
    }

    /** One wake-up: up to {@link NativeRenewal#BURST_ATTEMPTS} attempts (ADR-118), then the alarm. */
    private void run(State s, boolean alarmAlreadyHoldsLock) {
        long wakeStart = SystemClock.elapsedRealtime();
        try (AttemptWake wake = new AttemptWake(alarmAlreadyHoldsLock)) {
            for (int attempts = 1; ; attempts++) {
                long remaining = attempt(s, wakeStart, wake);
                if (remaining < 0 || state != s) return;
                long delay = NativeRenewal.burstDelayMs(attempts,
                        SystemClock.elapsedRealtime() - wakeStart, remaining);
                if (delay < 0) { retry(s, remaining); return; }
                try {
                    Thread.sleep(delay);
                } catch (InterruptedException stopped) {
                    Thread.currentThread().interrupt();
                    return;
                }
                if (state != s) return;
            }
        }
    }

    /** Returns -1 when this wake-up is settled (renewed, idle, stopped), else the window time left. */
    private long attempt(State s, long wakeStart, AttemptWake wake) {
        long remaining;
        long traffic;
        try {
            long[] live = app.renewalView(s.appGeneration);
            remaining = live[0];
            traffic = live[1];
        } catch (Exception gone) {
            // ADR-152: a worker that did not answer within 5 s is busy, not a stopped tunnel.
            // Before, this ended native renewal for good and the window then expired.
            if (NativeRenewal.viewBusy(gone)) {
                app.log("native_renewal_wait", "worker_busy");
                long retry = NativeRenewal.WORKER_BUSY_RETRY_MS;
                schedule(s, retry, retry, retry);
                return -1;
            }
            finish(s, "tunnel_stopped");
            return -1;
        }
        if (remaining <= 0) { finish(s, "lease_expired"); return -1; }
        if (state != s) return -1;
        NativeRenewal plan = s.plan;
        boolean exact = plan.useExactAlarm(exactAlarmAllowed());
        long now = SystemClock.elapsedRealtime();
        long wait = plan.rateLimitWaitMs(now);
        if (wait > 0) {
            long delay = Math.min(wait, remaining);
            schedule(s, delay, delay, delay);
            return -1;
        }
        if (!plan.due(remaining, traffic, exact, now)) {
            schedule(s, plan.awakeDelayMs(remaining, exact, traffic >= 0 && interactive(),
                            traffic >= 0, now),
                    plan.idleDelayMs(remaining, exact), plan.idleDelayMs(remaining, false));
            return -1;
        }
        wake.cover();
        String key = plan.beginIntent(now);
        try {
            if (plan.needsPost(now)) {
                JSONObject body = new JSONObject()
                        .put("previous_window_id", plan.windowId)
                        .put("idempotency_key", key)
                        .put("budget_bytes", plan.budgetBytes)
                        .put("window_seconds", plan.windowSeconds);
                Response posted = call(s, "POST", "/native-renew", body);
                if (refused(posted.status)) { finish(s, posted.code()); return -1; }
                if (posted.status == 429) return limited(s, now, remaining);
                if (posted.status != 202)
                    return NativeRenewal.remainingAfterIo(remaining, now, SystemClock.elapsedRealtime());
                // The POST can echo an idempotent hold. Only GET proves it is current and active.
                JSONObject held = posted.json.optJSONObject("window");
                String phase = posted.json.optString("state");
                if (held != null && plan.connection.equals(posted.json.optString("id"))
                        && ("pending".equals(phase) || "active".equals(phase))) {
                    plan.noteAccepted(held.optString("connection_id"), held.optString("runtime_id"),
                            held.optString("window_id"), held.optLong("generation", -1),
                            SystemClock.elapsedRealtime());
                }
            }
            for (int poll = 0; poll < PENDING_POLLS && state == s
                    && SystemClock.elapsedRealtime() - wakeStart < PENDING_BUDGET_MS; poll++) {
                Response status = call(s, "GET", "/native", null);
                if (refused(status.status)) { finish(s, status.code()); return -1; }
                if (status.status == 429) return limited(s, now, remaining);
                if (status.status == 200 && "active".equals(status.json.optString("state"))) {
                    JSONObject window = status.json.getJSONObject("window");
                    long generation = window.getLong("generation");
                    if (generation == plan.generation + 1) {
                        long end = plan.adopt(window.getString("connection_id"),
                                window.getString("runtime_id"), window.getString("window_id"),
                                generation, window.getString("issued_at"),
                                window.getString("not_after"), SystemClock.elapsedRealtime(),
                                System.currentTimeMillis());
                        app.advanceNative(s.appGeneration, plan.connection, plan.runtime,
                                generation, end);
                        plan.adopted(generation, window.getString("window_id"), traffic);
                        // A sustained download must not grow the stack across successful grants.
                        long left = Math.max(0, end - SystemClock.elapsedRealtime());
                        schedule(s, 0, plan.idleDelayMs(left, true),
                                plan.idleDelayMs(left, false));
                        return -1;
                    }
                    if (generation != plan.generation) {
                        finish(s, "window_generation_conflict");
                        return -1;
                    }
                    plan.forgetAcceptance();
                } else if (status.status != 200) {
                    break;
                }
                Thread.sleep(PENDING_POLL_MS);
            }
            // Retry GET while the acceptance hint is fresh, otherwise replay the same key.
            return NativeRenewal.remainingAfterIo(remaining, now, SystemClock.elapsedRealtime());
        } catch (InterruptedException stopped) {
            Thread.currentThread().interrupt();
            return -1;
        } catch (IllegalStateException conflict) {
            finish(s, "window_validation_failed");
            return -1;
        } catch (Exception transientFailure) {
            // Network loss, DNS, TLS or malformed JSON: retry inside the window.
            return NativeRenewal.remainingAfterIo(remaining, now, SystemClock.elapsedRealtime());
        }
    }

    /** Return to the scheduler instead of retrying against the same exhausted bucket. */
    private long limited(State s, long sampleAt, long remaining) {
        if (state != s) return -1;
        long now = SystemClock.elapsedRealtime();
        s.plan.rateLimited(now, ThreadLocalRandom.current().nextDouble());
        app.log("native_renewal_wait", "rate_limited");
        long left = NativeRenewal.remainingAfterIo(remaining, sampleAt, now);
        if (left > 0) {
            long delay = Math.min(left, s.plan.rateLimitWaitMs(now));
            schedule(s, delay, delay, delay);
        }
        return -1; // The independent deadline check remains authoritative, even during backoff.
    }

    private static boolean refused(int status) {
        return status == 401 || status == 403 || status == 404 || status == 409 || status == 422;
    }

    private void retry(State s, long remaining) {
        long delay = s.plan.backoffMs(remaining, ThreadLocalRandom.current().nextDouble());
        schedule(s, delay, delay, delay);
    }

    private synchronized void finish(State s, String reason) {
        if (state != s) return;
        stoppedReason = reason;
        app.log("native_renewal_stopped", reason); // ADR-144: a fixed reason code.
        // The window's renewal failed; a tunnel that stopped under us is not a renewal failure.
        if (!"tunnel_stopped".equals(reason)) app.failedAt("native_renewal");
        stop();
    }

    /**
     * ADR-147 (3.2): whether RENEW_WINDOW may use an exact alarm now. Read on every scheduling,
     * because the user can grant or revoke SCHEDULE_EXACT_ALARM at any time.
     */
    private boolean exactAlarmAllowed() {
        try {
            int sdk = android.os.Build.VERSION.SDK_INT;
            return DozeSurvival.exactAlarmAllowed(sdk,
                    sdk >= DozeSurvival.EXACT_ALARM_PERMISSION_SDK && alarms().canScheduleExactAlarms());
        } catch (RuntimeException unavailable) {
            return false;
        }
    }

    /**
     * Schedules the next renewal check: in process after {@code awakeDelayMs}, and by alarm.
     * ADR-147 (3.2): RENEW_WINDOW (and only it) uses {@code setExactAndAllowWhileIdle} when exact
     * alarms are allowed, after {@code exactAlarmDelayMs}. Otherwise, or if the exact call is
     * refused, the inexact {@code setAndAllowWhileIdle} fallback fires after the earlier-margin
     * {@code inexactAlarmDelayMs}.
     *
     * <p>TODO(owner, before any Play Store release): verify the Google Play policy for
     * SCHEDULE_EXACT_ALARM / USE_EXACT_ALARM for a VPN app. Only SCHEDULE_EXACT_ALARM is declared;
     * USE_EXACT_ALARM is restricted by Play to alarm/calendar apps and is deliberately not used.
     */
    private void scheduleAwake(State s, long delayMs) {
        if (state != s) return;
        if (next != null) next.cancel(false);
        next = io.schedule(() -> tick(s), delayMs, TimeUnit.MILLISECONDS);
    }

    private synchronized void schedule(State s, long awakeDelayMs, long exactAlarmDelayMs,
            long inexactAlarmDelayMs) {
        if (state != s) return;
        scheduleAwake(s, awakeDelayMs);
        long now = SystemClock.elapsedRealtime();
        boolean exact = s.plan.useExactAlarm(exactAlarmAllowed());
        if (s.alarmIsExact == exact && NativeRenewal.sameAlarm(now, s.alarmAt,
                now + (s.alarmIsExact ? exactAlarmDelayMs : inexactAlarmDelayMs))) return;
        s.alarmAt = -1;
        if (exact) {
            try {
                alarms().setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP,
                        now + exactAlarmDelayMs, alarmIntent());
                s.alarmAt = now + exactAlarmDelayMs;
                s.alarmIsExact = true;
                return;
            } catch (RuntimeException refused) {
                // SecurityException: the permission was revoked since the check. Fall back below.
                s.plan.exactAlarmRefused();
                app.log("renew_alarm_fallback", "exact_refused");
            }
        }
        try {
            alarms().setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP,
                    now + inexactAlarmDelayMs, alarmIntent());
            s.alarmAt = now + inexactAlarmDelayMs;
            s.alarmIsExact = false;
        } catch (RuntimeException ignored) {
            // The in-process schedule still runs while the CPU is awake.
        }
    }

    private boolean interactive() {
        try {
            PowerManager power = (PowerManager) app.getSystemService(Context.POWER_SERVICE);
            return power != null && power.isInteractive();
        } catch (RuntimeException unavailable) {
            return false;
        }
    }

    private AlarmManager alarms() {
        return (AlarmManager) app.getSystemService(Context.ALARM_SERVICE);
    }

    private PendingIntent alarmIntent() {
        Intent intent = new Intent(app, RenewAlarmReceiver.class).setAction(ACTION);
        return PendingIntent.getBroadcast(app, 0, intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private static final class Response {
        final int status;
        final JSONObject json;
        Response(int status, JSONObject json) { this.status = status; this.json = json; }
        String code() {
            String code = json.optJSONObject("error") != null
                    ? json.optJSONObject("error").optString("code", "")
                    : json.optString("code", json.optString("detail", ""));
            return code.matches("[a-z_]{1,64}") ? code : "renewal_refused";
        }
    }

    /** Test seam for {@link #resolveWithin}; production passes {@code InetAddress::getAllByName}. */
    interface Resolver { InetAddress[] resolve(String host) throws Exception; }

    /**
     * Daemon threads for bounded DNS lookups. A lookup that outlives its bound is abandoned on its
     * thread (the platform resolver cannot be interrupted) and ends with the resolver's own timeout.
     */
    private static final ExecutorService DNS = Executors.newCachedThreadPool(r -> {
        Thread t = new Thread(r, "detourvpn-renew-dns");
        t.setDaemon(true);
        return t;
    });

    /**
     * A-05: resolves {@code host} on a separate thread and waits at most {@code timeoutMs}, so a
     * hanging DNS lookup cannot hold the renewer thread past the call deadline. Timeout and lookup
     * failure are IOExceptions (transient: the window decides). The answer itself is not used to
     * connect; the following connect resolves again and normally hits the platform cache.
     */
    static InetAddress[] resolveWithin(String host, long timeoutMs, Resolver resolver)
            throws IOException, InterruptedException {
        if (timeoutMs <= 0) throw new SocketTimeoutException("dns_timeout");
        Future<InetAddress[]> lookup = DNS.submit(() -> resolver.resolve(host));
        try {
            InetAddress[] found = lookup.get(timeoutMs, TimeUnit.MILLISECONDS);
            if (found == null || found.length == 0) throw new UnknownHostException("dns_empty");
            return found;
        } catch (TimeoutException slow) {
            lookup.cancel(true);
            throw new SocketTimeoutException("dns_timeout");
        } catch (ExecutionException failed) {
            if (failed.getCause() instanceof IOException) throw (IOException) failed.getCause();
            throw new IOException("dns_failed");
        } catch (InterruptedException stopped) {
            lookup.cancel(true);
            throw stopped;
        }
    }

    private Response call(State s, String method, String suffix, JSONObject body) throws Exception {
        String path = "/api/v1/window-tunnels/" + s.plan.connection + suffix;
        // ADR-140: under Lockdown only a protect()ed socket leaves; otherwise the app's own
        // package is outside its VPN and plain platform HTTPS uses the physical network.
        VpnService protector = app.protector;
        switch (RenewalOwner.transport(app.lockdown, protector != null)) {
            case PROTECTED: {
                String host = ProtectedApiRelay.validateApiOrigin(s.origin);
                byte[] bytes = body == null ? null : body.toString().getBytes(StandardCharsets.UTF_8);
                ProtectedHttps.Result result = ProtectedHttps.exchange(protector::protect, host,
                        method, path, s.token, bytes, TIMEOUT_MS, CALL_DEADLINE_MS, WATCHDOG,
                        left -> resolveWithin(host, left, InetAddress::getAllByName)[0]);
                if (result.status == 429) return new Response(429, new JSONObject());
                return new Response(result.status,
                        result.body.isEmpty() ? new JSONObject() : new JSONObject(result.body));
            }
            case NONE:
                throw new java.io.IOException("no_protected_path"); // Transient; window decides.
            default:
                break;
        }
        // A-05: the DNS step shares the CALL_DEADLINE_MS budget with the HTTP exchange below.
        long started = SystemClock.elapsedRealtime();
        resolveWithin(s.origin.getHost(), CALL_DEADLINE_MS, InetAddress::getAllByName);
        long left = Math.max(1, CALL_DEADLINE_MS - (SystemClock.elapsedRealtime() - started));
        String base = s.origin.toString().replaceAll("/+$", "");
        URL url = new URL(base + path);
        HttpURLConnection connection = (HttpURLConnection) url.openConnection();
        // ADR-165 item 2: the per-read timeouts alone let a slow-dripping answer hold the renewer
        // thread past the window's end. The watchdog disconnects after the overall deadline; the
        // DNS lookup was bounded above (A-05) and its time is taken out of this budget.
        ScheduledFuture<?> deadline = WATCHDOG.schedule(connection::disconnect,
                left, TimeUnit.MILLISECONDS);
        try {
            connection.setInstanceFollowRedirects(false);
            connection.setUseCaches(false);
            connection.setConnectTimeout(TIMEOUT_MS);
            connection.setReadTimeout(TIMEOUT_MS);
            connection.setRequestMethod(method);
            connection.setRequestProperty("Accept", "application/json");
            connection.setRequestProperty("X-Window-Renew-Token", s.token);
            if (body != null) {
                byte[] bytes = body.toString().getBytes(StandardCharsets.UTF_8);
                connection.setDoOutput(true);
                connection.setRequestProperty("Content-Type", "application/json");
                connection.setFixedLengthStreamingMode(bytes.length);
                try (OutputStream out = connection.getOutputStream()) { out.write(bytes); }
            }
            int status = connection.getResponseCode();
            if (status == 429) return new Response(429, new JSONObject());
            InputStream stream = status >= 400 ? connection.getErrorStream()
                    : connection.getInputStream();
            String text = stream == null ? "" : read(stream);
            return new Response(status, text.isEmpty() ? new JSONObject() : new JSONObject(text));
        } finally {
            deadline.cancel(false);
            connection.disconnect();
        }
    }

    private static String read(InputStream stream) throws Exception {
        try (InputStream in = stream) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[4096];
            int total = 0;
            for (int n; (n = in.read(buffer)) > 0; ) {
                total += n;
                if (total > 65536) throw new IllegalArgumentException();
                out.write(buffer, 0, n);
            }
            return out.toString("UTF-8");
        }
    }
}
