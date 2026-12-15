import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException;
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/api.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/native_tunnel.dart';
import 'package:vpn_client/platform_info.dart';
import 'package:vpn_client/recovery_budget.dart';
import 'package:vpn_client/region_picker.dart';
import 'package:vpn_client/settings_screen.dart';
import 'package:vpn_client/split_apps.dart';
import 'package:vpn_client/window_connection.dart';

import 'connection_test.dart' show FakeNative;

// TEST ONLY simulated API/native. No Android, node, DNS or egress evidence.
const node = '11111111-1111-4111-8111-111111111111';
const device = '22222222-2222-4222-8222-222222222222';
const connection = '33333333-3333-4333-8333-333333333333';
const runtime = '44444444-4444-4444-8444-444444444444';

class Native extends FakeNative implements WindowNative {
  int advances = 0;
  int remaining = 59000;
  int? traffic;
  int? received;
  bool seen = false;

  /// ADR-122: milliseconds since the phone's network changed (null = never).
  int? networkChange;

  /// The native step that failed (snapshot `failureStage`); null on older builds.
  String? failureStage;

  /// ADR-123: the time the controller gave the last started window, in milliseconds.
  int? windowMs;
  bool failPublicKey = false;
  @override
  Future<String> publicKey() async {
    if (failPublicKey) throw StateError('TEST ONLY native key failure');
    return super.publicKey();
  }

  @override
  Future<NativeSnapshot> snapshot() async => NativeSnapshot(
    up: up,
    network: network,
    handshakeAge: age,
    remainingMs: remaining,
    trafficBytes: traffic,
    receivedBytes: received,
    reason: reason,
    handshakeSeen: seen,
    networkChangeAgeMs: networkChange,
    failureStage: failureStage,
  );
  @override
  Future<void> connectWindow(
    String config,
    Map<String, dynamic> grant,
    int remainingMs,
  ) async {
    windowMs = remainingMs;
    await connect(config, remainingMs);
    // Real monotonic controller clock must advance before a later ACK can extend
    // its deadline. An instantaneous fake platform reply can share the same ms.
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  @override
  Future<void> advanceWindow(
    Map<String, dynamic> grant,
    int remainingMs,
  ) async {
    advances++;
  }
}

/// TEST ONLY native renewer host: records the hand-off, never renews anything itself.
class RenewingNative extends Native implements NativeRenewalHost {
  final handoffs = <Map<String, Object?>>[];
  bool renewing = false;
  int? reportedRenewLeadMs;

  /// ADR-117: the window the native fence holds (what ClientApplication.snapshot reports).
  String? heldConnection;
  int? heldGeneration;
  @override
  Future<bool> startNativeRenewal(Map<String, Object?> args) async {
    handoffs.add(args);
    renewing = true;
    return true;
  }

  @override
  Future<NativeSnapshot> snapshot() async => NativeSnapshot(
    up: up,
    network: network,
    handshakeAge: age,
    remainingMs: remaining,
    trafficBytes: traffic,
    receivedBytes: received,
    reason: reason,
    nativeRenewal: renewing && up,
    nativeRenewLeadMs: reportedRenewLeadMs,
    connectionId: up ? heldConnection : null,
    windowGeneration: up ? heldGeneration : null,
  );
}

/// TEST ONLY: a tunnel restored by the headless restore engine (ADR-121), which the UI can take
/// over. It renews from Dart there, so native renewal is off until the UI starts it.
class HandoverNative extends RenewingNative implements RestoreHandover {
  bool restoreActive = true;
  bool handoverWorks = true;
  int handovers = 0;
  @override
  Future<bool> adoptRestore() async {
    handovers++;
    if (!handoverWorks) return false;
    restoreActive = false;
    return up;
  }

  @override
  Future<NativeSnapshot> snapshot() async => NativeSnapshot(
    up: up,
    network: network,
    handshakeAge: age,
    remainingMs: remaining,
    reason: reason,
    nativeRenewal: renewing && up,
    connectionId: up ? heldConnection : null,
    windowGeneration: up ? heldGeneration : null,
    restoreActive: restoreActive,
  );
}

/// TEST ONLY: an engine whose channel has no native renewal (the headless restore engine before
/// ADR-117 answered notImplemented, which Flutter raises as MissingPluginException).
class NoRenewalChannelNative extends Native implements NativeRenewalHost {
  @override
  Future<bool> startNativeRenewal(Map<String, Object?> args) =>
      throw MissingPluginException('TEST ONLY no handler');
}

class WindowsApi implements TunnelApi {
  int generation = 1;
  String window = '55555555-5555-4555-8555-555555555555';
  String state = 'active';
  bool lostRenew = false;
  bool lostCreate = false;
  bool pending = false;
  bool tamper = false;
  bool denied = false;
  bool oldConnection = false;
  bool failDeletes = false;
  bool deleteNotFound = false;
  String meter = 'kernel-outer-ip.v1';
  int slot = 1;
  bool deviceBound = false;
  bool failRenewToken = false;

  /// ADR-119 TEST ONLY knobs: DELETE answers revoke_pending this many times before closing;
  /// with [freshCreates] every create starts a new active (or, for [pendingNodes], pending)
  /// generation-1 connection on the requested node.
  int pendingDeletes = 0;
  bool freshCreates = false;
  Set<String> pendingNodes = {};
  String nodeId = node;
  final deletedNodes = <String>[];
  final devicePlatforms = <Object?>[];
  String? invalidResponsePath;
  int creates = 0;
  int grantBudget = 1048576;
  int grantSeconds = 90;
  int deletes = 0;
  final budgets = <int>[];
  final renewKeys = <String>[];
  final createKeys = <String>[];
  final calls = <String>[];
  Completer<void>? renewalGate;
  late DateTime issued = DateTime.now().toUtc();
  Map<String, dynamic> view() => {
    'id': connection,
    'node_id': nodeId,
    'device_id': device,
    'slot_id': slot,
    'state': state,
    'meter': meter,
    'client_config': state == 'active' ? 'TEST ONLY PROFILE' : null,
    'window': {
      'contract_version': 3,
      'connection_id': connection,
      'window_id': window,
      'node_id': nodeId,
      'runtime_id': tamper ? node : runtime,
      'slot_id': slot,
      'generation': generation,
      'public_key': 'test-only-public-key',
      'issued_at': issued.toIso8601String(),
      'not_after': issued
          .add(Duration(seconds: grantSeconds))
          .toIso8601String(),
      'budget_bytes': grantBudget,
    },
  };
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    calls.add('$method $path');
    if (path == invalidResponsePath) {
      throw const ClientError('invalid_response');
    }
    if (path.endsWith('/quota') || path.contains('/quota/history')) return {};
    if (path.endsWith('/devices')) {
      devicePlatforms.add(body?['platform']);
      deviceBound = true;
      return {'id': device};
    }
    if (path.contains('/key-challenge/'))
      return {
        'id': device,
        'ephemeral_public_key': 'TEST ONLY',
        'transcript': 'TEST ONLY',
      };
    if (method == 'GET' && path == WindowConnectionController.root) {
      if (!deviceBound) throw const ClientError('session_device_mismatch');
      return {
        'items': oldConnection ? [view()] : <Map<String, dynamic>>[],
      };
    }
    if (method == 'DELETE') {
      deletes++;
      deletedNodes.add(nodeId);
      if (deleteNotFound) throw const ClientError('not_found');
      if (failDeletes) throw const ClientError('network_unavailable');
      if (pendingDeletes > 0) {
        pendingDeletes--;
        state = 'revoke_pending';
        return view();
      }
      state = 'closed';
      return view();
    }
    if (path.endsWith('/renew-token')) {
      if (failRenewToken) throw const ClientError('not_found');
      return {'renew_token': 'TEST-ONLY-renew-token-not-a-real-secret'};
    }
    if (path.endsWith('/renew')) {
      final request = body!;
      budgets.add(request['budget_bytes'] as int);
      renewKeys.add(request['idempotency_key'] as String);
      if (renewalGate != null) await renewalGate!.future;
      if (denied) throw const ClientError('insufficient_quota');
      if (generation == 1) {
        generation++;
        window = request['idempotency_key'] as String;
        issued = issued.add(const Duration(seconds: 1));
      }
      if (lostRenew) {
        lostRenew = false;
        throw const ClientError('network_unavailable');
      }
      state = pending ? 'pending' : 'active';
      return view();
    }
    if (method == 'POST' && path == WindowConnectionController.root) {
      creates++;
      final request = body!;
      budgets.add(request['budget_bytes'] as int);
      createKeys.add(request['idempotency_key'] as String);
      if (freshCreates) {
        nodeId = request['node_id'] as String;
        state = pendingNodes.contains(nodeId) ? 'pending' : 'active';
        generation = 1;
        issued = DateTime.now().toUtc();
      }
      if (lostCreate) {
        lostCreate = false;
        throw const ClientError('network_unavailable');
      }
      return view();
    }
    return view();
  }
}

void main() {
  late WindowsApi api;
  late Native native;
  late WindowConnectionController c;
  setUp(() {
    api = WindowsApi();
    native = Native()..age = 0;
    c = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
    );
    c.selectedNode = node;
  });
  tearDown(() => c.dispose());
  // The orbit backdrop animates forever, so pumpAndSettle would time out.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  Widget settingsHost() => MaterialApp(
    home: SettingsScreen(onTheme: () {}, controller: c),
  );

  WindowConnectionController heldController(_HeldList held) {
    final value = WindowConnectionController(
      held,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
    )..selectedNode = node;
    addTearDown(value.dispose);
    return value;
  }

  test(
    'ADR-154: a connect tap during a poll waits for it instead of being dropped',
    () async {
      final held = _HeldList(api);
      final ui = heldController(held);
      final poll = ui.refresh(); // reconcile, held at the connection list
      await Future<void>.delayed(Duration.zero);
      expect(held.holds, 1);
      final tap = ui.connect();
      await Future<void>.delayed(Duration.zero);
      expect(ui.busy, isTrue, reason: 'the tap is shown as an attempt at once');
      expect(api.creates, 0);
      held.held.complete();
      await poll;
      await tap;
      expect(api.creates, 1, reason: 'before, the tap was ignored');
      expect(ui.hasLease, isTrue);
    },
  );

  test(
    'ADR-154 (negative): a poll that leaves a revoke pending is not replaced by the tap',
    () async {
      api
        ..oldConnection = true
        ..failDeletes = true;
      final held = _HeldList(api);
      final ui = heldController(held);
      final poll = ui.refresh();
      await Future<void>.delayed(Duration.zero);
      final tap = ui.connect();
      held.held.complete();
      await poll;
      await tap;
      expect(ui.remotePending, isTrue);
      expect(api.creates, 0, reason: 'no second connection while one is held');
    },
  );
  testWidgets('routing row opens application rules directly while VPN is off', (
    tester,
  ) async {
    await tester.pumpWidget(settingsHost());
    expect(
      find.text('Выберите, какие приложения работают через VPN'),
      findsOneWidget,
    );
    await tester.tap(find.text('Маршрутизация'));
    await settle(tester);
    expect(find.byType(SplitAppsScreen), findsOneWidget);
    expect(find.text('Маршрутизация'), findsOneWidget);
    expect(find.text('Отключить VPN?'), findsNothing);
  });
  testWidgets(
    'routing opens directly while connected and keeps the tunnel up (ADR-187)',
    (tester) async {
      await tester.runAsync(() => c.connect());
      await tester.pumpWidget(settingsHost());
      expect(c.hasLease, isTrue);
      expect(
        find.text(
          'VPN включён: изменения применятся при следующем подключении',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Маршрутизация'));
      await settle(tester);
      expect(find.text('Отключить VPN?'), findsNothing);
      expect(find.byType(SplitAppsScreen), findsOneWidget);
      expect(native.up, isTrue);
    },
  );
  group('ADR-187 apply dialog after a split change while connected', () {
    // TEST ONLY platform channel for the split screen; no Android or Windows routing proof.
    const splitChannel = MethodChannel('project.vpn/tunnel.v1');
    var splitWrites = 0;
    setUp(() {
      splitWrites = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(splitChannel, (call) async {
            switch (call.method) {
              case 'apps':
                return [
                  {
                    'packageName': 'org.example.browser',
                    'label': 'Browser',
                    'icon': null,
                  },
                ];
              case 'splitRead':
                return <String>[];
              case 'splitModeRead':
              case 'splitLastModeRead':
                return 'exclude';
              case 'splitWrite':
                splitWrites++;
                return null;
            }
            return null;
          });
    });
    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(splitChannel, null),
    );

    Future<void> saveChangeWhileConnected(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      api.freshCreates = true;
      await tester.runAsync(() => c.connect());
      expect(c.hasLease, isTrue);
      await tester.pumpWidget(settingsHost());
      await tester.tap(find.text('Маршрутизация'));
      await settle(tester);
      await tester.ensureVisible(find.text('org.example.browser'));
      await tester.tap(find.text('org.example.browser'));
      await settle(tester);
      expect(splitWrites, 1);
      // Saving alone never touches the running tunnel.
      expect(find.text('Применить новые правила?'), findsNothing);
      await tester.pageBack();
      await settle(tester);
      expect(find.text('Применить новые правила?'), findsOneWidget);
      expect(find.text('Позже'), findsOneWidget);
      expect(find.text('Перезапустить'), findsOneWidget);
    }

    testWidgets('«Позже» keeps the running tunnel as it is', (tester) async {
      await saveChangeWhileConnected(tester);
      final stops = native.stops;
      await tester.tap(find.text('Позже'));
      await settle(tester);
      expect(find.text('Применить новые правила?'), findsNothing);
      expect(native.stops, stops);
      expect(native.up, isTrue);
      expect(c.hasLease, isTrue);
      expect(api.creates, 1);
      expect(api.deletes, 0);
    });

    testWidgets('«Перезапустить» restarts the tunnel on the same server', (
      tester,
    ) async {
      await saveChangeWhileConnected(tester);
      final stops = native.stops;
      final starts = native.starts;
      await tester.tap(find.text('Перезапустить'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Применить новые правила?'), findsNothing);
      expect(native.stops, greaterThan(stops));
      expect(native.starts, starts + 1);
      expect(native.up, isTrue);
      expect(api.deletes, 1);
      expect(api.creates, 2);
      expect(api.deletedNodes, [node]);
      expect(api.nodeId, node);
      expect(c.selectedNode, node);
      expect(c.hasLease, isTrue);
      expect(c.error, isNull);
    });

    testWidgets('no dialog when the change was made while VPN was off', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(settingsHost());
      await tester.tap(find.text('Маршрутизация'));
      await settle(tester);
      await tester.ensureVisible(find.text('org.example.browser'));
      await tester.tap(find.text('org.example.browser'));
      await settle(tester);
      expect(splitWrites, 1);
      await tester.pageBack();
      await settle(tester);
      expect(find.text('Применить новые правила?'), findsNothing);
      expect(api.creates, 0);
    });
  });
  group('ADR-097 native renewal', () {
    late RenewingNative renewing;
    WindowConnectionController controller({int seconds = 900}) {
      c.dispose();
      renewing = RenewingNative()..age = 0;
      return c = WindowConnectionController(
        api,
        renewing,
        pollInterval: const Duration(days: 1),
        windowSeconds: seconds,
        renewalOrigin: Uri.parse('https://api.example.invalid'),
      )..selectedNode = node;
    }

    test(
      'long windows hand a scoped token to native after connecting',
      () async {
        controller();
        await c.connect();
        expect(
          api.calls,
          contains(
            'POST ${WindowConnectionController.root}/$connection/renew-token',
          ),
        );
        final args = renewing.handoffs.single;
        expect(args['token'], 'TEST-ONLY-renew-token-not-a-real-secret');
        expect(args['origin'], 'https://api.example.invalid');
        expect(args['connection'], connection);
        expect(args['runtime'], runtime);
        expect(args['windowSeconds'], 900);
        expect(args['generation'], 1);
      },
    );

    test(
      'pool node grants (inner-IP meter, slot above 16) are accepted',
      () async {
        controller(seconds: 90);
        api.meter = 'kernel-inner-ip.v1';
        api.slot = 200;
        await c.connect();
        expect(c.hasLease, isTrue);
        expect(c.error, isNull);
      },
    );

    test('an unknown meter is still refused', () async {
      controller(seconds: 90);
      api.meter = 'kernel-unknown.v1';
      await c.connect();
      expect(c.hasLease, isFalse);
    });

    test('90 s windows and an old API keep Dart renewal', () async {
      controller(seconds: 90);
      await c.connect();
      expect(renewing.handoffs, isEmpty);
      controller();
      api.failRenewToken = true;
      api.state = 'active';
      await c.connect();
      expect(renewing.handoffs, isEmpty);
      expect(c.hasLease, isTrue);
    });

    test(
      'native-owned long window never displays a guessed Dart lead',
      () async {
        api.grantSeconds = 3600;
        controller(seconds: 3600);
        await c.connect();
        renewing.remaining = 3470000;
        await c.refresh();
        expect(c.hasLease, isTrue);
        expect(renewing.up, isTrue);
        expect(c.renewLeadMs, isNull);
        expect(api.renewKeys, isEmpty);
      },
    );

    test(
      'native-owned window takes its reported margin and falls back on hand-off',
      () async {
        api.grantSeconds = 3600;
        controller(seconds: 3600);
        await c.connect();
        renewing
          ..remaining = 3500000
          ..reportedRenewLeadMs = 600000;
        await c.refresh();
        expect(c.renewLeadMs, 600000);
        expect(api.renewKeys, isEmpty);

        renewing.reportedRenewLeadMs = 3480000;
        await c.refresh();
        expect(c.renewLeadMs, 3480000);
        expect(api.renewKeys, isEmpty);

        // Stop native ownership for this simulated snapshot. Remaining time
        // is above Dart's threshold; the UI switches to Dart's normal policy.
        renewing.renewing = false;
        await c.refresh();
        expect(c.renewLeadMs, 3480000);
        expect(api.renewKeys, isEmpty);
      },
    );

    test('while native renews, Dart only adopts its windows', () async {
      controller();
      await c.connect();
      // Native renewed twice while the app slept: generation 3 with native's own window ids.
      api.generation = 3;
      api.window = '66666666-6666-4666-8666-666666666666';
      renewing.remaining = 500000;
      await c.refresh();
      expect(api.renewKeys, isEmpty);
      expect(renewing.advances, 0);
      expect(c.error, isNull);
      expect(c.hasLease, isTrue);
      // A pending window during a native renewal is waited out, not treated as a failure.
      api.state = 'pending';
      await c.refresh();
      expect(c.error, isNull);
      expect(renewing.up, isTrue);
      api.state = 'active';
      await c.refresh();
      expect(c.error, isNull);
      expect(api.renewKeys, isEmpty);
    });
  });
  group('ADR-117 running tunnel after a UI restart', () {
    late RenewingNative renewing;
    WindowConnectionController reopened() {
      c.dispose();
      renewing = RenewingNative()
        ..age = 0
        ..up = true
        ..renewing = true
        ..heldConnection = connection
        ..heldGeneration = 1
        ..remaining = 500000;
      api.oldConnection = true;
      // A new UI engine: fresh controller, nothing selected yet.
      return c = WindowConnectionController(
        api,
        renewing,
        pollInterval: const Duration(days: 1),
        windowSeconds: 900,
        renewalOrigin: Uri.parse('https://api.example.invalid'),
      );
    }

    test('a reopened UI adopts the natively renewed tunnel', () async {
      reopened();
      await c.refresh();
      expect(renewing.stops, 0);
      expect(api.deletes, 0);
      expect(api.creates, 0);
      expect(c.hasLease, isTrue);
      expect(c.selectedNode, node);
      expect(c.error, isNull);
      expect(c.phase, ConnectionPhase.connected);
      // Later refreshes keep mirroring native, with no Dart renewal.
      await c.refresh();
      expect(c.error, isNull);
      expect(api.renewKeys, isEmpty);
    });

    test(
      'a connect tapped right after reopening keeps the running tunnel',
      () async {
        reopened()..selectedNode = node;
        await c.connect();
        expect(renewing.stops, 0);
        expect(api.creates, 0);
        expect(c.hasLease, isTrue);
      },
    );

    test('a native window that does not match the server is stopped', () async {
      reopened();
      renewing.heldConnection = '99999999-9999-4999-8999-999999999999';
      await c.refresh();
      expect(renewing.stops, greaterThanOrEqualTo(1));
      expect(api.deletes, 1);
      expect(c.hasLease, isFalse);
    });

    test('a server generation older than native is not adopted', () async {
      reopened();
      renewing.heldGeneration = 2;
      await c.refresh();
      expect(renewing.stops, greaterThanOrEqualTo(1));
      expect(c.hasLease, isFalse);
    });

    test(
      'without native renewal the old fail-closed reconcile stays',
      () async {
        reopened();
        renewing.renewing = false;
        await c.refresh();
        expect(renewing.stops, greaterThanOrEqualTo(1));
        expect(api.deletes, 1);
        expect(c.hasLease, isFalse);
      },
    );

    test(
      'an engine without native renewal still connects (restore path)',
      () async {
        c.dispose();
        final plain = NoRenewalChannelNative()..age = 0;
        c = WindowConnectionController(
          api,
          plain,
          pollInterval: const Duration(days: 1),
          windowSeconds: 900,
          renewalOrigin: Uri.parse('https://api.example.invalid'),
        )..selectedNode = node;
        await c.connect();
        expect(c.error, isNull);
        expect(c.hasLease, isTrue);
        expect(plain.up, isTrue);
      },
    );
  });

  group('ADR-121 hand-over of a restored tunnel to the UI', () {
    late HandoverNative restored;
    WindowConnectionController reopened() {
      c.dispose();
      restored = HandoverNative()
        ..age = 0
        ..up = true
        ..heldConnection = connection
        ..heldGeneration = 1
        ..remaining = 500000;
      api.oldConnection = true;
      return c = WindowConnectionController(
        api,
        restored,
        pollInterval: const Duration(days: 1),
        windowSeconds: 900,
        renewalOrigin: Uri.parse('https://api.example.invalid'),
      );
    }

    test(
      'the UI takes over the restored tunnel and starts native renewal',
      () async {
        reopened();
        await c.refresh();
        expect(restored.handovers, 1);
        expect(restored.stops, 0);
        expect(api.deletes, 0);
        expect(api.creates, 0);
        expect(restored.handoffs, hasLength(1));
        expect(restored.handoffs.single['connection'], connection);
        expect(c.hasLease, isTrue);
        expect(c.selectedNode, node);
        expect(c.error, isNull);
      },
    );

    test(
      'a renewal the restore engine finished during hand-over is applied',
      () async {
        reopened();
        // Native still holds generation 1 with little time left; the server already issued 2.
        restored.remaining = 30000;
        api.generation = 2;
        api.window = '66666666-6666-4666-8666-666666666666';
        await c.refresh();
        expect(restored.advances, 1);
        expect(restored.stops, 0);
        expect(c.hasLease, isTrue);
      },
    );

    test('a server two generations ahead is not taken over', () async {
      reopened();
      api.generation = 3;
      api.window = '66666666-6666-4666-8666-666666666666';
      await c.refresh();
      expect(restored.handovers, 0);
      expect(restored.stops, greaterThanOrEqualTo(1));
      expect(c.hasLease, isFalse);
    });

    test('a failed hand-over falls back to the fail-closed stop', () async {
      reopened();
      restored.handoverWorks = false;
      await c.refresh();
      expect(restored.handovers, 1);
      expect(restored.stops, greaterThanOrEqualTo(1));
      expect(api.deletes, 1);
      expect(c.hasLease, isFalse);
    });

    test(
      'a native window that does not match the server is never taken over',
      () async {
        reopened();
        restored.heldConnection = '99999999-9999-4999-8999-999999999999';
        await c.refresh();
        expect(restored.handovers, 0);
        expect(restored.stops, greaterThanOrEqualTo(1));
        expect(c.hasLease, isFalse);
      },
    );
  });

  group('ADR-123 device clock', () {
    test(
      'a clock a few seconds slow still connects (was invalid_response)',
      () async {
        api.issued = DateTime.now().toUtc().add(const Duration(seconds: 3));
        await c.connect();
        expect(c.error, isNull);
        expect(c.phase, isNot(ConnectionPhase.failed));
        // The deadline comes from the app's own timer: the full window minus 6 s.
        expect(native.windowMs, inInclusiveRange(80000, 84000));
      },
    );

    test(
      'a clock minutes fast does not shorten or expire the window',
      () async {
        api.issued = DateTime.now().toUtc().subtract(
          const Duration(minutes: 4),
        );
        await c.connect();
        expect(c.error, isNull);
        expect(native.windowMs, inInclusiveRange(80000, 84000));
      },
    );

    test(
      'a clock more than 5 minutes off stops with a clear message',
      () async {
        for (final offset in [
          const Duration(minutes: 6),
          const Duration(minutes: -6),
        ]) {
          api
            ..state = 'active'
            ..issued = DateTime.now().toUtc().add(offset);
          await c.connect();
          expect(c.error, 'device_clock_skew');
          expect(c.diagnosticStage, 'lease_validation');
          expect(c.phase, ConnectionPhase.failed);
          expect(
            messageFor('device_clock_skew'),
            contains('автоматическую установку'),
          );
          await c.disconnect();
        }
      },
    );
  });

  group('ADR-122 network switch', () {
    test('a handshake from before the network change is not proof', () {
      NativeSnapshot at(int handshakeAge, int? change) => NativeSnapshot(
        up: true,
        network: true,
        handshakeAge: handshakeAge,
        remainingMs: 59000,
        networkChangeAgeMs: change,
      );
      expect(at(10, null).confirmed, isTrue);
      expect(
        at(10, 5000).confirmed,
        isFalse,
      ); // handshake 10 s ago, switch 5 s ago
      expect(at(2, 5000).confirmed, isTrue); // new handshake after the switch
      expect(at(10, 20000).confirmed, isTrue);
      expect(at(10, 5000).recentNetworkChange, isTrue);
      expect(at(10, 60000).recentNetworkChange, isFalse);
    });

    test(
      'after a switch the status says restoring until a new handshake',
      () async {
        await c.connect();
        await c.refresh();
        expect(c.phase, ConnectionPhase.connected);
        // Wi-Fi -> mobile: the last handshake (30 s) happened on the old network.
        native.age = 30;
        native.received = 1000;
        native.networkChange = 5000;
        await c.refresh();
        expect(c.phase, ConnectionPhase.reconnecting);
        expect(c.detail, 'Сеть сменилась, восстанавливается связь');
        expect(c.error, isNull);
        // Inbound bytes alone do not prove the new path within the first minute.
        native.received = 5000;
        await c.refresh();
        expect(c.phase, ConnectionPhase.reconnecting);
        // A handshake on the new network confirms it again.
        native.age = 2;
        native.networkChange = 9000;
        await c.refresh();
        expect(c.phase, ConnectionPhase.connected);
        expect(c.detail, 'Свежий handshake подтверждён');
      },
    );
  });

  group('ADR-119 connect, reconnect and server switch', () {
    const other = '77777777-7777-4777-8777-777777777777';

    test(
      'reconnect starts once a still-closing connection has closed',
      () async {
        final auto = WindowConnectionController(
          api,
          native,
          pollInterval: const Duration(days: 1),
          renewBeforeMs: 1000,
          autoReconnectDelay: const Duration(milliseconds: 20),
        )..selectedNode = node;
        addTearDown(auto.dispose);
        await auto.connect();
        api.state = 'revoke_pending';
        api.pendingDeletes = 1;
        await auto.refresh();
        expect(auto.error, 'window_not_active');
        expect(auto.hasLease, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(api.creates, 1); // nothing can start while the old one closes
        api.freshCreates = true;
        await auto.refresh(); // the revoke completes here
        expect(auto.hasLease, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(api.creates, greaterThanOrEqualTo(2));
        expect(auto.hasLease, isTrue);
        await auto.disconnect();
      },
    );

    test('a user disconnect cancels a reconnect waiting for cleanup', () async {
      final auto = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 1000,
        autoReconnectDelay: const Duration(milliseconds: 20),
      )..selectedNode = node;
      addTearDown(auto.dispose);
      await auto.connect();
      api.state = 'revoke_pending';
      api.pendingDeletes = 1;
      await auto.refresh();
      await auto.disconnect();
      await auto.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(api.creates, 1);
    });

    test(
      'connect waits for the previous connection to finish closing',
      () async {
        final w = WindowConnectionController(
          api,
          native,
          pollInterval: const Duration(days: 1),
          renewBeforeMs: 90000,
          revokeWaitInterval: const Duration(milliseconds: 5),
        )..selectedNode = node;
        addTearDown(w.dispose);
        await w.connect();
        api.pendingDeletes = 3;
        await w.disconnect();
        expect(w.hasLease, isTrue);
        api.freshCreates = true;
        await w.connect();
        expect(w.error, isNull);
        expect(w.hasLease, isTrue);
        expect(api.creates, 2);
      },
    );

    test(
      'a revoke that never closes is reported, with no second connection',
      () async {
        final w = WindowConnectionController(
          api,
          native,
          pollInterval: const Duration(days: 1),
          renewBeforeMs: 90000,
          revokeWaitInterval: const Duration(milliseconds: 1),
          revokeWaitChecks: 3,
        )..selectedNode = node;
        addTearDown(w.dispose);
        await w.connect();
        api.pendingDeletes = 100;
        await w.disconnect();
        await w.connect();
        expect(w.error, 'revoke_unconfirmed');
        expect(api.creates, 1);
      },
    );

    test('switching servers while connected moves to the new server', () async {
      final w = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        revokeWaitInterval: const Duration(milliseconds: 5),
      );
      addTearDown(w.dispose);
      w.nodes = [
        NodeOption(node, 'A', 'r', 'available'),
        NodeOption(other, 'B', 'r', 'available'),
      ];
      api.freshCreates = true;
      w.selectedNode = node;
      await w.connect();
      // The old selection guard ignores a choice while connected.
      w.selectNode(other);
      expect(w.selectedNode, node);
      await w.switchNode(other);
      expect(w.selectedNode, other);
      expect(w.error, isNull);
      expect(w.hasLease, isTrue);
      expect(api.creates, 2);
      expect(api.deletedNodes, [node]);
    });

    test(
      'switching servers during a pending connect leaves no stale connection',
      () async {
        final w = WindowConnectionController(
          api,
          native,
          pollInterval: const Duration(milliseconds: 20),
          renewBeforeMs: 90000,
          revokeWaitInterval: const Duration(milliseconds: 5),
          autoReconnectDelay: null,
        );
        addTearDown(w.dispose);
        w.nodes = [
          NodeOption(node, 'A', 'r', 'available'),
          NodeOption(other, 'B', 'r', 'available'),
        ];
        api.freshCreates = true;
        api.pendingNodes = {node};
        w.selectedNode = node;
        final first = w.connect();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(w.busy, isTrue);
        expect(w.hasLease, isTrue); // pending connection on A
        await w.switchNode(other);
        await first;
        w.pausePolling();
        expect(w.selectedNode, other);
        expect(w.error, isNull);
        expect(w.hasLease, isTrue);
        expect(api.creates, 2);
        // A was revoked before B was created; nothing else was left behind.
        expect(api.deletedNodes, [node]);
        expect(native.up, isTrue);
      },
    );

    test('a second switch while one is running is ignored', () async {
      final w = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        revokeWaitInterval: const Duration(milliseconds: 5),
      );
      addTearDown(w.dispose);
      w.nodes = [
        NodeOption(node, 'A', 'r', 'available'),
        NodeOption(other, 'B', 'r', 'available'),
      ];
      api.freshCreates = true;
      w.selectedNode = node;
      await w.connect();
      final one = w.switchNode(other);
      final two = w.switchNode(node);
      await Future.wait([one, two]);
      expect(w.selectedNode, other);
      expect(api.creates, 2);
    });

    test(
      'a new connection the server did not activate has its own code and bounded retries',
      () async {
        final w = WindowConnectionController(
          api,
          native,
          pollInterval: const Duration(days: 1),
          renewBeforeMs: 90000,
          autoReconnectDelay: const Duration(milliseconds: 5),
        )..selectedNode = node;
        addTearDown(w.dispose);
        api.state = 'revoke_pending';
        await w.connect();
        expect(w.error, 'window_activation_refused');
        expect(w.diagnosticStage, 'lease_validation');
        await Future<void>.delayed(const Duration(milliseconds: 1000));
        expect(
          api.creates,
          1 + WindowConnectionController.maxActivationRetries,
        );
        await w.disconnect();
      },
    );

    test('each stop cause has its own accurate Russian text', () {
      expect(messageFor('window_not_active'), contains('подключается заново'));
      expect(messageFor('window_activation_refused'), contains('не включил'));
      expect(
        messageFor('window_generation_conflict'),
        isNot(contains('подключается заново')),
      );
    });
  });
  group('ADR-190 restartTunnel on the same server', () {
    const other = '77777777-7777-4777-8777-777777777777';

    test('restarts on the same node and keeps the stay-connected wish', () async {
      final intent = IntentNative()..age = 0;
      final w = WindowConnectionController(
        api,
        intent,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        revokeWaitInterval: const Duration(milliseconds: 5),
      )..selectedNode = node;
      addTearDown(w.dispose);
      api.freshCreates = true;
      await w.connect();
      expect(w.hasLease, isTrue);
      final starts = intent.starts;
      intent.order.clear();
      await w.restartTunnel();
      // disconnect(user: false): the engine is stopped, the native intent is not ended.
      expect(intent.intentEnds, 0);
      expect(intent.order, isNot(contains('endIntent')));
      expect(intent.order.first, 'disconnect');
      expect(intent.starts, starts + 1);
      expect(intent.up, isTrue);
      expect(api.deletedNodes, [node]);
      expect(api.creates, 2);
      expect(api.nodeId, node);
      expect(w.selectedNode, node);
      expect(w.hasLease, isTrue);
      expect(w.error, isNull);
      // Contrast: a user disconnect does end the wish.
      await w.disconnect();
      expect(intent.intentEnds, 1);
    });

    test('is a no-op without a lease', () async {
      await c.restartTunnel();
      expect(api.calls, isEmpty);
      expect(native.starts, 0);
      expect(native.stops, 0);
      expect(c.hasLease, isFalse);
    });

    test('is a no-op while a server switch is running', () async {
      final w = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        revokeWaitInterval: const Duration(milliseconds: 5),
      );
      addTearDown(w.dispose);
      w.nodes = [
        NodeOption(node, 'A', 'r', 'available'),
        NodeOption(other, 'B', 'r', 'available'),
      ];
      api.freshCreates = true;
      w.selectedNode = node;
      await w.connect();
      final switching = w.switchNode(other);
      await w.restartTunnel(); // returns at once: the switch holds the guard
      await switching;
      expect(w.selectedNode, other);
      expect(api.creates, 2, reason: 'only the switch created a connection');
      expect(api.deletedNodes, [node]);
      expect(w.hasLease, isTrue);
    });
  });
  group('ADR-189 server picker while connected', () {
    const other = '77777777-7777-4777-8777-777777777777';

    Widget pickerHost(WindowConnectionController controller) => MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => RegionPickerScreen(controller: controller),
            ),
          ),
          child: const Text('open TEST ONLY'),
        ),
      ),
    );

    testWidgets('another available server is tappable and switches to it', (
      tester,
    ) async {
      c.nodes = [
        NodeOption(node, 'A', 'r', 'available'),
        NodeOption(other, 'B', 'r', 'available'),
      ];
      api.freshCreates = true;
      await tester.runAsync(() => c.connect());
      expect(c.hasLease, isTrue);
      await tester.pumpWidget(pickerHost(c));
      await tester.tap(find.text('open TEST ONLY'));
      await settle(tester);
      expect(
        find.text('Выбор другого сервера переподключит VPN к нему.'),
        findsOneWidget,
      );
      await tester.tap(find.text('B · r'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Выберите сервер'), findsNothing);
      expect(c.selectedNode, other);
      expect(api.deletedNodes, [node]);
      expect(api.creates, 2);
      expect(api.nodeId, other);
      expect(c.hasLease, isTrue);
      expect(c.error, isNull);
    });

    testWidgets('a busy controller locks the list', (tester) async {
      final held = _HeldList(api);
      final ui = heldController(held);
      ui.nodes = [
        NodeOption(node, 'A', 'r', 'available'),
        NodeOption(other, 'B', 'r', 'available'),
      ];
      final tap = ui.connect(); // held at the reconcile: busy
      await tester.pump();
      expect(ui.busy, isTrue);
      await tester.pumpWidget(pickerHost(ui));
      await tester.tap(find.text('open TEST ONLY'));
      await settle(tester);
      expect(
        find.text('Дождитесь завершения подключения или отключения.'),
        findsOneWidget,
      );
      await tester.tap(find.text('B · r'), warnIfMissed: false);
      await settle(tester);
      expect(find.text('Выберите сервер'), findsOneWidget);
      expect(ui.selectedNode, node);
      held.held.complete();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tap;
      ui.pausePolling(); // the poll timer was created in the fake zone
      expect(ui.selectedNode, node);
      expect(api.deletedNodes, isEmpty);
    });
  });
  test('production window budget remains 1 MiB by default', () {
    expect(WindowConnectionController.budgetBytes, 1048576);
  });
  test(
    'native traffic can request early renewal without changing byte budget',
    () async {
      c.dispose();
      c = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 0,
      )..selectedNode = node;
      native.traffic = 0;
      await c.connect();
      native.traffic = 524287;
      await c.refresh();
      expect(api.renewKeys, isEmpty);
      expect(c.trafficRenewalRequested, false);
      native.traffic = 524288;
      await c.refresh();
      expect(api.renewKeys.length, 1);
      expect(c.trafficRenewalRequested, true);
      expect(api.budgets, [1048576, 1048576]);
      expect(native.advances, 1);
      await c.refresh();
      expect(api.renewKeys.length, 1);
    },
  );
  test(
    'advisory counter reset and absence do not request a guessed renewal',
    () async {
      c.dispose();
      c = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 0,
      )..selectedNode = node;
      native.traffic = 0;
      await c.connect();
      native.traffic = 400000;
      await c.refresh();
      native.traffic = null;
      await c.refresh();
      native.traffic = 2;
      await c.refresh();
      expect(api.renewKeys, isEmpty);
    },
  );
  test(
    'early traffic renewal reuses its idempotency key after response loss',
    () async {
      c.dispose();
      c = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 0,
      )..selectedNode = node;
      native.traffic = 0;
      await c.connect();
      api.lostRenew = true;
      native.traffic = 524288;
      await c.refresh();
      native.traffic = 700000;
      await c.refresh();
      expect(api.renewKeys.length, 2);
      expect(api.renewKeys.toSet().length, 1);
      expect(native.advances, 1);
    },
  );
  test(
    'ADR-150: the client accepts windows up to the server bound of 3600 s',
    () {
      expect(WindowConnectionController.maxWindowMs, 3600000);
    },
  );
  test(
    'invalid registration response identifies its bounded diagnostic stage',
    () async {
      api.invalidResponsePath = '/api/v1/devices';
      await c.connect();
      expect(c.error, 'invalid_response');
      expect(c.diagnosticStage, 'device_registration');
      expect(native.starts, 0);
    },
  );
  test(
    'native public-key failure is not reported as invalid API response',
    () async {
      native.failPublicKey = true;
      await c.refresh();
      expect(c.error, 'native_unavailable');
      expect(c.diagnosticStage, 'device_key_read');
      expect(api.calls.where((call) => call.contains('/devices')), isEmpty);
      expect(
        api.calls.where((call) => call.contains('/window-tunnels/')),
        isEmpty,
      );
    },
  );
  test('device registration sends the Android platform by default', () async {
    await c.connect();
    expect(api.devicePlatforms, ['android']);
  });
  test('Windows client registers its device as windows', () async {
    debugIsWindowsOverride = true;
    addTearDown(() => debugIsWindowsOverride = false);
    await c.connect();
    expect(api.devicePlatforms, ['windows']);
  });
  testWidgets('settings hide Android-only rows on Windows', (tester) async {
    debugIsWindowsOverride = true;
    addTearDown(() => debugIsWindowsOverride = false);
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(settingsHost());
    await settle(tester);
    expect(find.text('Приложения вне VPN'), findsOneWidget);
    expect(find.text('Работа в фоне'), findsNothing);
    expect(find.text('Системные настройки VPN'), findsNothing);
    expect(find.textContaining('Always-on не поддерживается'), findsOneWidget);
  });
  testWidgets('settings keep the Android rows on Android', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(settingsHost());
    await settle(tester);
    expect(find.text('Работа в фоне'), findsOneWidget);
    expect(find.text('Системные настройки VPN'), findsOneWidget);
  });
  test('active ACK starts native; confirmed handshake drives status', () async {
    await c.connect();
    expect(api.budgets, [WindowConnectionController.budgetBytes]);
    expect(native.starts, 1);
    await c.refresh();
    expect(api.budgets, [
      WindowConnectionController.budgetBytes,
      WindowConnectionController.budgetBytes,
    ]);
    expect(native.advances, 1);
    expect(c.phase, ConnectionPhase.connected);
    expect(c.trafficRenewalRequested, false);
  });
  test(
    'recent inbound tunnel progress confirms an established session',
    () async {
      await c.connect();
      await c.refresh(); // Establish the fresh-handshake barrier first.
      expect(c.phase, ConnectionPhase.connected);
      native.age = 181;
      native.received = 100;
      await c.refresh();
      expect(c.phase, ConnectionPhase.reconnecting);
      native.received = 101;
      await c.refresh();
      expect(c.phase, ConnectionPhase.connected);
      expect(c.detail, 'Входящий трафик через VPN подтверждён');
    },
  );
  test(
    'overdue first handshake asks the user to reconnect, advisory only',
    () async {
      final slow = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        handshakeHintAfter: Duration.zero,
      )..selectedNode = node;
      native.age = -1;
      await slow.connect();
      await slow.refresh();
      expect(slow.phase, ConnectionPhase.reconnecting);
      expect(slow.detail, contains('Нажмите «Отключить VPN»'));
      expect(native.starts, 1); // No automatic reconnect.
      slow.dispose();
    },
  );
  test(
    'ADR-133: a fresh handshake does not hide a stalled data path, and nothing reconnects',
    () async {
      final stalled = WindowConnectionController(
        api,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        dataPathFlowFor: Duration.zero, // fake time: silence counts at once
      )..selectedNode = node;
      addTearDown(stalled.dispose);
      await stalled.connect();
      final starts = native.starts;
      native.received = 100;
      native.traffic = 100;
      await stalled.refresh();
      expect(stalled.phase, ConnectionPhase.connected);
      // Outbound grows by well over 8 KiB, inbound stays at 100: the handshake is fresh but the
      // return path shows no progress.
      native.traffic = 20000;
      await stalled.refresh();
      expect(stalled.phase, ConnectionPhase.reconnecting);
      expect(stalled.detail, contains('Нет входящего трафика'));
      expect(stalled.error, isNull, reason: 'a stall is not an error');
      expect(
        native.starts,
        starts,
        reason: 'a stall never restarts the tunnel',
      );
      // Inbound bytes return: the status is confirmed again.
      native.received = 101;
      await stalled.refresh();
      expect(stalled.phase, ConnectionPhase.connected);
    },
  );
  test('outbound-only traffic does not confirm a stale handshake', () async {
    await c.connect();
    await c.refresh(); // Establish the fresh-handshake barrier first.
    native.age = 181;
    native.traffic = 100;
    await c.refresh();
    native.traffic = 200;
    await c.refresh();
    expect(c.phase, ConnectionPhase.reconnecting);
  });
  test(
    'pending renewal retains connected status on recent inbound progress',
    () async {
      await c.connect();
      await c.refresh();
      expect(c.phase, ConnectionPhase.connected);
      final advancesBeforePending = native.advances;
      api.pending = true;
      native.age = 181;
      native.received = 100;
      await c.refresh();
      expect(c.phase, ConnectionPhase.reconnecting);
      native.received = 101;
      await c.refresh();
      expect(c.phase, ConnectionPhase.connected);
      expect(c.detail, 'Входящий трафик через VPN подтверждён');
      expect(
        native.advances,
        advancesBeforePending,
      ); // Pending never extends the native lease.
    },
  );
  test('pending renewal cannot establish before a fresh handshake', () async {
    await c.connect();
    native.age = 181;
    native.received = 100;
    native.traffic = 0;
    await c.refresh();
    expect(c.phase, ConnectionPhase.reconnecting);
    final advancesBeforePending = native.advances;
    api.pending = true;
    native.received = 101;
    native.traffic = 600000;
    await c.refresh();
    expect(c.renewalPending, true);
    expect(c.phase, ConnectionPhase.reconnecting);
    expect(native.advances, advancesBeforePending);
  });
  test('inbound activity expires and a counter reset clears confirmation', () {
    final activity = InboundTrafficFreshness();
    expect(activity.observe(100, 1000), false);
    expect(activity.observe(101, 2000), true);
    expect(activity.observe(101, 62000), true);
    expect(activity.observe(101, 62001), false);
    expect(activity.observe(0, 63000), false);
    expect(activity.observe(1, 64000), true);
  });
  test(
    'fresh OTP session binds phone key before reconciling connections',
    () async {
      await c.refresh();
      expect(c.error, isNull);
      expect(c.phase, ConnectionPhase.disconnected);
      expect(
        api.calls.indexOf('POST /api/v1/devices'),
        lessThan(api.calls.indexOf('GET ${WindowConnectionController.root}')),
      );
    },
  );
  test(
    'new OTP family rebinds the existing phone key before reconciliation',
    () async {
      await c.refresh();
      api.deviceBound = false;
      c.onAuthenticatedSessionChanged();
      await c.refresh();
      expect(
        api.calls.where((call) => call == 'POST /api/v1/devices').length,
        2,
      );
      expect(
        api.calls
            .where((call) => call == 'GET ${WindowConnectionController.root}')
            .length,
        2,
      );
      expect(c.error, isNull);
    },
  );
  test(
    'lost renewal response retries same intent and extends only once',
    () async {
      await c.connect();
      api.lostRenew = true;
      await c.refresh();
      expect(native.advances, 0);
      await c.refresh();
      expect(api.renewKeys.toSet().length, 1);
      expect(native.advances, 1);
    },
  );
  test('pending renewal never extends native deadline', () async {
    await c.connect();
    api.pending = true;
    await c.refresh();
    expect(native.advances, 0);
    expect(native.up, true);
    api.pending = false;
    await c.refresh();
    expect(native.advances, 1);
  });
  test('disconnect racing renewal cannot revive VPN', () async {
    await c.connect();
    api.renewalGate = Completer<void>();
    final refresh = c.refresh();
    while (api.renewKeys.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    final stop = c.disconnect();
    api.renewalGate!.complete();
    await Future.wait([refresh, stop]);
    expect(native.up, false);
    expect(native.advances, 0);
    expect(c.hasLease, false);
  });
  test('wrong runtime closes VPN and revokes remote intent', () async {
    await c.connect();
    api.tamper = true;
    await c.refresh();
    expect(native.up, false);
    expect(api.deletes, 1);
  });
  test('quota rejection stops VPN instead of guessing new access', () async {
    await c.connect();
    api.denied = true;
    await c.refresh();
    expect(native.up, false);
    expect(api.deletes, 1);
  });
  test(
    'confirmed server close clears an earlier revoke-unconfirmed warning',
    () async {
      await c.connect();
      api.failDeletes = true;
      await c.disconnect();
      expect(c.remotePending, true);
      expect(c.error, 'revoke_unconfirmed');
      api.failDeletes = false;
      await c.refresh();
      expect(c.hasLease, false);
      expect(c.remotePending, false);
      expect(c.error, isNull);
    },
  );
  test('DELETE answering closed clears the local connection id', () async {
    await c.connect();
    await c.disconnect();
    expect(api.deletes, 1);
    expect(c.hasLease, false);
    expect(c.remotePending, false);
    expect(c.revokeErrorCode, isNull);
  });
  test(
    'DELETE answering 404 not_found clears the stale connection id',
    () async {
      await c.connect();
      api.deleteNotFound = true;
      await c.disconnect();
      expect(api.deletes, 1);
      expect(c.hasLease, false);
      expect(c.remotePending, false);
      expect(c.error, isNull);
      expect(c.revokeErrorCode, isNull);
    },
  );
  test(
    'DELETE network failure is recorded, keeps the id and polling continues',
    () async {
      await c.connect();
      api.failDeletes = true;
      await c.disconnect();
      expect(c.hasLease, true);
      expect(c.remotePending, true);
      expect(c.error, 'revoke_unconfirmed');
      expect(c.revokeErrorCode, 'network_unavailable');
      expect(c.diagnosticStage, 'revoke_delete');
      final before = api.deletes;
      await c.refresh();
      expect(api.deletes, greaterThan(before));
      api.failDeletes = false;
      await c.refresh();
      expect(c.hasLease, false);
      expect(c.revokeErrorCode, isNull);
      expect(c.error, isNull);
    },
  );
  test(
    'accepted close answering revoke_pending shows no warning and polls to closed (ADR-186)',
    () async {
      await c.connect();
      api.pendingDeletes = 1;
      await c.disconnect();
      // The server accepted the close (202 revoke_pending): not an error.
      expect(c.remotePending, true);
      expect(c.revokeErrorCode, isNull);
      expect(c.error, isNot('revoke_unconfirmed'));
      expect(c.error, isNull);
      // A later poll reaches closed and clears the pending close.
      await c.refresh();
      expect(c.hasLease, false);
      expect(c.remotePending, false);
      expect(c.error, isNull);
    },
  );
  test(
    'ambiguous create is reconciled with original idempotency key',
    () async {
      api.lostCreate = true;
      await c.connect();
      expect(api.creates, 2);
      expect(api.createKeys.toSet().length, 1);
      expect(native.starts, 0);
      expect(api.deletes, 1);
    },
  );
  test(
    'restart reconciliation closes old device connection before admission',
    () async {
      api.oldConnection = true;
      await c.refresh();
      expect(api.deletes, 1);
      expect(api.creates, 0);
      expect(native.starts, 0);
    },
  );
  test('permission denial never creates a remote connection', () async {
    native.allowed = false;
    await c.connect();
    expect(api.creates, 0);
    expect(c.error, 'permission_denied');
  });
  test('expired native deadline prevents any new renewal', () async {
    await c.connect();
    native.remaining = 0;
    await c.refresh();
    expect(api.renewKeys, isEmpty);
    expect(native.up, false);
    expect(api.deletes, 1);
  });
  test('a window that expired in the background reconnects by itself', () async {
    final auto = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
      autoReconnectDelay: const Duration(milliseconds: 20),
    )..selectedNode = node;
    addTearDown(auto.dispose);
    await auto.connect();
    native.remaining = 0;
    await auto.refresh();
    expect(auto.error, 'lease_expired');
    // Task 7: the fake never reported a handshake, and the export says so.
    expect(auto.diagnosticHandshake, 'not_seen');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // The fake API issues one window, so the second attempt fails later; what matters is that
    // the client tried again on its own.
    expect(api.creates, greaterThanOrEqualTo(2));
    await auto.disconnect();
  });
  test('a window the server stopped treating as active reconnects', () async {
    final auto = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 1000,
      autoReconnectDelay: const Duration(milliseconds: 20),
    )..selectedNode = node;
    addTearDown(auto.dispose);
    await auto.connect();
    api.state = 'revoke_pending';
    await auto.refresh();
    expect(auto.error, 'window_not_active');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(api.creates, greaterThanOrEqualTo(2));
    await auto.disconnect();
  });
  test(
    'an expiry after a confirmed handshake is exported as confirmed',
    () async {
      await c.connect();
      native.age = 1;
      await c.refresh();
      native.remaining = 0;
      await c.refresh();
      expect(c.error, 'lease_expired');
      expect(c.diagnosticHandshake, 'confirmed');
    },
  );
  test(
    'a handshake only the native side saw (app asleep) is exported as confirmed',
    () async {
      await c.connect();
      // Dart never saw a fresh handshake age; the VPN process remembers one.
      native.seen = true;
      native.remaining = 0;
      await c.refresh();
      expect(c.error, 'lease_expired');
      expect(c.diagnosticHandshake, 'confirmed');
    },
  );
  test('the native memory alone never changes the connection status', () async {
    await c.connect();
    await c.refresh();
    final before = (c.phase, c.detail, c.error);
    native.seen = true;
    await c.refresh();
    expect((c.phase, c.detail, c.error), before);
    expect(c.diagnosticHandshake, isNull);
  });
  test('user disconnect is never undone by auto reconnect', () async {
    final auto = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
      autoReconnectDelay: const Duration(milliseconds: 20),
    )..selectedNode = node;
    addTearDown(auto.dispose);
    await auto.connect();
    native.remaining = 0;
    await auto.refresh();
    await auto.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(native.up, false);
  });
  test(
    'ADR-140: automatic reconnect keeps retrying past the quick steps',
    () async {
      // Every create fails transiently. ADR-139 ended this in recovery_exhausted; ADR-140 keeps
      // retrying at the slow step while the user wants the VPN.
      final failing = _FailingCreates(api);
      final retrying = WindowConnectionController(
        failing,
        native,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        autoReconnectDelay: const Duration(milliseconds: 5),
      )..selectedNode = node;
      addTearDown(retrying.dispose);
      await retrying.connect();
      native.remaining = 0;
      await retrying.refresh();
      expect(retrying.error, 'lease_expired');
      failing.fail = true;
      // Five quick attempts (5, 12.5, 37.5, 75, 150 ms), then one every 150 ms.
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(
        failing.failedCreates,
        greaterThan(RecoveryBudget.defaultFastAttempts),
      );
      expect(retrying.phase, ConnectionPhase.failed);
      expect(retrying.error, isNot('recovery_exhausted'));
      final after = failing.failedCreates;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        failing.failedCreates,
        greaterThan(after),
        reason: 'still retrying',
      );
      // The cause clears: the next slow attempt reaches the API by itself, without a tap.
      final creates = api.creates;
      failing.fail = false;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(api.creates, greaterThan(creates));
      await retrying.disconnect();
    },
  );

  test('ADR-139: a user disconnect cancels the automatic attempts', () async {
    final failing = _FailingCreates(api);
    final retrying = WindowConnectionController(
      failing,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
      autoReconnectDelay: const Duration(milliseconds: 20),
    )..selectedNode = node;
    addTearDown(retrying.dispose);
    await retrying.connect();
    native.remaining = 0;
    await retrying.refresh();
    failing.fail = true;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await retrying.disconnect();
    final after = failing.failedCreates;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(failing.failedCreates, after);
  });
  test('lost VPN consent is reported and never reconnected', () async {
    final auto = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
      autoReconnectDelay: const Duration(milliseconds: 5),
    )..selectedNode = node;
    addTearDown(auto.dispose);
    await auto.connect();
    final creates = api.creates;
    native.up = false;
    native.reason = 'vpn_revoked';
    await auto.refresh();
    expect(auto.error, 'vpn_revoked');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(api.creates, creates);
  });
  test('a background native failure names its step, not unknown', () async {
    final w = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
    )..selectedNode = node;
    addTearDown(w.dispose);
    await w.connect();
    native.up = false;
    native.reason = 'native_restart_failed';
    native.failureStage = 'native_watchdog_restart';
    await w.refresh();
    expect(w.error, 'native_down');
    expect(w.diagnosticStage, 'native_watchdog_restart');
    // Nothing new happened since: the named step stays until the next step sets its own.
    await w.refresh();
    expect(w.error, 'native_down');
    expect(w.diagnosticStage, 'native_watchdog_restart');
  });

  test('a tunnel the phone dropped early reconnects by itself', () async {
    final auto = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(days: 1),
      renewBeforeMs: 90000,
      autoReconnectDelay: const Duration(milliseconds: 5),
    )..selectedNode = node;
    addTearDown(auto.dispose);
    await auto.connect();
    final creates = api.creates;
    native.up = false;
    native.reason = 'native_restart_failed';
    await auto.refresh();
    expect(auto.error, 'native_down');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(api.creates, greaterThan(creates));
    await auto.disconnect();
  });
  test('native down cannot be resurrected by fresh API metadata', () async {
    await c.connect();
    native.up = false;
    await c.refresh();
    // The phone stopped the VPN while the window still had time: not an expired window.
    expect(c.error, 'native_down');
    expect(native.advances, 0);
    expect(api.renewKeys, isEmpty);
    expect(api.deletes, 1);
  });

  // ADR-124: user intent is separate from engine stops.
  group('ADR-124 user intent', () {
    late IntentNative intent;
    late WindowConnectionController ui;
    setUp(() {
      intent = IntentNative()..age = 0;
      ui = WindowConnectionController(
        api,
        intent,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        autoReconnectDelay: const Duration(milliseconds: 5),
      )..selectedNode = node;
      addTearDown(ui.dispose);
    });

    test(
      'an explicit disconnect ends the native intent before stopping',
      () async {
        await ui.connect();
        expect(ui.phase, isNot(ConnectionPhase.failed));
        intent.order.clear();
        await ui.disconnect();
        expect(intent.intentEnds, 1);
        expect(intent.order.first, 'endIntent');
        expect(intent.order.skip(1), everyElement('disconnect'));
        expect(ui.phase, ConnectionPhase.disconnected);
      },
    );

    test('a server switch is not a user disconnect', () async {
      await ui.connect();
      api.freshCreates = true;
      ui.nodes = [
        NodeOption(node, 'TEST ONLY A', 'test', 'available'),
        NodeOption(otherNode, 'TEST ONLY B', 'test', 'available'),
      ];
      await ui.switchNode(otherNode);
      expect(intent.intentEnds, 0);
    });

    test('a reopened UI resumes when native still wants the VPN', () async {
      // The window ended while no UI engine was attached; the tunnel is gone but the user
      // never pressed Disconnect.
      intent.desired = true;
      intent.up = false;
      final creates = api.creates;
      await ui.refresh();
      expect(ui.phase, ConnectionPhase.reconnecting);
      expect(ui.detail, 'Восстанавливается подключение');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(api.creates, greaterThan(creates));
      expect(intent.intentEnds, 0);
    });

    test('a reopened UI stays off when the user had disconnected', () async {
      intent.desired = false;
      final creates = api.creates;
      await ui.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(api.creates, creates);
      expect(ui.phase, isNot(ConnectionPhase.reconnecting));
    });

    test('a disconnect during the resume delay cancels it for good', () async {
      intent.desired = true;
      final creates = api.creates;
      await ui.refresh();
      await ui.disconnect();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(api.creates, creates);
      expect(intent.intentEnds, 1);
    });

    test(
      'ADR-139: a budget native spent in the background is shown as the terminal state',
      () async {
        intent
          ..desired = false
          ..up = false
          ..stopCategory = 'recovery_exhausted';
        final creates = api.creates;
        await ui.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(ui.phase, ConnectionPhase.failed);
        expect(ui.error, 'recovery_exhausted');
        expect(api.creates, creates, reason: 'nothing reconnects by itself');
      },
    );

    test('ADR-139: the Always-on status reaches the UI', () async {
      intent.alwaysOn = 'off';
      await ui.refresh();
      expect(ui.alwaysOnStatus, 'off');
      expect(alwaysOnHint(ui.alwaysOnStatus), contains('Постоянная VPN'));
    });

    test('a manual connect that fails for good ends the intent', () async {
      intent.allowed = false; // VPN permission denied: needs the user
      await ui.connect();
      expect(ui.error, 'permission_denied');
      expect(intent.intentEnds, 1);
    });

    test('a recoverable stop keeps the intent and reconnects', () async {
      await ui.connect();
      intent.up = false;
      intent.reason = 'native_restart_failed';
      await ui.refresh();
      expect(ui.error, 'native_down');
      expect(intent.intentEnds, 0);
    });
  });

  // ADR-142: on Android a backgrounded UI controller leaves recovery to native.
  group('ADR-142 background recovery owner', () {
    WindowConnectionController android({bool gate = true, NativeTunnel? on}) {
      final value = WindowConnectionController(
        api,
        (on ?? native) as WindowNative,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        autoReconnectDelay: const Duration(milliseconds: 20),
        nativeOwnsBackgroundRecovery: gate,
      )..selectedNode = node;
      addTearDown(value.dispose);
      return value;
    }

    // ADR-144 supersedes the ADR-142 version of this test: in the background the UI no longer
    // records the failure and cleans up (stop + revoke); it leaves the tunnel to native and
    // re-syncs with native in the foreground, which then resumes the connection.
    test(
      'a backgrounded UI never stops, revokes or reconnects; the foreground does',
      () async {
        final intent = IntentNative()
          ..age = 0
          ..desired = true;
        final ui = android(on: intent);
        await ui.connect();
        final creates = api.creates;
        final deletes = api.deletes;
        final stops = intent.stops;
        ui.appForegroundChanged(false);
        intent.remaining = 0;
        await ui.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          api.creates,
          creates,
          reason: 'native owns recovery in the background',
        );
        expect(api.deletes, deletes, reason: 'no revoke from the background');
        expect(intent.stops, stops, reason: 'no stop from the background');
        // Meanwhile native stopped the expired tunnel; the user still wants the VPN.
        intent
          ..up = false
          ..remaining = 59000;
        ui.appForegroundChanged(true);
        await ui.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(api.creates, greaterThan(creates));
        await ui.disconnect();
      },
    );

    test(
      'Windows and the restore engine keep reconnecting in the background',
      () async {
        final ui = android(gate: false);
        await ui.connect();
        final creates = api.creates;
        ui.appForegroundChanged(false);
        native.remaining = 0;
        await ui.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(api.creates, greaterThan(creates));
        await ui.disconnect();
      },
    );

    test(
      'a restore engine that is still connecting is never disconnected',
      () async {
        final restoring = HandoverNative()
          ..age = 0
          ..up = false
          ..restoreActive = true;
        final ui = android(on: restoring);
        await ui.connect();
        expect(restoring.stops, 0, reason: 'the restore tunnel is not stopped');
        expect(api.creates, 0, reason: 'no competing connection');
        expect(ui.phase, ConnectionPhase.reconnecting);
        expect(ui.detail, 'Восстанавливается подключение');
        // The restore engine brought the tunnel up; the next poll adopts it.
        restoring
          ..up = true
          ..heldConnection = connection
          ..heldGeneration = 1
          ..remaining = 500000;
        api.oldConnection = true;
        await ui.refresh();
        expect(restoring.handovers, 1);
        expect(restoring.stops, 0);
        expect(api.creates, 0);
        expect(ui.hasLease, isTrue);
      },
    );

    test(
      'a restore that failed does not leave a stuck reconnecting state',
      () async {
        final restoring = HandoverNative()
          ..age = 0
          ..up = false
          ..restoreActive = true;
        final ui = android(on: restoring);
        await ui.connect();
        expect(ui.phase, ConnectionPhase.reconnecting);
        restoring.restoreActive =
            false; // bootstrapFailed; native no longer wants the VPN
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.disconnected);
        expect(api.creates, 0);
      },
    );
  });

  group('ADR-144 native connection state', () {
    late StateNative state;
    WindowConnectionController android({TunnelApi? on}) {
      final value = WindowConnectionController(
        on ?? api,
        state,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        autoReconnectDelay: const Duration(milliseconds: 20),
        nativeOwnsBackgroundRecovery: true,
      )..selectedNode = node;
      addTearDown(value.dispose);
      return value;
    }

    setUp(() {
      state = StateNative()
        ..age = 150
        ..restoreActive = false;
    });

    test(
      'an idle tunnel between rekeys shows «Подключено», not «Восстановление связи»',
      () async {
        // The old Dart rule (handshake at most 60 s old) showed «Восстановление связи» here.
        final ui = android();
        await ui.connect();
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.connected);
        expect(ui.detail, 'Туннель VPN активен');
        expect(ui.nativeState, 'connected');
      },
    );

    test(
      'native recovering reasons are shown as «Восстановление связи»',
      () async {
        final ui = android();
        await ui.connect();
        final stops = state.stops; // the connect's own pre-start cleanup
        state
          ..stateCode = 'recovering'
          ..reasonCode = 'network_changed';
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.reconnecting);
        expect(ui.detail, 'Сеть сменилась, восстанавливается связь');
        expect(
          state.stops,
          stops,
          reason: 'a recovering tunnel is native\'s job',
        );
      },
    );

    test(
      'ADR-148: a captive portal shows the sign-in hint and stops nothing',
      () async {
        final ui = android();
        await ui.connect();
        final stops = state.stops;
        state
          ..stateCode = 'recovering'
          ..reasonCode = 'captive_portal';
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.reconnecting);
        expect(ui.detail, contains('Войдите в сеть'));
        expect(ui.error, isNull);
        expect(state.stops, stops, reason: 'native waits for the sign-in');
      },
    );

    test(
      'ADR-148 (5.1): on Android the Dart data-path tracker is never consulted',
      () async {
        final ui = WindowConnectionController(
          api,
          state,
          pollInterval: const Duration(days: 1),
          renewBeforeMs: 90000,
          nativeOwnsBackgroundRecovery: true,
          dataPathFlowFor:
              Duration.zero, // fake time: silence would count at once
        )..selectedNode = node;
        addTearDown(ui.dispose);
        await ui.connect();
        state
          ..received = 100
          ..traffic = 100;
        await ui.refresh();
        // Outbound grows far past 8 KiB with no inbound: the Dart rule would say «stalled».
        state.traffic = 50000;
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.connected);
        expect(ui.detail, 'Туннель VPN активен');
      },
    );

    test('an unreachable API keeps a working tunnel «Подключено»', () async {
      final flaky = _FlakyGets(api);
      final ui = android(on: flaky);
      await ui.connect();
      final stops = state.stops;
      flaky.fail = true;
      await ui.refresh();
      expect(ui.phase, ConnectionPhase.connected);
      expect(ui.error, isNull);
      expect(ui.lastApiError, 'network_unavailable');
      // ADR-162: renewal is due at every poll here (90 s windows), so the failed poll is a failed
      // renewal and the status names the offline grace.
      expect(ui.offlineGrace, isTrue);
      expect(ui.detail, startsWith('Нет связи с сервером'));
      expect(state.stops, stops);
      flaky.fail = false;
      await ui.refresh();
      expect(ui.lastApiError, isNull);
      expect(ui.detail, 'Туннель VPN активен');
    });

    test('a pushed state event updates the status without a poll', () async {
      final ui = android();
      await ui.connect();
      await ui.refresh();
      expect(ui.phase, ConnectionPhase.connected);
      state.push(
        const NativeStateEvent(
          state: 'recovering',
          reason: 'waiting_for_network',
          up: true,
        ),
        connectionId: connection,
      );
      await Future<void>.delayed(Duration.zero);
      expect(ui.phase, ConnectionPhase.reconnecting);
      expect(ui.detail, 'Нет сети, VPN ждёт её возвращения');
    });

    test(
      'ADR-151: a poll shows native\'s state before its API round trip ends',
      () async {
        final held = _HeldGets(api);
        final ui = android(on: held);
        await ui.connect();
        state
          ..stateCode = 'recovering'
          ..reasonCode = 'network_changed';
        await ui.refresh();
        expect(ui.phase, ConnectionPhase.reconnecting);
        // The handshake arrived; the API is slow through the fresh tunnel.
        state
          ..stateCode = 'connected'
          ..reasonCode = 'verified';
        held.hold();
        final poll = ui.refresh();
        await Future<void>.delayed(Duration.zero);
        expect(ui.phase, ConnectionPhase.connected);
        expect(ui.detail, 'Туннель VPN активен');
        held.release();
        await poll;
        expect(ui.phase, ConnectionPhase.connected);
      },
    );

    test(
      'ADR-151: a pushed event is rendered while a poll is in flight',
      () async {
        final held = _HeldGets(api);
        final ui = android(on: held);
        await ui.connect();
        state
          ..stateCode = 'recovering'
          ..reasonCode = 'network_changed';
        held.hold();
        final poll = ui.refresh();
        await Future<void>.delayed(Duration.zero);
        expect(ui.phase, ConnectionPhase.reconnecting);
        state.push(
          const NativeStateEvent(
            state: 'connected',
            reason: 'verified',
            up: true,
          ),
          connectionId: connection,
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          ui.phase,
          ConnectionPhase.connected,
          reason: 'before, the event was dropped until the poll ended',
        );
        // Negative: an event for another connection is not rendered as ours.
        state.push(
          const NativeStateEvent(
            state: 'recovering',
            reason: 'handshake_stale',
            up: true,
          ),
          connectionId: '77777777-7777-4777-8777-777777777777',
        );
        await Future<void>.delayed(Duration.zero);
        expect(ui.phase, ConnectionPhase.connected);
        state
          ..stateCode = 'connected'
          ..reasonCode = 'verified';
        held.release();
        await poll;
        expect(ui.phase, ConnectionPhase.connected);
      },
    );

    test(
      'polling pauses in the background while native renews, and resumes',
      () async {
        final ui = android();
        await ui.connect();
        state.renewing = true;
        await ui.refresh();
        expect(ui.pollingActive, isTrue);
        ui.appForegroundChanged(false);
        expect(ui.pollingActive, isFalse);
        ui.appForegroundChanged(true);
        expect(ui.pollingActive, isTrue);
      },
    );

    test(
      'Dart keeps polling in the background while it renews the window itself',
      () async {
        final ui = android();
        await ui.connect();
        state.renewing = false;
        await ui.refresh();
        ui.appForegroundChanged(false);
        expect(ui.pollingActive, isTrue);
      },
    );

    test('a late list cannot stop the native replacement tunnel', () async {
      final held = _HeldList(api);
      final ui = android(on: held);
      state
        ..up = true
        ..heldConnection = connection
        ..heldGeneration = 1
        ..remaining = 60000;
      final stops = state.stops;
      final pending = ui.refresh();
      for (var tick = 0; held.holds == 0 && tick < 100; tick++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(held.holds, 1);
      state.heldConnection = '77777777-7777-4777-8777-777777777777';
      held.held.complete();
      await pending;
      expect(state.up, isTrue);
      expect(state.stops, stops);
      expect(api.deletes, 0);
      expect(ui.error, 'native_state_unknown');
    });

    test(
      'an old foreground poll cannot revoke after a background round trip',
      () async {
        final held = _HeldGets(api);
        final ui = android(on: held);
        await ui.connect();
        final stops = state.stops;
        held.hold();
        final pending = ui.refresh();
        await held.entered!.future.timeout(const Duration(seconds: 2));
        ui.appForegroundChanged(false);
        ui.appForegroundChanged(true);
        held.failure = const ClientError('window_not_active');
        held.release();
        await pending;
        expect(state.up, isTrue);
        expect(state.stops, stops);
        expect(api.deletes, 0);
      },
    );

    test('a rejected worker stop never revokes the observed lease', () async {
      final fence = _FencedStateNative()..restoreActive = false;
      state = fence;
      final held = _HeldGets(api);
      final ui = android(on: held);
      await ui.connect();
      final stops = fence.stops;
      fence.rejectStop = true;
      held.hold();
      final pending = ui.refresh();
      await held.entered!.future.timeout(const Duration(seconds: 2));
      held.failure = const ClientError('window_not_active');
      held.release();
      await pending;
      expect(fence.deniedStops, 1);
      expect(fence.up, isTrue);
      expect(fence.stops, stops);
      expect(api.deletes, 0);
      expect(ui.error, 'native_state_unknown');
    });

    test(
      'a tunnel native restored meanwhile is adopted, never stopped',
      () async {
        final ui = android();
        await ui.connect();
        final stops = state.stops;
        // Native replaced the connection while the UI was not looking.
        state
          ..heldConnection = '77777777-7777-4777-8777-777777777777'
          ..heldGeneration = 1;
        await ui.refresh();
        expect(state.stops, stops, reason: 'native\'s tunnel is not stopped');
        expect(ui.hasLease, isFalse, reason: 'the stale local view is dropped');
        expect(
          api.deletes,
          0,
          reason: 'nothing is revoked from the stale view',
        );
      },
    );

    test(
      'a restore in progress makes the UI wait instead of stopping it',
      () async {
        final ui = android();
        await ui.connect();
        final stops = state.stops;
        state
          ..up = false
          ..restoreActive = true;
        await ui.refresh();
        expect(state.stops, stops);
        expect(ui.phase, ConnectionPhase.reconnecting);
        expect(ui.detail, 'Восстанавливается подключение');
      },
    );

    test(
      'R3: a restore engine is ended on adoption even when native renews',
      () async {
        state
          ..up = true
          ..renewing = true
          ..restoreActive = true
          ..heldConnection = connection
          ..heldGeneration = 1
          ..remaining = 500000;
        api.oldConnection = true;
        final ui = android();
        await ui.refresh();
        expect(state.handovers, 1, reason: 'the engine is ended');
        expect(state.handoffs, isEmpty, reason: 'native keeps renewing');
        expect(state.stops, 0);
        expect(ui.hasLease, isTrue);
        expect(ui.phase, ConnectionPhase.connected);
      },
    );
  });

  group('ADR-191 the connection is not ended by recoverable answers', () {
    late _IntentStateNative state;
    late _CodeApi coded;
    WindowConnectionController android({
      Duration nativeRenewalRetry = const Duration(hours: 1),
    }) {
      final value = WindowConnectionController(
        coded,
        state,
        pollInterval: const Duration(days: 1),
        renewBeforeMs: 90000,
        autoReconnectDelay: const Duration(milliseconds: 20),
        nativeOwnsBackgroundRecovery: true,
        windowSeconds: 900,
        renewalOrigin: Uri.parse('https://api.example.invalid'),
        nativeRenewalRetry: nativeRenewalRetry,
      )..selectedNode = node;
      addTearDown(value.dispose);
      return value;
    }

    setUp(() {
      coded = _CodeApi(api);
      state = _IntentStateNative()
        ..age = 150
        ..restoreActive = false;
    });

    test(
      'reconcile: an accepted close (revoke_pending) is not an error and the VPN resumes',
      () async {
        state
          ..up = false
          ..wanted = true;
        api
          ..oldConnection = true
          ..pendingDeletes = 1;
        final ui = android();
        await ui.refresh();
        expect(
          ui.error,
          isNull,
          reason: 'before: revoke_unconfirmed at connection_reconcile',
        );
        expect(state.intentEnds, 0, reason: 'before, the wish was ended');
        expect(ui.remotePending, isTrue);
        expect(ui.phase, ConnectionPhase.reconnecting);
        expect(api.creates, 0, reason: 'no new lease while the old one closes');
        api.freshCreates = true;
        await ui.refresh(); // the node confirmed the close
        expect(ui.remotePending, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(api.creates, 1, reason: 'the wanted VPN resumes on its own');
        expect(ui.hasLease, isTrue);
        expect(state.intentEnds, 0);
      },
    );

    test(
      'reconcile: a running tunnel without native renewal is adopted, not stopped',
      () async {
        state
          ..up = true
          ..renewing = false
          ..heldConnection = connection
          ..heldGeneration = 1
          ..remaining = 500000;
        api.oldConnection = true;
        final ui = android();
        await ui.refresh();
        expect(
          state.stops,
          0,
          reason: 'before, the healthy tunnel was stopped',
        );
        expect(api.deletes, 0);
        expect(ui.hasLease, isTrue);
        expect(ui.error, isNull);
        expect(state.handoffs, hasLength(1), reason: 'renewal goes to native');
      },
    );

    test(
      'a 503 answer during a poll keeps the tunnel, the lease and the wish',
      () async {
        final ui = android();
        await ui.connect();
        final stops = state.stops;
        coded.getCode = 'storage_unavailable';
        await ui.refresh();
        expect(state.stops, stops, reason: 'before, the tunnel was stopped');
        expect(api.deletes, 0);
        expect(ui.hasLease, isTrue);
        expect(state.intentEnds, 0);
        expect(ui.lastApiError, 'storage_unavailable');
        coded.getCode = null;
        await ui.refresh();
        expect(ui.lastApiError, isNull);
        expect(ui.hasLease, isTrue);
      },
    );

    test(
      'window_not_renewable reconnects on a new lease instead of ending the wish',
      () async {
        final ui = android();
        api.failRenewToken =
            true; // Dart renews this window (no native renewal)
        await ui.connect();
        expect(api.creates, 1);
        coded.renewCode = 'window_not_renewable';
        api.freshCreates = true;
        await ui.refresh();
        expect(state.intentEnds, 0, reason: 'before, the wish was ended');
        coded.renewCode = null;
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(api.creates, 2, reason: 'a new lease replaces the old one');
        expect(ui.hasLease, isTrue);
      },
    );

    test(
      'a failed native renewal hand-off is retried by a later poll',
      () async {
        final ui = android(nativeRenewalRetry: Duration.zero);
        api.failRenewToken = true;
        await ui.connect();
        expect(state.handoffs, isEmpty);
        api.failRenewToken = false;
        await ui.refresh();
        expect(state.handoffs, hasLength(1), reason: 'before, never retried');
        await ui.refresh();
        expect(state.handoffs, hasLength(1), reason: 'native renews now');
      },
    );

    test('the hand-off retry is rate-limited', () async {
      final ui = android();
      api.failRenewToken = true;
      await ui.connect();
      api.failRenewToken = false;
      await ui.refresh();
      expect(state.handoffs, isEmpty);
    });
  });
}

/// TEST ONLY: ADR-144 native that also records ended user intents and reports the wish.
class _IntentStateNative extends StateNative implements UserIntentHost {
  int intentEnds = 0;
  bool wanted = false;
  @override
  Future<void> endUserIntent() async => intentEnds++;

  @override
  Future<NativeSnapshot> snapshot() async {
    final s = await super.snapshot();
    return NativeSnapshot(
      up: s.up,
      network: s.network,
      handshakeAge: s.handshakeAge,
      remainingMs: s.remainingMs,
      reason: s.reason,
      nativeRenewal: s.nativeRenewal,
      connectionId: s.connectionId,
      windowGeneration: s.windowGeneration,
      restoreActive: s.restoreActive,
      trafficBytes: s.trafficBytes,
      receivedBytes: s.receivedBytes,
      state: s.state,
      stateReason: s.stateReason,
      desiredConnected: wanted,
    );
  }
}

/// TEST ONLY: answers the connection GET or the renewal with a fixed API error code.
class _CodeApi implements TunnelApi {
  _CodeApi(this.inner);
  final WindowsApi inner;
  String? getCode;
  String? renewCode;
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) {
    if (getCode != null &&
        method == 'GET' &&
        path == '${WindowConnectionController.root}/$connection') {
      throw ClientError(getCode!);
    }
    if (renewCode != null && path.endsWith('/renew')) {
      throw ClientError(renewCode!);
    }
    return inner.call(method, path, body);
  }
}

/// TEST ONLY: native that reports the ADR-144 connection state and can push events.
class StateNative extends HandoverNative implements NativeStateSource {
  String stateCode = 'connected';
  String reasonCode = 'verified';
  final _events = StreamController<NativeStateEvent>.broadcast();

  void push(NativeStateEvent event, {String? connectionId}) {
    _events.add(
      NativeStateEvent(
        state: event.state,
        reason: event.reason,
        up: event.up,
        connectionId: connectionId,
      ),
    );
  }

  @override
  Stream<NativeStateEvent> stateEvents() => _events.stream;

  @override
  Future<NativeSnapshot> snapshot() async => NativeSnapshot(
    up: up,
    network: network,
    handshakeAge: age,
    remainingMs: remaining,
    reason: reason,
    nativeRenewal: renewing && up,
    connectionId: up ? heldConnection : null,
    windowGeneration: up ? heldGeneration : null,
    restoreActive: restoreActive,
    trafficBytes: traffic,
    receivedBytes: received,
    state: up ? stateCode : 'recovering',
    stateReason: up ? reasonCode : 'restoring',
  );
}

class _FencedStateNative extends StateNative implements ReconcileStopHost {
  bool rejectStop = false;
  int deniedStops = 0;

  @override
  Future<bool> stopIfSnapshot(NativeSnapshot expected) async {
    if (rejectStop) {
      deniedStops++;
      return false;
    }
    await disconnect();
    return true;
  }
}

/// TEST ONLY: fails the connection GET with a transient network error while [fail] is set.
class _FlakyGets implements TunnelApi {
  _FlakyGets(this.inner);
  final WindowsApi inner;
  bool fail = false;
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) {
    if (fail &&
        method == 'GET' &&
        path == '${WindowConnectionController.root}/$connection') {
      throw const ClientError('network_unavailable');
    }
    return inner.call(method, path, body);
  }
}

/// TEST ONLY: holds the reconcile's connection-list GET until [release] (ADR-154, slow poll).
class _HeldList implements TunnelApi {
  _HeldList(this.inner);
  final WindowsApi inner;
  final held = Completer<void>();
  int holds = 0;
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (method == 'GET' && path == WindowConnectionController.root) {
      holds++;
      await held.future;
    }
    return inner.call(method, path, body);
  }
}

/// TEST ONLY: holds the poll's connection GET until [release] (ADR-151, slow API).
class _HeldGets implements TunnelApi {
  _HeldGets(this.inner);
  final WindowsApi inner;
  Completer<void>? held;
  Completer<void>? entered;
  ClientError? failure;
  void hold() {
    held = Completer<void>();
    entered = Completer<void>();
  }

  void release() => held?.complete();
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    final gate = held;
    if (gate != null &&
        method == 'GET' &&
        path == '${WindowConnectionController.root}/$connection') {
      if (entered?.isCompleted == false) entered!.complete();
      await gate.future;
      if (failure != null) throw failure!;
    }
    return inner.call(method, path, body);
  }
}

/// TEST ONLY native with the ADR-124 intent channel; records calls, holds no state.
class IntentNative extends Native implements UserIntentHost {
  bool desired = false;
  String? stopCategory;
  String? alwaysOn;
  int intentEnds = 0;
  final order = <String>[];
  @override
  Future<void> endUserIntent() async {
    intentEnds++;
    desired = false;
    order.add('endIntent');
  }

  @override
  Future<void> disconnect() async {
    order.add('disconnect');
    await super.disconnect();
  }

  @override
  Future<NativeSnapshot> snapshot() async {
    final base = await super.snapshot();
    return NativeSnapshot(
      up: base.up,
      network: base.network,
      handshakeAge: base.handshakeAge,
      remainingMs: base.remainingMs,
      reason: base.reason,
      desiredConnected: desired,
      stopCategory: stopCategory,
      alwaysOn: alwaysOn,
    );
  }
}

const otherNode = '66666666-6666-4666-8666-666666666666';

/// TEST ONLY: delegates to [WindowsApi] but can fail every connection create transiently.
class _FailingCreates implements TunnelApi {
  _FailingCreates(this.inner);
  final WindowsApi inner;
  bool fail = false;
  int failedCreates = 0;
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) {
    if (fail && method == 'POST' && path == WindowConnectionController.root) {
      failedCreates++;
      throw const ClientError('window_node_unavailable');
    }
    return inner.call(method, path, body);
  }
}
