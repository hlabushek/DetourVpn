import 'package:flutter/services.dart';

import 'connection.dart';
import 'primary_action.dart';
import 'window_connection.dart';

/// ADR-213: only the UI engine has this channel. A wake-up carries no command;
/// Android consumes a short-lived request once, checking lock and generation.
class QuickTileBridge {
  QuickTileBridge(this._current);
  final ConnectionController? Function() _current;
  static const _channel = MethodChannel('project.vpn/quick-tile.v1');

  void attach() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'dispatch' && call.arguments is int) {
        return _dispatch(call.arguments as int);
      }
      if (call.method != 'pending') throw MissingPluginException();
      return take();
    });
  }

  void dispose() => _channel.setMethodCallHandler(null);

  Future<bool> take() async => await _dispatch(null) == 'accepted';

  Future<String> _dispatch(int? at) async {
    final controller = _current();
    // ADR-222: leave the one-use request on Android during a bounded
    // old-row check. take() still fences lock, generation, timestamp and age.
    final applyCheck = at != null && controller is WindowConnectionController
        ? await controller.prepareShortcutStart()
        : null;
    final String? request;
    try {
      request = await _channel
          .invokeMethod<String>('take', at)
          .timeout(const Duration(seconds: 1));
    } catch (_) {
      return 'busy';
    }
    if (request == null) return 'ignore';
    if (controller == null) return 'auth';
    if (!identical(controller, _current()) || controller.disconnecting) {
      return 'ignore';
    }
    final PrimaryAction action;
    if (request == 'disconnect') {
      // On a cold restore native may already be up but not yet adopted by Dart.
      // An explicit stop still clears the user's wish and runs normal cleanup.
      action = PrimaryAction.disconnect;
    } else if (request == 'connect') {
      final close = applyCheck?.call();
      if (close == ShortcutClose.stale) return 'ignore';
      if (close == ShortcutClose.wait) return 'close_wait';
      final view = resolveHomeView(
        phase: controller.phase,
        busy: controller.busy,
        disconnecting: controller.disconnecting,
        hasLease: controller.hasLease,
        remotePending: controller.remotePending,
        canRetryClose: controller is WindowConnectionController,
        recoveringAfterDrop:
            controller is WindowConnectionController &&
            controller.recoveringAfterDrop,
        checkingClose:
            controller is WindowConnectionController &&
            controller.checkingClose,
        error: controller.error,
      );
      if (view.action == PrimaryAction.signIn) return 'auth';
      if (view.action == PrimaryAction.openTraffic) return 'quota';
      if (view.action == PrimaryAction.retryRevoke) return 'close';
      if (view.action != PrimaryAction.connect) return 'ignore';
      if (controller.nodesError != null ||
          !controller.nodes.any(
            (n) =>
                n.id == controller.selectedNode &&
                n.reason == 'available' &&
                !n.isPanel,
          )) {
        return 'server';
      }
      action = PrimaryAction.connect;
    } else {
      return 'ignore';
    }
    return PrimaryActionGate.shared.dispatch(
          action,
          connect: controller.connect,
          disconnect: at != null && controller is WindowConnectionController
              ? controller.disconnectFromShortcut
              : controller.disconnect,
          cancel: controller.disconnect,
        )
        ? 'accepted'
        : 'ignore';
  }
}
