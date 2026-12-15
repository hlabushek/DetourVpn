import 'dart:async';
import 'package:flutter/services.dart';

import 'connection.dart';
import 'country_flag.dart';
import 'window_connection.dart';

/// ADR-215. Display metadata only; never use a hostname, server name or node ID as a fallback.
String? widgetLocation(NodeOption node) {
  final country = countryNames[node.countryCode];
  if (country == null) return null;
  final city = node.city?.trim();
  if (city == null || !RegExp(r'^[A-Za-zА-Яа-яЁё -]{1,28}$').hasMatch(city)) {
    return country;
  }
  return '$country · $city';
}

/// One optional presentation hint per confirmed connection, not a second polling loop.
class HomeWidgetLocation {
  HomeWidgetLocation(this.controller) {
    controller.addListener(_sync);
    _sync();
  }
  static const _channel = MethodChannel('project.vpn/home-widget.v1');
  final WindowConnectionController controller;
  String? _sent;

  void _sync() {
    final id = controller.confirmedWidgetConnection;
    if (id == null || id == _sent) return;
    final node = controller.nodes
        .where((n) => n.id == controller.selectedNode)
        .firstOrNull;
    if (node == null) return;
    final label = widgetLocation(node);
    if (label == null) return;
    _sent = id;
    unawaited(_publish(id, label));
  }

  Future<void> _publish(String id, String label) async {
    try {
      await _channel.invokeMethod<void>('location', {
        'connection': id,
        'label': label,
      });
    } catch (_) {
      // Missing widget support never interrupts the tunnel.
    }
  }

  void dispose() => controller.removeListener(_sync);
}
