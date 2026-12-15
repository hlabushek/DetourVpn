import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;

import 'api.dart';
import 'connection.dart';
import 'native_tunnel.dart';
import 'protected_api_transport.dart';
import 'session_store.dart';
import 'window_connection.dart';

const _recoveryChannel = MethodChannel('project.vpn/tunnel.v1');

/// Runs only in the protected service owner, including a validated cold shortcut.
/// A stored node ID is a preference; a fresh API session and lease are required.
Future<void> runAlwaysOnRecovery() async {
  // ADR-219: this is a new engine, not the UI isolate. Set up its binary
  // messenger before the first encrypted session-store channel call.
  WidgetsFlutterBinding.ensureInitialized();
  final store = PlatformSessionStore();
  final native = PlatformTunnel();
  await _runAlwaysOnRecovery(
    store: store,
    native: native,
    readSelectedNode: native.readSelectedNode,
    takeFailoverRequest: _takeFailoverRequest,
    expectedOrigin: const String.fromEnvironment('VPN_API_ORIGIN'),
    createApi: (origin, sessionStore) => Api.protected(
      origin,
      relayProvider: PlatformProtectedRelayProvider(),
      store: sessionStore,
    ),
  );
}

/// ADR-148: native's one-shot failover request (set only by the opted-in probe ladder). Any
/// channel failure means no failover.
Future<bool> _takeFailoverRequest() async {
  try {
    return await _recoveryChannel.invokeMethod<bool>('failoverRead') ?? false;
  } catch (_) {
    return false;
  }
}

Future<bool> _noFailover() async => false;

/// ADR-148: the node a failover window uses instead of [current]: the first other AmneziaWG node
/// the catalog reports available (the same availability rule as a manual choice, ADR-092).
/// Null when there is none; the caller then keeps [current].
@visibleForTesting
String? failoverNode(List<NodeOption> nodes, String current) {
  for (final node in nodes) {
    if (node.id != current && node.reason == 'available' && !node.isPanel) {
      return node.id;
    }
  }
  return null;
}

/// Injects local fakes for the startup state machine; production uses the
/// platform-backed entrypoint above and never receives these dependencies.
@visibleForTesting
Future<void> runAlwaysOnRecoveryWithDependencies({
  required SessionStore store,
  required WindowNative native,
  required Future<String?> Function() readSelectedNode,
  required Api Function(Uri origin, SessionStore store) createApi,
  Future<bool> Function() takeFailoverRequest = _noFailover,
  String? expectedOrigin,
}) => _runAlwaysOnRecovery(
  store: store,
  native: native,
  readSelectedNode: readSelectedNode,
  takeFailoverRequest: takeFailoverRequest,
  expectedOrigin: expectedOrigin,
  createApi: createApi,
);

Future<void> _runAlwaysOnRecovery({
  required SessionStore store,
  required WindowNative native,
  required Future<String?> Function() readSelectedNode,
  required Future<bool> Function() takeFailoverRequest,
  required String? expectedOrigin,
  required Api Function(Uri origin, SessionStore store) createApi,
}) async {
  Api? api;
  WindowConnectionController? controller;
  try {
    final saved = await store.read();
    final rawOrigin = saved?['origin'];
    if (rawOrigin is! String) throw const ClientError('session_missing');
    if (expectedOrigin != null && rawOrigin != expectedOrigin) {
      throw const ClientError('invalid_origin');
    }
    final origin = Uri.tryParse(rawOrigin);
    if (origin == null) throw const ClientError('invalid_origin');

    api = createApi(origin, store);
    await api.restoreSession();
    if (!api.authenticated) throw const ClientError('session_expired');

    final owner = controller = WindowConnectionController(
      api,
      native,
      pollInterval: const Duration(seconds: 3),
    );
    // Install stop before catalogue/admission. A stop during bootstrap invalidates the
    // controller version as well as native's generation. Never hand off a cancelled attempt.
    Future<bool>? closing;
    registerRecoveryWake(
      _recoveryChannel,
      owner.refresh,
      stop: () => closing ??= closeRecoveryOwner(owner),
    );
    await controller.refreshNodes();
    if (closing != null) return;
    if (controller.nodesError != null) {
      throw const ClientError('node_validation_failed');
    }
    final savedNode = await readSelectedNode();
    if (closing != null) return;
    if (savedNode == null) throw const ClientError('window_node_required');
    // ADR-148: after the probe ladder gave up on the saved node (owner opt-in only), this one
    // window uses another available node. The saved choice itself is not changed.
    final failover = await takeFailoverRequest()
        ? failoverNode(controller.nodes, savedNode)
        : null;
    if (closing != null) return;
    final selected = failover ?? savedNode;
    controller.selectNode(selected);
    if (controller.selectedNode != selected) {
      throw const ClientError('window_node_unavailable');
    }

    // connect() reconciles/revokes prior server state and creates a fresh v3 lease.
    await controller.connect();
    if (closing != null) return;
    if (controller.phase == ConnectionPhase.failed || !controller.hasLease) {
      throw const ClientError('recovery_failed');
    }
    await _recoveryChannel.invokeMethod<void>('bootstrapComplete');

    // Keep the controller alive to renew the lease and enforce its monotonic deadline.
    await Completer<void>().future;
  } catch (e) {
    // ADR-125: tell native why, so a terminal reason (session, quota) ends the user's wish
    // instead of being retried in the background.
    final code = e is ClientError && e.code != 'recovery_failed'
        ? e.code
        : controller?.error ?? 'recovery_failed';
    controller?.dispose();
    try {
      await native.disconnect();
    } catch (_) {
      // The native deadline and Android Lockdown remain the final fail-closed boundary.
    }
    try {
      await _recoveryChannel.invokeMethod<void>('bootstrapFailed', {
        'code': code,
      });
    } catch (_) {
      // If the channel is unavailable, the Android service remains non-sticky.
    }
    api?.close();
  }
}

/// Native already fenced the user stop. Keep the same controller for idempotent settlement,
/// including a bounded wait for 202. On failure the next admission must still reconcile.
@visibleForTesting
Future<bool> closeRecoveryOwner(WindowConnectionController owner) async {
  await owner.disconnect(user: false);
  for (var i = 0; owner.remotePending && i < 5; i++) {
    await Future<void>.delayed(const Duration(seconds: 1));
    if (owner.remotePending) await owner.retryRevoke();
  }
  return !owner.hasLease &&
      !owner.remotePending &&
      !owner.disconnecting &&
      owner.error != 'native_disconnect_failed';
}

/// ADR-121/219: the private native owner can wake or explicitly stop this controller.
@visibleForTesting
void registerRecoveryWake(
  MethodChannel channel,
  Future<void> Function() refresh, {
  Future<bool> Function()? stop,
}) {
  channel.setMethodCallHandler((call) async {
    if (call.method == 'userStop' && stop != null) return stop();
    if (call.method == 'wake') await refresh();
    return null;
  });
}
