package org.example.vpnpoc;

import static org.junit.Assert.*;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import org.junit.Test;

/** ADR-227. JVM policy tests followed by static guards for Android-only wiring. */
public class ServiceLifecycleTest {
    @Test public void delayedServiceAndColdStickyNeedBothIntentStores() {
        var supervisor = new ConnectionSupervisor();
        supervisor.restore(true);
        assertTrue(ServiceLifecycle.restoreAllowed(supervisor.desired(), true, supervisor.lastStop()));
        // The channel sealed persistent intent but its worker call has yet to run.
        assertFalse(ServiceLifecycle.restoreAllowed(supervisor.desired(), false, supervisor.lastStop()));
        supervisor.userDisconnected();
        assertFalse(ServiceLifecycle.restoreAllowed(supervisor.desired(), true, supervisor.lastStop()));
        var cold = new ConnectionSupervisor();
        cold.restore(false);
        assertFalse(ServiceLifecycle.restoreAllowed(cold.desired(), false, cold.lastStop()));
        assertFalse(ServiceLifecycle.restoreAllowed(cold.desired(), true, cold.lastStop()));
    }

    @Test public void terminalFailuresNeverAuthorizeAStaleRestore() {
        for (String code : new String[] {"user_stop", "vpn_revoked", "session_missing",
                "device_revoked", "invalid_origin", "quota_exhausted"}) {
            assertFalse(code, ServiceLifecycle.restoreAllowed(true, true, code));
        }
        for (String code : new String[] {"service_died", "network_unavailable",
                "background_start_refused", "native_unavailable"}) {
            assertTrue(code, ServiceLifecycle.restoreAllowed(true, true, code));
        }
    }

    @Test public void onlyOwnUserExitAfterCurrentConnectCounts() {
        assertTrue(ServiceLifecycle.stoppedByUser(true, true, 12, 10, 4, 20));
        assertFalse(ServiceLifecycle.stoppedByUser(false, true, 12, 10, 4, 20)); // low memory
        assertFalse(ServiceLifecycle.stoppedByUser(true, false, 12, 10, 4, 20)); // another process
        assertFalse(ServiceLifecycle.stoppedByUser(true, true, 9, 10, 4, 20)); // older opt-in
        assertFalse(ServiceLifecycle.stoppedByUser(true, true, 21, 10, 4, 20)); // future timestamp
        assertFalse(ServiceLifecycle.stoppedByUser(true, true, 12, 0, 4, 20)); // migrated preference
        assertFalse(ServiceLifecycle.stoppedByUser(true, true, 12, 10, 12, 20)); // OS update marker
    }

    @Test public void coldUserStopDefeatsLateAlarmAndFreshNetworkButNewConnectWorks() {
        var s = new ConnectionSupervisor();
        s.restore(true);
        s.attemptStarted(20, 0.5);
        s.startRefused(20);
        assertTrue(s.desired());
        assertEquals(ConnectionSupervisor.Action.WAIT, s.evaluate(21, false, false, false, true).action);
        s.userDisconnected();
        assertEquals(ConnectionSupervisor.Action.NONE, s.evaluate(100000, false, false, false, true).action);
        assertEquals(ConnectionSupervisor.Action.NONE, s.freshSignal(100000, false, false, true).action);
        s.userConnected();
        assertTrue(ServiceLifecycle.restoreAllowed(s.desired(), true, s.lastStop()));
    }

    @Test public void promotedServiceOnlyStopsWhenCompletelyIdle() {
        assertTrue(ServiceLifecycle.orphaned(false, 0, false, false, false));
        assertFalse(ServiceLifecycle.orphaned(true, 0, false, false, false));
        assertFalse(ServiceLifecycle.orphaned(false, 1, false, false, false));
        assertFalse(ServiceLifecycle.orphaned(false, 0, true, false, false));
        assertFalse(ServiceLifecycle.orphaned(false, 0, false, true, false));
        assertFalse(ServiceLifecycle.orphaned(false, 0, false, false, true));
    }

    private static String java(String filename) throws Exception {
        return new String(Files.readAllBytes(Paths.get("src/main/java/org/example/vpnpoc",
                filename + ".java")), StandardCharsets.UTF_8);
    }

    private static void ordered(String text, String... steps) {
        int start = 0;
        for (String step : steps) {
            int next = text.indexOf(step, start);
            assertTrue("missing or out of order: " + step, next >= start);
            start = next + step.length();
        }
    }

    @Test public void refusedPromotionCannotPublishAServiceOrRequestStickyRestart() throws Exception {
        String patch = new String(Files.readAllBytes(Paths.get("../../../android/patches/go-only.patch")),
                StandardCharsets.UTF_8);
        ordered(patch, "public void onCreate()", "promote();", "foregroundReady = true",
                "catch (final RuntimeException refused)", "alwaysOnCallback.foregroundRefused()",
                "stopSelf();", "return;", "alwaysOnCallback.serviceCreated(this)",
                "+            vpnService.complete(this);", "public void onDestroy()",
                "foregroundReady = false", "vpnService = vpnService.newIncompleteFuture()",
                "alwaysOnCallback.alwaysOnStopped(this)", "public int onStartCommand(",
                "if (!usable())", "return START_NOT_STICKY", "SERVICE_INTERFACE.equals(",
                "alwaysOnCallback.alwaysOnTriggered(this)", "return START_STICKY");
        assertEquals(2, patch.split(java.util.regex.Pattern.quote("+            vpnService.complete(this);"), -1).length);
        ordered(patch, "public void onRevoke()", "revoked = true;", "super.onRevoke()");
    }

    @Test public void explicitStopDoesNotWaitForSuccessfulNativeInit() throws Exception {
        ordered(java("ClientActivity"), "if (userStop) app.sealUserStop()", "app.worker.execute(",
                "app.userDisconnect()", "result.success(null)", "app.ensureNative()");
        String app = java("ClientApplication");
        ordered(app, "AndroidStopHistory.stopped", "userDisconnect()", "supervisor.restore(",
                "worker.execute(this::initNative)");
        ordered(app, "void startAlwaysOnRecovery(", "if (!currentService(service)) return;",
                "tap == null && !restoreWanted()", "service.stopSelf()", "ensureNative()",
                "consentRevoked()", "ProtectedApiRelay.forApiOrigin(");
        ordered(app, "case \"connectWindow\"", "!currentService(recoveryService)",
                "!restoreWanted()", "provider.connect(config)", "!currentService(recoveryService)",
                "!restoreWanted()", "beginWindow()");
        ordered(app, "void stopAlwaysOnService(", "EngineAssembly.revoked(service)", "if (revoked) consentRevoked()");
        String original = new String(Files.readAllBytes(Paths.get("src/goBackend/java/org/example/vpnpoc/EngineAssembly.java")), StandardCharsets.UTF_8);
        String candidate = new String(Files.readAllBytes(Paths.get("src/domainLab/java/org/example/vpnpoc/EngineAssembly.java")), StandardCharsets.UTF_8);
        assertTrue(original.contains("vpn.wasRevoked()"));
        assertTrue(candidate.contains("vpn.wasRevoked()"));
    }

    @Test public void failedSchedulesAreNotCachedAndStoppedJobsCannotReportCompletion() throws Exception {
        String job = java("BackstopJobService");
        ordered(job, "activeRun = run", "activeRun == run", "if (activeRun != run) return;",
                "jobFinished(params, false)", "onStopJob(", "activeRun = null;");
        ordered(job, "boolean ensureScheduled", "if (scheduler == null) return false;",
                "return scheduler.schedule(", "== JobScheduler.RESULT_SUCCESS");
        ordered(java("ClientApplication"), "backstopScheduled = BackstopJobService.ensureScheduled(this)",
                "if (!backstopScheduled)", "backstopRetryAt = now +", "worker.schedule(",
                "void backstop(", "if (!active.getAsBoolean()) return;", "freshSignal(\"backstop\", before)",
                "mainThread.post(done)");
    }

    @Test public void taskRemovalDoesNotStopVpnAndBootConsentFailureIsNotRevocation() throws Exception {
        String manifest = new String(Files.readAllBytes(Paths.get("src/main/AndroidManifest.xml")),
                StandardCharsets.UTF_8);
        ordered(manifest, "GoBackend$VpnService", "android:stopWithTask=\"false\"",
                "RecoveryCompanionService", "android:stopWithTask=\"false\"");
        ordered(java("BootReceiver"), "try {", "VpnService.prepare(context)",
                "catch (RuntimeException unavailable)", "return;", "RestoreTrigger.decide(",
                "restoreConsentRevoked()", "EngineAssembly.recoveryIntent(context)", "startForegroundService(restore)", "app.foregroundRefused()");
    }
    @Test public void domainCandidateDispatchesOnlyVerifiedServiceStartsToTheCommonOwner() throws Exception {
        String service = new String(Files.readAllBytes(Paths.get("../../../android/app/src/main/java/org/example/vpnpoc/LibboxVpnService.java")), StandardCharsets.UTF_8);
        ordered(service, "void onCreate()", "startInForeground()", "promoted = true",
                "app.domainLabServiceCreated(this)", "catch (RuntimeException refusal)",
                "app.foregroundRefused()", "stopSelf()");
        ordered(service, "onStartCommand(", "if (!usable())",
                "if (ACTION_START.equals(action)) return START_NOT_STICKY", "EngineAssembly.DOMAIN_RECOVERY",
                "SERVICE_INTERFACE.equals(action) || ACTION_RESTORE.equals(action)",
                "startAlwaysOnRecovery(this)", "stopSelfResult(startId)");
        ordered(service, "void onRevoke()", "revoked = true;", "stopBoxBestEffort()", "super.onRevoke()");
    }
}
