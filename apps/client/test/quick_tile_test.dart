// TEST ONLY. Real MethodChannel and window controller, simulated platform and API.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/always_on_recovery.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/primary_action.dart';
import 'package:vpn_client/quick_tile.dart';
import 'package:vpn_client/window_connection.dart';

import 'initial_connect_test.dart' show ConsentNative;
import 'window_connection_test.dart' show WindowsApi, connection, node;

// TEST ONLY: hold the precise GET after a simulated 202 response.
class _ShortcutApi extends WindowsApi {
  Completer<Map<String, dynamic>>? read;
  int checks = 0;
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (method == 'GET' &&
        path == '${WindowConnectionController.root}/$connection') {
      checks++;
      if (read != null) return read!.future;
    }
    return super.call(method, path, body);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('project.vpn/quick-tile.v1');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _ShortcutApi api;
  late ConsentNative native;
  late WindowConnectionController controller;
  late QuickTileBridge bridge;
  String? pending;
  var signedIn = true;

  setUp(() {
    api = _ShortcutApi();
    native = ConsentNative(api)..age = 0;
    controller =
        WindowConnectionController(
            api,
            native,
            pollInterval: const Duration(days: 1),
            nativeOwnsBackgroundRecovery: true,
          )
          ..nodes = [NodeOption(node, 'TEST ONLY', 'test', 'available')]
          ..selectNode(node);
    pending = null;
    signedIn = true;
    bridge = QuickTileBridge(() => signedIn ? controller : null)..attach();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'take') throw MissingPluginException();
      final result = pending;
      pending = null;
      return result;
    });
    PrimaryActionGate.shared.reset();
  });
  tearDown(() {
    bridge.dispose();
    controller.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    PrimaryActionGate.shared.reset();
  });

  Future<bool> tap() async {
    final response = Completer<ByteData?>();
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('pending')),
      response.complete,
    );
    return channel.codec.decodeEnvelope((await response.future)!) as bool;
  }

  Future<Object?> invoke(
    MethodChannel target,
    String method, [
    int? stamp,
  ]) async {
    final response = Completer<ByteData?>();
    await messenger.handlePlatformMessage(
      target.name,
      target.codec.encodeMethodCall(MethodCall(method, stamp)),
      response.complete,
    );
    return target.codec.decodeEnvelope((await response.future)!);
  }

  Future<Object?> dispatch(String action, int stamp) {
    PrimaryActionGate.shared.reset(); // TEST ONLY: separate deliberate taps.
    pending = action;
    return invoke(channel, 'dispatch', stamp);
  }

  Future<void> warmStop(WidgetTester tester) async {
    api.freshCreates = true;
    expect(await dispatch('connect', 1), 'accepted');
    await tester.pump(const Duration(milliseconds: 50));
    expect(native.up, isTrue);
    controller.appForegroundChanged(false);
    api.pendingDeletes = 1;
    expect(await dispatch('disconnect', 2), 'accepted');
    await tester.pump();
    native.stopCategory = 'user_stop';
    expect(native.up, isFalse);
    expect(controller.remotePending, isTrue);
    expect(api.deletes, 1);
    api.state = 'closed'; // Fake node acknowledged the DELETE.
    await tester.pump(const Duration(seconds: 12));
    expect(native.starts, 1); // No restart requested or scheduled by STOP.
    expect(api.creates, 1);
  }

  testWidgets(
    'ADR-222: paused STOP 202 then explicit START confirms only that row',
    (tester) async {
      await warmStop(tester);
      final stops = native.order.where((e) => e == 'disconnect').length;
      expect(await dispatch('connect', 3), 'accepted');
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.checks, 1);
      expect(native.up, isTrue);
      expect(native.starts, 2);
      expect(api.creates, 2);
      expect(api.deletes, 1);
      expect(
        api.calls.where((c) => c == 'GET ${WindowConnectionController.root}'),
        hasLength(1),
      );
      expect(native.order.where((e) => e == 'disconnect'), hasLength(stops));
      controller.pausePolling();
    },
  );

  testWidgets(
    'ADR-222: pending, wrong owner, or failed check keeps the hold; fresh tap can retry',
    (tester) async {
      await warmStop(tester);
      api.state = 'revoke_pending';
      expect(await dispatch('connect', 3), 'close_wait');
      expect(controller.remotePending, isTrue);
      expect(native.starts, 1);
      expect(api.deletes, 1);
      api.state = 'active';
      expect(await dispatch('connect', 31), 'close');
      api.state = 'closed';
      api.read = Completer()..complete({...api.view(), 'device_id': node});
      expect(await dispatch('connect', 4), 'close');
      api.read = Completer()..complete({...api.view(), 'id': node});
      expect(await dispatch('connect', 5), 'close');
      api.read = null;
      api.invalidResponsePath =
          '${WindowConnectionController.root}/$connection';
      expect(await dispatch('connect', 6), 'close');
      expect(controller.remotePending, isTrue);
      expect(api.deletes, 1);
      expect(api.creates, 1);
      api.invalidResponsePath = null;
      expect(await dispatch('connect', 7), 'accepted');
      await tester.pump(const Duration(milliseconds: 50));
      expect(native.starts, 2);
      controller.pausePolling();
    },
  );

  testWidgets(
    'ADR-222: timeout cannot queue a late start; a fresh tap can retry',
    (tester) async {
      await warmStop(tester);
      final delayed = api.read = Completer<Map<String, dynamic>>();
      final first = dispatch('connect', 3);
      await tester.pump();
      expect(api.checks, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(await first, 'close');
      delayed.complete(api.view());
      await tester.pump();
      expect(controller.remotePending, isTrue);
      expect(api.creates, 1);
      expect(native.up, isFalse);
      api.read = null;
      expect(await dispatch('connect', 5), 'accepted');
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.creates, 2);
      controller.pausePolling();
    },
  );

  testWidgets(
    'ADR-222: overlapping addressed wakes cannot apply the old response to another tap',
    (tester) async {
      await warmStop(tester);
      final delayed = api.read = Completer<Map<String, dynamic>>();
      final first = dispatch('connect', 3);
      await tester.pump();
      expect(await dispatch('connect', 4), 'ignore');
      expect(api.checks, 1);
      delayed.complete(api.view());
      await tester.pump();
      expect(
        await first,
        'ignore',
      ); // The second wake replaced the native ticket.
      expect(controller.remotePending, isTrue);
      expect(api.creates, 1);
      controller.pausePolling();
    },
  );

  testWidgets(
    'ADR-222: changed native owner or expired tap never authorizes START',
    (tester) async {
      await warmStop(tester);
      native.desired = true;
      expect(await dispatch('connect', 3), 'ignore');
      native.desired = false;
      native.up = true;
      expect(await dispatch('connect', 4), 'ignore');
      expect(controller.remotePending, isTrue);
      native.up = false;
      final delayed = api.read = Completer<Map<String, dynamic>>();
      final start = dispatch('connect', 5);
      await tester.pump();
      pending = null; // TEST ONLY Android expired/relocked before take.
      delayed.complete(api.view());
      await tester.pump();
      expect(await start, 'ignore');
      expect(controller.remotePending, isTrue);
      expect(api.creates, 1);
      expect(api.deletes, 1);
      controller.pausePolling();
    },
  );

  testWidgets('ADR-222: failed DELETE cannot silently become a new grant', (
    tester,
  ) async {
    expect(await dispatch('connect', 1), 'accepted');
    await tester.pump(const Duration(milliseconds: 50));
    controller.appForegroundChanged(false);
    api.failDeletes = true;
    expect(await dispatch('disconnect', 2), 'accepted');
    await tester.pump();
    expect(await dispatch('connect', 3), 'close');
    expect(api.checks, 0);
    expect(api.creates, 1);
    expect(controller.remotePending, isTrue);
    controller.pausePolling();
  });

  testWidgets('ADR-222: a session change drops a late closed response', (
    tester,
  ) async {
    await warmStop(tester);
    final delayed = api.read = Completer<Map<String, dynamic>>();
    final start = dispatch('connect', 3);
    await tester.pump();
    controller.onAuthenticatedSessionChanged();
    delayed.complete(api.view());
    await tester.pump();
    expect(await start, 'ignore');
    expect(controller.remotePending, isTrue);
    expect(api.creates, 1);
    controller.pausePolling();
  });

  testWidgets('ADR-222: another stop invalidates an in-flight check', (
    tester,
  ) async {
    await warmStop(tester);
    final delayed = api.read = Completer<Map<String, dynamic>>();
    final start = dispatch('connect', 3);
    await tester.pump();
    await controller.disconnect();
    delayed.complete(api.view());
    await tester.pump();
    expect(await start, 'ignore');
    expect(api.creates, 1);
    expect(native.up, isFalse);
    controller.pausePolling();
  });

  testWidgets(
    'ADR-222: a non-user close is never eligible for shortcut settlement',
    (tester) async {
      expect(await dispatch('connect', 1), 'accepted');
      await tester.pump(const Duration(milliseconds: 50));
      controller.appForegroundChanged(false);
      api.pendingDeletes = 1;
      await controller.disconnect(user: false);
      api.state = 'closed';
      expect(await dispatch('connect', 2), 'close');
      expect(api.checks, 0);
      expect(api.creates, 1);
      controller.pausePolling();
    },
  );

  testWidgets(
    'addressed dispatch consumes only the tapped request on a paused UI',
    (tester) async {
      controller.appForegroundChanged(false);
      pending = 'connect';
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'take');
        if (call.arguments != 42) return null;
        final request = pending;
        pending = null;
        return request;
      });
      expect(await invoke(channel, 'dispatch', 41), 'ignore');
      expect(await invoke(channel, 'dispatch', 42), 'accepted');
      await tester.pump();
      expect(await invoke(channel, 'dispatch', 42), 'ignore');
      expect(api.creates, 1);
      expect(native.starts, 1);
      await tester.pump(const Duration(milliseconds: 50));
      controller.pausePolling();
    },
  );

  testWidgets(
    'only actionable UI failures request the app, stale taps do not',
    (tester) async {
      signedIn = false;
      pending = 'connect';
      expect(await invoke(channel, 'dispatch', 1), 'auth');
      expect(await invoke(channel, 'dispatch', 1), 'ignore');
      signedIn = true;
      controller.selectNode(null);
      pending = 'connect';
      expect(await invoke(channel, 'dispatch', 2), 'server');
      controller.selectNode(node);
      controller.error = 'insufficient_quota';
      pending = 'connect';
      expect(await invoke(channel, 'dispatch', 3), 'quota');
      expect(api.creates, 0);
      expect(native.starts, 0);
    },
  );

  testWidgets(
    'private owner stop disconnects first and settles a pending DELETE before exit',
    (tester) async {
      const owner = MethodChannel('project.vpn/tunnel.v1');
      pending = 'connect';
      expect(await invoke(channel, 'dispatch', 1), 'accepted');
      await tester.pump(const Duration(milliseconds: 50));
      expect(native.up, isTrue);
      api.pendingDeletes = 1;
      Future<bool>? closing;
      registerRecoveryWake(
        owner,
        controller.refresh,
        stop: () => closing ??= closeRecoveryOwner(controller),
      );
      try {
        final stop = invoke(owner, 'userStop');
        await tester.pump();
        expect(native.up, isFalse);
        expect(api.deletes, 1);
        expect(controller.remotePending, isTrue);
        final duplicate = invoke(owner, 'userStop');
        await tester.pump(const Duration(seconds: 1));
        expect(await stop, true);
        expect(await duplicate, true);
        expect(api.deletes, 2);
        expect(api.creates, 1);
        expect(controller.hasLease, isFalse);
        expect(native.starts, 1);
      } finally {
        owner.setMethodCallHandler(null);
        controller.pausePolling();
      }
    },
  );

  testWidgets('a tile tap asks consent, connects once, stops and revokes', (
    tester,
  ) async {
    controller.appForegroundChanged(false);
    pending = 'connect';
    expect(await tap(), isTrue);
    await tester.pump();
    expect(native.apiCallsAtConsent, [0]);
    expect(native.starts, 1);
    expect(native.up, isTrue);
    expect(await tap(), isFalse); // no unconsumed action
    PrimaryActionGate.shared.reset();
    pending = 'connect';
    expect(await tap(), isFalse); // stale connect cannot become disconnect
    expect(native.up, isTrue);
    native.order.clear();
    pending = 'disconnect';
    expect(await tap(), isTrue);
    await tester.pump();
    expect(native.up, isFalse);
    expect(native.order.take(2), ['endIntent', 'disconnect']);
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      controller.disconnecting,
      isFalse,
      reason: '${native.order}, ${api.calls}',
    );
    expect(api.deletedNodes, [node]);
  });

  testWidgets('denied permission issues no lease and never starts', (
    tester,
  ) async {
    native.allowed = false;
    pending = 'connect';
    expect(await bridge.take(), isTrue);
    await tester.pump();
    expect(native.starts, 0);
    expect(api.creates, 0);
    expect(controller.error, 'permission_denied');
  });

  testWidgets(
    'an unresponsive tile cannot block or later start a restored session',
    (tester) async {
      final stalled = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (_) => stalled.future);
      final taking = bridge.take();
      await tester.pump(const Duration(seconds: 1));
      expect(await taking, isFalse);
      stalled.complete('connect');
      await tester.pump();
      expect(native.starts, 0);
      expect(api.calls, isEmpty);
    },
  );

  testWidgets(
    'no sign-in, missing server, quota or unknown action fail closed',
    (tester) async {
      signedIn = false;
      pending = 'connect';
      expect(await tap(), isFalse);
      signedIn = true;
      expect(await bridge.take(), isFalse);
      controller.selectNode(null);
      pending = 'connect';
      expect(await tap(), isFalse);
      controller.selectNode(node);
      controller.error = 'insufficient_quota';
      pending = 'connect';
      expect(await tap(), isFalse);
      pending = 'toggle';
      expect(await tap(), isFalse);
      expect(native.starts, 0);
      expect(native.intentEnds, 0);
      expect(api.calls, isEmpty);
    },
  );

  testWidgets('cold stop ends native intent even before controller adoption', (
    tester,
  ) async {
    native.desired = true;
    native.up = true;
    pending = 'disconnect';
    expect(await bridge.take(), isTrue);
    await tester.pump();
    expect(native.desired, isFalse);
    expect(native.up, isFalse);
    expect(native.starts, 0);
  });
}
