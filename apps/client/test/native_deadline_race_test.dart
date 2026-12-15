import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/api.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/native_tunnel.dart';
import 'package:vpn_client/window_connection.dart';

import 'window_connection_test.dart'
    show StateNative, WindowsApi, connection, node;

// TEST ONLY. Coordinate two independent fake responders; no device or real API.
class _Monitor extends WindowsApi {
  Future<void> Function()? onRead;
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (method == 'GET' &&
        path == '${WindowConnectionController.root}/$connection') {
      final race = onRead;
      onRead = null;
      if (race != null) await race();
    }
    return super.call(method, path, body);
  }
}

class _Android extends StateNative {
  Future<void> Function()? onSnapshot;
  @override
  Future<NativeSnapshot> snapshot() async {
    final hook = onSnapshot;
    onSnapshot = null;
    if (hook != null) await hook();
    return super.snapshot();
  }
}

void main() {
  late _Monitor api;
  late _Android native;
  late WindowConnectionController ui;
  late int stops;
  const oldRemaining = 100;
  const nextWindow = '66666666-6666-4666-8666-666666666666';

  setUp(() async {
    api = _Monitor()..grantSeconds = 900;
    native = _Android()
      ..age = 0
      ..restoreActive = false;
    ui = WindowConnectionController(
      api,
      native,
      windowSeconds: 900,
      autoReconnectDelay: null,
      pollInterval: const Duration(days: 1),
      nativeOwnsBackgroundRecovery: true,
      renewalOrigin: Uri.parse('https://api.example.invalid'),
    )..selectedNode = node;
    addTearDown(ui.dispose);
    await ui.connect();
    expect(native.renewing, isTrue);
    stops = native.stops;
    native
      ..heldConnection = connection
      ..heldGeneration = 1
      ..remaining = oldRemaining;
  });

  // Real monotonic Stopwatch: delay only after the poll read its first snapshot.
  // The delay has a lower bound only; there is no narrow scheduling requirement.
  Future<void> pastOldDeadline() =>
      Future<void>.delayed(const Duration(milliseconds: oldRemaining + 30));

  void advance() {
    native
      ..heldGeneration = 2
      ..remaining = 800000;
    api
      ..generation = 2
      ..window = nextWindow;
  }

  void intact() {
    expect(
      (native.up, ui.error, api.deletes, native.stops),
      (true, null, 0, stops),
    );
    expect(ui.hasLease, isTrue);
    expect(api.renewKeys, isEmpty);
    expect(native.advances, 0);
  }

  test(
    'native advanced while monitor GET crossed the mirrored deadline',
    () async {
      api.onRead = () async {
        advance();
        await pastOldDeadline();
      };
      await ui.refresh();
      intact();
      expect(ui.statusRemainingMs, 800000);
      // Adoption is not optional: a different window of the same generation is invalid.
      api.window = '77777777-7777-4777-8777-777777777777';
      await ui.refresh();
      expect(ui.error, 'window_generation_conflict');
    },
  );

  test('second snapshot itself crosses the old deadline', () async {
    api.onRead = () async {
      advance();
      native.onSnapshot = pastOldDeadline;
    };
    await ui.refresh();
    intact();
  });

  for (final state in ['pending', 'stale active', 'unreachable']) {
    test('native renewed but the API is $state', () async {
      api.onRead = () async {
        native
          ..heldGeneration = 2
          ..remaining = 800000;
        await pastOldDeadline();
        if (state == 'pending') api.state = 'pending';
        if (state == 'unreachable')
          throw const ClientError('network_unavailable');
      };
      await ui.refresh();
      intact();
      if (state == 'unreachable') {
        expect(ui.lastApiError, 'network_unavailable');
        // Never start generation 1 offline using generation 2's deadline.
        native
          ..up = false
          ..remaining = 0;
        await ui.refresh();
        expect(native.up, isFalse);
      } else {
        api.state = 'active';
        advance();
        await ui.refresh();
        intact();
      }
    });
  }

  for (final invalid in [
    'same generation',
    'missing identity',
    'missing generation',
    'zero remaining',
    'unowned',
    'oversized',
  ]) {
    test('no deadline extension on $invalid', () async {
      api.onRead = () async {
        advance();
        switch (invalid) {
          case 'same generation':
            native.heldGeneration = 1;
          case 'missing identity':
            native.heldConnection = null;
          case 'missing generation':
            native.heldGeneration = null;
          case 'zero remaining':
            native.remaining = 0;
          case 'unowned':
            native.renewing = false;
          case 'oversized':
            native.remaining = WindowConnectionController.maxWindowMs + 1;
        }
        await pastOldDeadline();
      };
      await ui.refresh();
      expect((native.up, ui.hasLease, api.deletes), (false, false, 1));
      expect(ui.error, 'lease_expired');
    });
  }

  test('a different native tunnel is not stopped or revoked', () async {
    api.onRead = () async {
      advance();
      native.heldConnection = '77777777-7777-4777-8777-777777777777';
      await pastOldDeadline();
    };
    await ui.refresh();
    expect(
      (native.up, ui.hasLease, api.deletes, native.stops),
      (true, false, 0, stops),
    );
  });

  test(
    'server revocation is terminal even with a later native deadline',
    () async {
      api.onRead = () async {
        advance();
        api.state = 'closed';
        await pastOldDeadline();
      };
      await ui.refresh();
      expect(
        (native.up, ui.hasLease, ui.error),
        (false, false, 'window_not_active'),
      );
    },
  );

  test(
    'stale intermediate API generation is not reused with the newest deadline',
    () async {
      api.onRead = () async {
        advance();
        native.heldGeneration = 3;
        await pastOldDeadline();
      };
      await ui.refresh();
      intact();
      // Cached API response for 2 must not become the held grant. A delayed
      // snapshot of 1 still matches the previously validated API metadata.
      api.generation = 1;
      api.window = '55555555-5555-4555-8555-555555555555';
      await ui.refresh();
      intact();
      api.generation = 3;
      api.window = '77777777-7777-4777-8777-777777777777';
      await ui.refresh();
      intact();
    },
  );

  test(
    'an authoritative refusal supersedes an earlier outage and native drop',
    () async {
      native.remaining = 800000;
      api.onRead = () async => throw const ClientError('network_unavailable');
      await ui.refresh();
      expect(ui.lastApiError, 'network_unavailable');
      api.onRead = () async {
        native
          ..up = false
          ..remaining = 0;
        api.state = 'closed';
      };
      await ui.refresh();
      expect(
        (native.up, ui.hasLease, ui.error),
        (false, false, 'window_not_active'),
      );
    },
  );

  test('unknown native state is not an implicit stop or extension', () async {
    api.onRead = () async {
      native.onSnapshot = () async => throw StateError('TEST ONLY unavailable');
      await pastOldDeadline();
    };
    await ui.refresh();
    expect(
      (native.stops, api.deletes, ui.error),
      (stops, 0, 'native_state_unknown'),
    );
    native.remaining = 0;
    await ui.refresh();
    expect((native.up, ui.error), (false, 'lease_expired'));
  });

  test('user disconnect wins while refreshed snapshot is in flight', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    api.onRead = () async {
      advance();
      native.onSnapshot = () async {
        entered.complete();
        await release.future;
      };
    };
    final polling = ui.refresh();
    await entered.future.timeout(const Duration(seconds: 2));
    final stopping = ui.disconnect();
    release.complete();
    await polling;
    await stopping;
    expect((native.up, ui.hasLease, api.deletes), (false, false, 1));
    expect(ui.phase, ConnectionPhase.disconnected);
    expect(ui.error, isNull);
  });
}
