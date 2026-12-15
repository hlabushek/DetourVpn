// ADR-217. TEST ONLY: deterministic timers, synthetic API and Android snapshots. No real VPN.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/api.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/native_tunnel.dart';
import 'package:vpn_client/window_connection.dart';

import 'window_connection_test.dart' show IntentNative, WindowsApi, node;

class _Api extends WindowsApi {
  String? rejectChallenge;
  String? rejectAdmission;
  int challenges = 0;
  Completer<void>? challengeGate;
  bool loseAdmission = false;
  String? lostKey;
  final admissionKeys = <String>[];
  bool rejectFirstReplay = false;

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (method == 'POST' && path.contains('/key-challenge/')) {
      challenges++;
      if (challengeGate != null) await challengeGate!.future;
      final code = rejectChallenge;
      rejectChallenge = null;
      if (code != null) throw ClientError(code);
    }
    if (method == 'POST' && path == WindowConnectionController.root) {
      final key = body!['idempotency_key'] as String;
      admissionKeys.add(key);
      if (key == lostKey) {
        if (rejectFirstReplay) {
          rejectFirstReplay = false;
          throw const ClientError('window_tunnels_unavailable');
        }
        return view(); // Idempotent lookup: the first POST already committed.
      }
      if (loseAdmission) {
        loseAdmission = false;
        lostKey = key;
        await super.call(method, path, body);
        throw const ClientError('storage_unavailable');
      }
      final code = rejectAdmission;
      rejectAdmission = null;
      // Rejection before reservation (e.g. unavailable service inventory).
      if (code != null) throw ClientError(code);
    }
    return super.call(method, path, body);
  }
}

class _Android extends IntentNative {
  @override
  Future<void> connectWindow(
    String config,
    Map<String, dynamic> grant,
    int remainingMs,
  ) async {
    await connect(config, remainingMs);
    desired = true;
    remaining = remainingMs;
    reason = '';
  }

  @override
  Future<NativeSnapshot> snapshot() async => NativeSnapshot(
    up: up,
    network: true,
    handshakeAge: up ? 1 : -1,
    handshakeSeen: starts > 0,
    remainingMs: up ? remaining : 0,
    reason: reason,
    failureStage: reason.isEmpty ? null : 'native_watchdog_restart',
    networkChangeAgeMs: reason.isEmpty ? null : 1500,
    desiredConnected: desired,
    state: up ? 'connected' : 'disconnected',
  );
}

void main() {
  const first = Duration(seconds: 2);
  const next = Duration(seconds: 5);
  late _Api api;
  late _Android native;
  late WindowConnectionController ui;

  Future<void> expire({bool pending = false}) async {
    api = _Api()..freshCreates = true;
    native = _Android();
    ui = WindowConnectionController(
      api,
      native,
      nativeOwnsBackgroundRecovery: true,
      windowSeconds: 90,
      renewBeforeMs: 1000,
      pollInterval: const Duration(days: 1),
    )..selectedNode = node;
    await ui.connect();
    await ui.refresh();
    expect(ui.phase, ConnectionPhase.connected);
    native
      ..up = false
      ..reason = 'lease_expired';
    if (pending) api.pendingDeletes = 1;
    await ui.refresh();
    expect(ui.error, 'lease_expired');
    expect(ui.diagnosticStage, 'native_watchdog_restart');
    expect(ui.diagnosticHandshake, 'confirmed');
    expect(ui.diagnosticNetworkChange, 'recent');
    expect(native.up, isFalse);
    expect(api.deletes, 1);
    if (pending) {
      expect(ui.remotePending, isTrue);
      expect(api.creates, 1);
      await ui.refresh();
      expect(api.deletes, 2);
    }
    expect(ui.hasLease, isFalse);
  }

  for (final code in [
    'storage_unavailable',
    'window_tunnels_unavailable',
    'database_clock_unavailable',
    'dependencies_unavailable',
    'agent_unavailable',
  ]) {
    testWidgets(
      'expired lease then $code retries a fresh window without a tap',
      (tester) async {
        await expire(pending: true);
        if (code == 'storage_unavailable' ||
            code == 'dependencies_unavailable') {
          api.rejectChallenge = code;
        } else {
          api.rejectAdmission = code;
        }
        await tester.pump(first);
        expect(ui.error, code);
        expect(
          native.intentEnds,
          0,
          reason: 'transient service failure, not a user stop',
        );
        expect(native.desired, isTrue);
        expect(native.up, isFalse);
        await tester.pump(next - const Duration(milliseconds: 1));
        expect(api.creates, 1);
        await tester.pump(const Duration(milliseconds: 1));
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.connected);
        expect(api.creates, 2);
        expect(api.createKeys.toSet(), hasLength(2));
        expect(api.renewKeys, isEmpty);
        expect(native.starts, 2);
        expect(native.advances, 0);
        ui.dispose();
      },
    );
  }

  testWidgets('unknown admission is settled under the same key before retry', (
    tester,
  ) async {
    await expire();
    api
      ..loseAdmission = true
      ..rejectFirstReplay = true
      ..pendingDeletes = 1;
    await tester.pump(first);
    expect(ui.error, 'storage_unavailable');
    expect(api.admissionKeys.skip(1), [api.lostKey, api.lostKey]);
    expect(ui.remotePending, isTrue);
    expect(native.starts, 1);
    await ui.refresh();
    expect(api.admissionKeys.skip(1), [api.lostKey, api.lostKey, api.lostKey]);
    expect(api.deletes, 2);
    expect(ui.remotePending, isTrue);
    await ui.refresh();
    expect(api.deletes, 3);
    expect(ui.hasLease, isFalse);
    expect(api.creates, 2);
    expect(native.up, isFalse);
    await tester.pump(next);
    await ui.refresh();
    expect(ui.phase, ConnectionPhase.connected);
    expect(api.creates, 3);
    expect(api.createKeys.toSet(), hasLength(3));
    expect(api.admissionKeys, hasLength(5));
    expect(native.starts, 2);
    ui.dispose();
  });

  testWidgets('a user stop cancels the queued retry', (tester) async {
    await expire();
    api.rejectChallenge = 'storage_unavailable';
    await tester.pump(first);
    await ui.disconnect();
    await tester.pump(next);
    expect(native.intentEnds, 1);
    expect(native.desired, isFalse);
    expect(api.challenges, 2);
    expect(native.starts, 1);
    ui.dispose();
  });

  testWidgets('a delayed response after stop cannot revive recovery', (
    tester,
  ) async {
    await expire();
    api
      ..challengeGate = Completer<void>()
      ..rejectChallenge = 'storage_unavailable';
    await tester.pump(first);
    expect(api.challenges, 2);
    final stopped = ui.disconnect();
    api.challengeGate!.complete();
    await stopped;
    await tester.pump(next);
    expect(api.challenges, 2);
    expect(native.starts, 1);
    expect(native.desired, isFalse);
    expect(ui.phase, ConnectionPhase.disconnected);
    ui.dispose();
  });

  testWidgets('a failed manual attempt does not opt into auto recovery', (
    tester,
  ) async {
    await expire();
    await ui.disconnect();
    api.rejectChallenge = 'storage_unavailable';
    await ui.connect();
    await tester.pump(first + next);
    expect(ui.error, 'storage_unavailable');
    expect(api.challenges, 2);
    expect(native.desired, isFalse);
    expect(native.starts, 1);
    ui.dispose();
  });

  testWidgets(
    'background hands off to native; a stop invalidates the deferred retry',
    (tester) async {
      await expire();
      api.rejectChallenge = 'storage_unavailable';
      await tester.pump(first);
      ui.appForegroundChanged(false);
      await tester.pump(next);
      expect(ui.recoveryDeferred, isTrue);
      expect(api.challenges, 2);
      await ui.disconnect();
      ui.appForegroundChanged(true);
      await tester.pump(next);
      expect(api.challenges, 2);
      expect(native.up, isFalse);
      ui.dispose();
    },
  );

  for (final code in [
    'unauthorized',
    'insufficient_quota',
    'quota_inconsistent',
    'window_inconsistent',
    'permission_denied',
  ]) {
    testWidgets('$code does not trigger a retry', (tester) async {
      await expire();
      if (code == 'permission_denied') {
        native.allowed = false;
      } else if (code == 'unauthorized') {
        api.rejectChallenge = code;
      } else {
        api.rejectAdmission = code;
      }
      await tester.pump(first);
      await tester.pump(next);
      expect(ui.error, code);
      expect(native.intentEnds, 1);
      expect(native.up, isFalse);
      expect(api.creates, 1);
      ui.dispose();
    });
  }
}
