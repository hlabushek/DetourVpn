package org.example.vpnpoc;

import static org.junit.Assert.assertTrue;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import org.junit.Test;

/**
 * Static guards for ClientApplication wiring that has no JVM-testable seam (ADR-153 onwards), in
 * the style of {@link SystemIntegrationWiringTest}. Run with the working directory
 * {@code apps/client/android/app} (Gradle's default for unit tests). Behaviour needs a device.
 */
public class ConnectionWiringTest {
    static String source(String name) throws Exception {
        return new String(Files.readAllBytes(Paths.get("src", "main", "java", "org", "example",
                "vpnpoc", name)), StandardCharsets.UTF_8);
    }

    static String body(String text, String signature) {
        int start = text.indexOf(signature);
        assertTrue(signature + " present", start >= 0);
        int brace = text.indexOf('{', start);
        int depth = 0;
        for (int i = brace; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == '{') depth++;
            if (c == '}' && --depth == 0) return text.substring(brace, i + 1);
        }
        throw new AssertionError("unbalanced " + signature);
    }

    /** ADR-153: every stop and every new window resets the watchdog; a window starts its own. */
    @Test public void theWatchdogForgetsTheOldWindowOnStopAndOnANewWindow() throws Exception {
        String app = source("ClientApplication.java");
        String forget = body(app, "private void forgetWindowWatch()");
        assertTrue(forget.contains("watchdog.tunnelDown()"));
        assertTrue(forget.contains("pendingCheck.cancel(false)"));
        assertTrue(body(app, "void stop() throws Exception").contains("forgetWindowWatch()"));
        assertTrue(body(app, "void prepareWindow()").contains("forgetWindowWatch()"));
        String begin = body(app, "void beginWindow()");
        assertTrue(begin.indexOf("watchdog.tunnelUp(now)") > begin.indexOf("windowUpAt = now"));
    }

    /**
     * ADR-157: stopService on the companion happens only after the running check, and a
     * companion that reaches the foreground re-runs the decision (which then stops it).
     */
    @Test public void theCompanionIsNeverStoppedBeforeItIsInTheForeground() throws Exception {
        String app = source("ClientApplication.java");
        String aids = body(app, "private void updateDozeAids()");
        int guard = aids.indexOf("DozeSurvival.companionMayStop(companionRunning)");
        int stop = aids.indexOf("stopService(");
        assertTrue("guarded before the stop", guard >= 0 && stop > guard);
        assertTrue(aids.indexOf("stopService(") == aids.lastIndexOf("stopService("));
        String started = body(app, "void companionStarted()");
        assertTrue(started.indexOf("companionRunning = true")
                < started.indexOf("worker.execute(this::updateDozeAids)"));
        String service = source("RecoveryCompanionService.java");
        String start = body(service, "public int onStartCommand(");
        assertTrue("reported only after startForeground",
                start.indexOf("startForeground(") < start.indexOf("companionStarted()"));
    }

    /** ADR-160: every handshake age comes from the monotonic HandshakeClock. */
    @Test public void handshakeAgesAreMonotonic() throws Exception {
        String app = source("ClientApplication.java");
        assertTrue("no per-read wall-clock age", !app.contains("now - handshake")
                && !app.contains("wall - handshake") && !app.contains("handshake <= "));
        for (String method : new String[] {"ConnectionState connectionState()",
                "private void watchTunnel()", "Map<String, Object> snapshot()"}) {
            String sample = body(app, method);
            assertTrue(sample.contains("provider.lastHandshakeEpochMillis()"));
            assertTrue(sample.contains("handshakeClock.ageMs("));
            assertTrue(!sample.contains("provider.lastHandshakeSeconds()"));
        }
    }

    /**
     * ADR-146 (overnight A4): after a restart in place the underlying network is set only after
     * the new interface exists (restartInPlace first, then the stale flag, then applyUnderlying),
     * and a flag that could not be applied yet is retried by the next watch tick. Static order
     * check only: whether establish() really clears the underlying network needs a device.
     */
    @Test public void theUnderlyingNetworkIsSetAfterTheRestartInPlace() throws Exception {
        String app = source("ClientApplication.java");
        String restart = body(app, "private void restartTunnel()");
        int inPlace = restart.indexOf("provider.restartInPlace()");
        int stale = restart.indexOf("underlyingStale = true");
        int apply = restart.indexOf("applyUnderlying()");
        int failed = restart.indexOf("catch (");
        assertTrue("restart in place first", inPlace >= 0 && stale > inPlace);
        assertTrue("then the underlying network", apply > stale);
        assertTrue("only the SDK failure triggers teardown", failed > inPlace && failed < stale);
        assertTrue(restart.indexOf("giveUpWindow(") > failed
                && restart.lastIndexOf("giveUpWindow(") < stale);
        assertTrue(restart.indexOf("restarted = provider.isUp()") > inPlace);
        assertTrue(restart.indexOf("if (!restarted)") > failed);
        assertTrue(restart.indexOf("watchdog.restartCompleted(") > restart.indexOf("if (!restarted)"));
        assertTrue(restart.indexOf("enforceDeadline()") > inPlace
                && restart.indexOf("enforceDeadline()") < apply);
        assertTrue("one restart per call", inPlace == restart.lastIndexOf("provider.restartInPlace()"));
        String begin = body(app, "void beginWindow()");
        assertTrue("a new window sets it too",
                begin.indexOf("underlyingStale = true") >= 0
                        && begin.indexOf("applyUnderlying()") > begin.indexOf("underlyingStale = true"));
        String watch = body(app, "private void watchTunnel()");
        assertTrue("a stale flag is retried on the next tick", watch.contains("applyUnderlying()"));
        String applyBody = body(app, "private void applyUnderlying()");
        assertTrue("never cleared while the tunnel is down",
                applyBody.indexOf("!tunnelUpNow()") >= 0
                        && applyBody.indexOf("!tunnelUpNow()") < applyBody.indexOf("underlyingStale = false"));
    }

    /** A per-UID default callback can select our own VPN, as observed on Pixel. */
    @Test public void modernAndroidObservesAPhysicalNetworkRatherThanItsOwnVpn() throws Exception {
        String app = source("ClientApplication.java");
        String watch = body(app, "private void watchNetwork()");
        assertTrue("modern Android requests a matching non-VPN path",
                watch.contains("registerBestMatchingNetworkCallback")
                        && watch.contains("NET_CAPABILITY_NOT_VPN"));
        assertTrue("capabilities, not onAvailable alone, prove the path is physical",
                watch.contains("reportedCapabilities") && watch.contains("TRANSPORT_VPN"));
        assertTrue("the API 24-30 fallback remains", watch.contains("registerDefaultNetworkCallback"));
    }

    /** ADR-155: a failed native init is retried before UI calls and before a restore engine. */
    @Test public void aFailedNativeInitIsRetriedBeforeItIsNeeded() throws Exception {
        String app = source("ClientApplication.java");
        assertTrue(body(app, "public void onCreate()").contains("worker.execute(this::initNative)"));
        String ensure = body(app, "boolean ensureNative()");
        assertTrue(ensure.contains("ConnectionSupervisor.nativeInitRetryDue(initFailedAt"));
        assertTrue(ensure.contains("initNative()"));
        String init = body(app, "private void initNative()");
        assertTrue("the device key is never replaced", init.contains("if (key == null) key = vault.device()"));
        assertTrue(init.contains("initFailedAt = SystemClock.elapsedRealtime()"));
        String restore = body(app, "void startAlwaysOnRecovery(VpnService service)");
        assertTrue(restore.indexOf("ensureNative()") >= 0
                && restore.indexOf("ensureNative()") < restore.indexOf("provider == null"));
        String activity = source("ClientActivity.java");
        int retry = activity.indexOf("if (!storage && !preference) app.ensureNative();");
        int check = activity.indexOf("if (!storage && !preference && app.provider == null)");
        assertTrue("retried before the provider check", retry >= 0 && check > retry);
    }

    @Test public void lossInvalidatesProbesEvenBetweenTicks() throws Exception {
        String app = source("ClientApplication.java");
        String apply = body(app, "private void applyNetwork(");
        assertTrue(apply.contains("!physical.usable() && out.publishState"));
        assertTrue(apply.contains("deadPeer.pathInterrupted()"));
        String result = body(app, "private void probeFinished(");
        int check = result.indexOf("!deadPeer.acceptsProbe(id)");
        assertTrue(check >= 0 && result.indexOf("deadPeer.probeResult(") > check);
        String pending = body(app, "private void schedulePendingWatch(");
        assertTrue(pending.contains("if (!physical.usable()) return;"));
        String underlying = body(app, "private void applyUnderlying()");
        assertTrue(underlying.indexOf("underlyingStale = false")
                > underlying.indexOf("service.setUnderlyingNetworks("));
    }

    @Test public void renewerKeepsTeardownIndependentOfTheAlarmService() throws Exception {
        String renew = source("NativeRenewer.java");
        String stop = body(renew, "synchronized void stop()");
        assertTrue(stop.indexOf("state = null") >= 0);
        assertTrue(stop.indexOf("try { alarms().cancel(") > stop.indexOf("state = null"));
        assertTrue(stop.contains("catch (RuntimeException"));
        assertTrue(body(renew, "private synchronized void finish(").contains("if (state != s)"));
        String schedule = body(renew, "private synchronized void schedule(");
        assertTrue(schedule.contains("if (state != s)"));
        assertTrue(schedule.contains("s.plan.exactAlarmRefused()"));
        String attempt = body(renew, "private long attempt(");
        assertTrue(attempt.contains("plan.useExactAlarm(exactAlarmAllowed())"));
        assertTrue(attempt.indexOf("plan.rateLimitWaitMs(") < attempt.indexOf("plan.due("));
        assertTrue(body(source("ClientApplication.java"), "private void applyNetwork(")
                .contains("if (physical.usable() && tunnelUpNow()) renewer.pathRestored()"));
    }

    @Test public void legacyPassiveCandidatesDoNotBindOrAdvertiseAnInferredDefault() throws Exception {
        String app = source("ClientApplication.java");
        String watch = body(app, "private void watchNetwork()");
        int best = watch.indexOf("registerBestMatchingNetworkCallback(");
        int passive = watch.indexOf("manager.registerNetworkCallback(physicalRequest,");
        assertTrue(best >= 0 && passive > best);
        assertTrue(watch.contains("candidates.preferred(network)"));
        assertTrue(watch.contains("candidates.lost(network)"));
        assertTrue(!watch.contains("requestNetwork(") && !watch.contains("bindProcessToNetwork("));
        assertTrue(body(app, "private void applyUnderlying()").contains("|| passiveNetworkFallback"));
    }

    @Test public void androidProofRetainsSdkPrecisionUntilTheFlutterBoundary() throws Exception {
        String app = source("ClientApplication.java");
        String snapshot = body(app, "Map<String, Object> snapshot()");
        assertTrue(snapshot.contains("handshakeAgeMs < changeAge"));
        assertTrue(snapshot.contains("watchdog.awaitingNetworkProof(sampledAt, handshakeAgeMs)"));
        assertTrue(snapshot.contains("value.put(\"handshakeAgeMs\", handshakeAgeMs)"));
        String provider = new String(Files.readAllBytes(Paths.get("..", "..", "..", "android",
                "app", "src", "main", "java", "org", "example", "vpnpoc", "AwgProviderV1.java")),
                StandardCharsets.UTF_8);
        String precise = body(provider, "public long lastHandshakeEpochMillis()");
        assertTrue(precise.contains("peers.length != 1"));
        assertTrue(precise.contains("peer.latestHandshakeEpochMillis()"));
    }

    @Test public void watchdogAndExpiryOnlyReportDownAfterTheBackendConfirmsIt() throws Exception {
        String app = source("ClientApplication.java");
        String stop = body(app, "void stop() throws Exception");
        int confirm = stop.indexOf("ProviderStop.confirmed(provider::disconnect, provider::isUp)");
        assertTrue(confirm >= 0 && stop.indexOf("setDeadline(0)") > confirm
                && stop.indexOf("window.clear()") > confirm);
        assertTrue(body(app, "void enforceDeadline()").contains("stopAutomaticWindow("));
        assertTrue(body(app, "private void giveUpWindow(").contains("stopAutomaticWindow("));
        String automatic = body(app, "private void stopAutomaticWindow(");
        int seal = automatic.indexOf("window.closing = true");
        int arm = automatic.indexOf("armWatch(");
        int exit = automatic.indexOf("return;", arm);
        assertTrue(seal >= 0 && arm > seal && exit > arm && automatic.indexOf("stopped(why)") > exit);
        assertTrue(body(app, "void evaluateRecovery()").contains("if (window.closing) return;"));
        assertTrue(body(app, "private void watchTunnel()").indexOf("if (window.closing)")
                < body(app, "private void watchTunnel()").indexOf("watchdog.decide("));
    }
}
