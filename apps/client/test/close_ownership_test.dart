// TEST ONLY. Synthetic native and backend owners, no traffic or Android runtime.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/home_screen.dart';
import 'package:vpn_client/native_tunnel.dart';
import 'package:vpn_client/orbit_theme.dart';
import 'package:vpn_client/platform_info.dart';
import 'package:vpn_client/window_connection.dart';

import 'window_connection_test.dart'
    show IntentNative, WindowsApi, connection, node;

class _Host extends IntentNative implements NativeStateSource {
  final events = StreamController<NativeStateEvent>.broadcast(sync: true);

  @override
  Stream<NativeStateEvent> stateEvents() => events.stream;
  int? failAt;
  bool restore = false;
  bool failRead = false;
  int snapshotReads = 0;
  String? stateReason;
  Completer<void>? holdStop;

  @override
  Future<void> disconnect() async {
    if (holdStop != null) await holdStop!.future;
    if (failAt == stops + 1) throw StateError('TEST ONLY stop failed');
    await super.disconnect();
  }

  @override
  Future<void> connectWindow(
    String config,
    Map<String, dynamic> grant,
    int remainingMs,
  ) async {
    await connect(config, remainingMs);
    desired = true;
    age = 1;
    reason = '';
  }

  @override
  Future<NativeSnapshot> snapshot() async {
    snapshotReads++;
    if (failRead) throw StateError('TEST ONLY snapshot unavailable');
    return NativeSnapshot(
      up: up,
      network: true,
      handshakeAge: up ? 1 : -1,
      remainingMs: up ? 59000 : 0,
      reason: reason,
      connectionId: up ? connection : null,
      windowGeneration: up ? 1 : null,
      desiredConnected: desired,
      restoreActive: restore,
      stopCategory: stopCategory,
      handshakeSeen: starts > 0,
      failureStage: reason.isEmpty ? null : 'native_watchdog_restart',
      state: up ? 'connected' : 'disconnected',
      stateReason: stateReason,
    );
  }
}

class _Api extends WindowsApi {
  Completer<void>? wait;
  Completer<void>? monitorGate;
  final monitoring = Completer<void>();
  late final deleting = Completer<void>();

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (method == 'DELETE' && wait != null) {
      deleting.complete();
      await wait!.future;
    }
    if (method == 'GET' &&
        path.endsWith('/$connection') &&
        monitorGate != null) {
      monitoring.complete();
      await monitorGate!.future;
      monitorGate = null;
    }
    return super.call(method, path, body);
  }
}

void main() {
  late _Host host;
  late _Api api;
  late WindowConnectionController c;
  setUp(() {
    host = _Host();
    api = _Api()..freshCreates = true;
    c = WindowConnectionController(
      api,
      host,
      nativeOwnsBackgroundRecovery: true,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 1000,
      snapshotAttempts: 1,
      revokeWaitInterval: Duration.zero,
    )..selectedNode = node;
  });
  tearDown(() async {
    c.dispose();
    await host.events.close();
  });

  Future<void> stoppedByWatchdog() async {
    await c.connect();
    await c.refresh();
    host
      ..up = false
      ..reason = 'native_restart_failed';
    api.pendingDeletes = 1;
    await c.refresh();
    expect(c.remotePending, isTrue);
    expect(c.error, 'native_down');
    expect(c.diagnosticStage, 'native_watchdog_restart');
    expect(c.diagnosticHandshake, 'confirmed');
    expect(api.deletes, 1);
  }

  Future<void> render(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: orbitTheme(Brightness.dark),
        home: Scaffold(
          body: ConnectionScreen(controller: c, onSignOut: () async {}),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  test('startup never adopts an up tunnel whose teardown failed', () async {
    host
      ..up = true
      ..reason = 'native_disconnect_failed'
      ..desired = true;
    api.oldConnection = true;
    await c.refresh();
    await c.connect();
    expect(c.phase, ConnectionPhase.failed);
    expect(c.error, 'native_disconnect_failed');
    expect(api.deletes, 0);
    expect(api.creates, 0);
    expect(api.renewKeys, isEmpty);
    expect(host.stops, 0);
  });

  for (final foregroundOwner in [true, false]) {
    final owner = foregroundOwner ? 'foreground' : 'headless';
    test('$owner owner checks teardown again before Dart renewal', () async {
      final previousPlatform = debugIsWindowsOverride;
      debugIsWindowsOverride = false;
      addTearDown(() => debugIsWindowsOverride = previousPlatform);
      c.dispose();
      c = WindowConnectionController(
        api,
        host,
        nativeOwnsBackgroundRecovery: foregroundOwner,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 120000,
      )..selectedNode = node;
      await c.connect();
      api.monitorGate = Completer<void>();
      final polling = c.refresh();
      await api.monitoring.future;
      host.reason = 'native_disconnect_failed';
      api.monitorGate!.complete();
      await polling;
      expect(c.error, 'native_disconnect_failed');
      expect(c.phase, ConnectionPhase.failed);
      expect(api.renewKeys, isEmpty);
      expect(api.deletes, 0);
      expect(host.advances, 0);
    });
  }

  test(
    'failed teardown event cannot be painted connected by stale API or event',
    () async {
      await c.connect();
      api.monitorGate = Completer<void>();
      final polling = c.refresh();
      await api.monitoring.future;
      host.events.add(
        const NativeStateEvent(
          state: 'failed',
          reason: 'native_disconnect_failed',
          up: true,
          connectionId: connection,
        ),
      );
      host.events.add(
        const NativeStateEvent(
          state: 'connected',
          reason: 'verified',
          up: true,
          connectionId: connection,
        ),
      );
      api.monitorGate!.complete();
      await polling;
      expect(c.error, 'native_disconnect_failed');
      expect(c.phase, ConnectionPhase.failed);
      expect(api.deletes, 0);
      expect(api.renewKeys, isEmpty);
    },
  );

  test('fenced teardown keeps close pending without another DELETE', () async {
    await stoppedByWatchdog();
    host
      ..up = true
      ..reason = 'native_disconnect_failed';
    await c.refresh();
    expect(c.error, 'native_disconnect_failed');
    expect(c.phase, ConnectionPhase.failed);
    expect(c.remotePending, isTrue);
    expect(api.deletes, 1);
    expect(api.creates, 1);
  });

  test(
    'only a new live snapshot reopens after native completes teardown',
    () async {
      host
        ..up = true
        ..stateReason = 'native_disconnect_failed'
        ..desired = true;
      api.oldConnection = true;
      await c.refresh();
      expect(c.error, 'native_disconnect_failed');
      host.failRead = true;
      await c.refresh();
      expect(c.error, 'native_disconnect_failed');
      expect(api.deletes, 0);
      // The failed owner is gone; the recovery worker has a new valid owner.
      host
        ..failRead = false
        ..stateReason = 'verified';
      await c.refresh();
      expect(c.phase, ConnectionPhase.connected);
      expect(c.error, isNull);
      expect(c.hasLease, isTrue);
      expect(api.deletes, 0);
      expect(api.creates, 0);
    },
  );

  test(
    'Windows shared state-source adapter does not add Android checks',
    () async {
      final previousPlatform = debugIsWindowsOverride;
      debugIsWindowsOverride = true;
      addTearDown(() => debugIsWindowsOverride = previousPlatform);
      c.dispose();
      c = WindowConnectionController(
        api,
        host,
        pollInterval: const Duration(days: 1),
      )..selectedNode = node;
      await c.connect();
      expect(host.starts, 1);
      expect(host.snapshotReads, 1);
      expect(c.error, isNull);
    },
  );

  test('failed final stop keeps the lease and never reports OFF', () async {
    await c.connect();
    host.failAt = host.stops + 2;
    await c.disconnect();
    expect(c.error, 'native_disconnect_failed');
    expect(c.phase, ConnectionPhase.failed);
    expect(api.deletes, 0);
    expect(c.hasLease, isTrue);
    host.failAt = null;
    await c.disconnect();
    expect(c.phase, ConnectionPhase.disconnected);
    expect(c.hasLease, isFalse);
    expect(c.error, isNull);
  });

  test(
    'a failed old-lease stop cannot become server-only cleanup or a second admission',
    () async {
      await c.connect();
      host.failStop = true;
      await c.connect();
      expect(host.up, isTrue);
      expect(c.error, 'native_disconnect_failed');
      expect(api.deletes, 0);
      expect(api.creates, 1);
    },
  );

  testWidgets(
    'a reset in flight is exclusive; a failed stop never claims OFF',
    (tester) async {
      await stoppedByWatchdog();
      host
        ..holdStop = Completer<void>()
        ..up = true
        ..failStop = true;
      final reset = c.forceReset();
      final exclusive = c.disconnecting;
      host.holdStop!.complete();
      await reset;
      expect(exclusive, isTrue);
      expect(c.error, 'native_disconnect_failed');
      expect(c.hasLease, isTrue);
      await c.refresh();
      expect(api.deletes, 1);
      await render(tester);
      expect(find.text('Требуется действие'), findsOneWidget);
      expect(find.text('VPN на телефоне выключен'), findsNothing);
      expect(find.text('Повторить закрытие'), findsNothing);
      host.failStop = false;
      await c.disconnect();
      expect(host.up, isFalse);
      expect(c.error, isNull);
      expect(c.hasLease, isFalse);
      c.pausePolling();
    },
  );

  testWidgets(
    'watchdog stop while closing shows cancellable recovery and resumes once',
    (tester) async {
      await stoppedByWatchdog();
      await render(tester);
      expect(find.text('Восстановление связи'), findsOneWidget);
      expect(find.text('Отменить восстановление'), findsOneWidget);
      expect(find.text('Повторить закрытие'), findsNothing);
      expect(find.text('VPN на телефоне выключен'), findsNothing);
      await c.refresh();
      expect(c.hasLease, isFalse);
      expect(api.creates, 1);
      await tester.pump(const Duration(seconds: 2));
      await c.refresh();
      expect(c.phase, ConnectionPhase.connected);
      expect(api.creates, 2);
      expect(host.starts, 2);
      c.pausePolling();
    },
  );

  testWidgets(
    'new Android owner while old row pending is adopted, not revoked or replaced',
    (tester) async {
      await stoppedByWatchdog();
      final stops = host.stops;
      c.appForegroundChanged(false);
      host
        ..up = true
        ..reason = '';
      api
        ..oldConnection = true
        ..state = 'active';
      c.appForegroundChanged(true);
      await c.refresh();
      await c.refresh();
      await tester.pump(const Duration(seconds: 4));
      expect(host.stops, stops);
      expect(api.deletes, 1);
      expect(api.creates, 1);
      expect(c.phase, ConnectionPhase.connected);
      c.pausePolling();
    },
  );

  testWidgets(
    'pending close waits for native evidence and respects native stop',
    (tester) async {
      await stoppedByWatchdog();
      host.failRead = true;
      await c.refresh();
      expect(api.deletes, 1);
      expect(c.hasLease, isTrue);
      host
        ..failRead = false
        ..desired = false
        ..stopCategory = 'user_stop';
      await c.refresh();
      await tester.pump(const Duration(seconds: 5));
      expect(api.creates, 1);
      expect(c.hasLease, isFalse);
      expect(c.phase, ConnectionPhase.disconnected);
      c.pausePolling();
    },
  );

  testWidgets(
    'a native explicit stop is not a watchdog failure or reconnect request',
    (tester) async {
      await c.connect();
      await c.refresh();
      host
        ..desired = false
        ..up = false
        ..stopCategory = 'user_stop';
      await c.refresh();
      await tester.pump(const Duration(seconds: 4));
      expect(api.creates, 1);
      expect(host.starts, 1);
      expect(c.phase, ConnectionPhase.disconnected);
      expect(c.error, isNull);
      c.pausePolling();
    },
  );

  testWidgets(
    'a close ACK across background and foreground re-reads the owner before resuming',
    (tester) async {
      await stoppedByWatchdog();
      api.wait = Completer<void>();
      final closing = c.refresh();
      await api.deleting.future;
      c.appForegroundChanged(false);
      c.appForegroundChanged(true);
      api.wait!.complete();
      await closing;
      await c.refresh();
      await tester.pump(const Duration(seconds: 3));
      await c.refresh();
      expect(api.creates, 2);
      expect(host.up, isTrue);
      expect(c.phase, ConnectionPhase.connected);
      c.pausePolling();
    },
  );

  testWidgets('a manual stop during recovery cancels the queued retry', (
    tester,
  ) async {
    await stoppedByWatchdog();
    await c.refresh();
    await c.disconnect();
    await tester.pump(const Duration(seconds: 3));
    expect(api.creates, 1);
    expect(host.up, isFalse);
    expect(host.desired, isFalse);
    expect(c.phase, ConnectionPhase.disconnected);
    c.pausePolling();
  });

  testWidgets(
    'a first pending response across lifecycle change reconciles after closure',
    (tester) async {
      await c.connect();
      await c.refresh();
      host
        ..up = false
        ..reason = 'native_restart_failed';
      api
        ..pendingDeletes = 1
        ..wait = Completer<void>();
      final closing = c.refresh();
      await api.deleting.future;
      c.appForegroundChanged(false);
      c.appForegroundChanged(true);
      api.wait!.complete();
      await closing;
      expect(c.remotePending, isTrue);
      api.wait = null;
      await c.refresh();
      await c.refresh();
      await tester.pump(const Duration(seconds: 3));
      await c.refresh();
      expect(api.deletes, 2);
      expect(api.creates, 2);
      expect(c.phase, ConnectionPhase.connected);
      c.pausePolling();
    },
  );
}
