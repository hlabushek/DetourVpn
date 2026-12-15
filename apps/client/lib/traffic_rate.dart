import 'dart:async';

import 'package:flutter/services.dart';

/// Aggregate traffic observed inside the VPN, not a capacity test or quota figure.
enum TrafficRateStatus {
  ok,
  idle,
  notConnected,
  busy,
  interrupted,
  unavailable,
}

class TrafficRateResult {
  const TrafficRateResult(this.status, {this.downKbit = 0, this.upKbit = 0});

  final TrafficRateStatus status;
  final int downKbit;
  final int upKbit;

  factory TrafficRateResult.fromWire(Object? raw) {
    if (raw is! Map)
      return const TrafficRateResult(TrafficRateStatus.unavailable);
    final status = switch (raw['status']) {
      'ok' => TrafficRateStatus.ok,
      'idle' => TrafficRateStatus.idle,
      'not_connected' => TrafficRateStatus.notConnected,
      'busy' => TrafficRateStatus.busy,
      'interrupted' => TrafficRateStatus.interrupted,
      _ => TrafficRateStatus.unavailable,
    };
    if (status != TrafficRateStatus.ok) return TrafficRateResult(status);
    final down = raw['downKbit'], up = raw['upKbit'];
    if (down is! int ||
        up is! int ||
        down < 0 ||
        up < 0 ||
        down > 10000000 ||
        up > 10000000) {
      return const TrafficRateResult(TrafficRateStatus.unavailable);
    }
    return TrafficRateResult(status, downKbit: down, upKbit: up);
  }
}

abstract interface class TrafficRateMeter {
  Future<TrafficRateResult> measure();
}

class PlatformTrafficRateMeter implements TrafficRateMeter {
  const PlatformTrafficRateMeter();
  static const _channel = MethodChannel('project.vpn/tunnel.v1');

  @override
  Future<TrafficRateResult> measure() async {
    try {
      final result = await _channel
          .invokeMethod<Object?>('measureTrafficRate')
          .timeout(const Duration(seconds: 16));
      return TrafficRateResult.fromWire(result);
    } on TimeoutException {
      return const TrafficRateResult(TrafficRateStatus.interrupted);
    } on MissingPluginException {
      return const TrafficRateResult(TrafficRateStatus.unavailable);
    } on PlatformException {
      return const TrafficRateResult(TrafficRateStatus.unavailable);
    }
  }
}
