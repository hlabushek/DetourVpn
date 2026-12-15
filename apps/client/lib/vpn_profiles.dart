import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'dns_choice.dart';

const maxVpnProfiles = 5;

@immutable
class VpnProfileSettings {
  const VpnProfileSettings({
    required this.node,
    required this.dns,
    required this.mode,
    required this.packages,
    required this.domains,
  });

  final String? node;
  final String dns;
  final String mode;
  final List<String> packages;
  final List<String> domains;

  static final _nodeId = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );

  static VpnProfileSettings fromWire(Object? value) {
    if (value is! Map ||
        value.length != 5 ||
        !value.containsKey('node') ||
        !value.containsKey('dns') ||
        !value.containsKey('mode') ||
        !value.containsKey('packages') ||
        !value.containsKey('domains')) {
      throw const FormatException('profile_settings_invalid');
    }
    final node = value['node'];
    final dns = value['dns'];
    final mode = value['mode'];
    if ((node != null && (node is! String || !_nodeId.hasMatch(node))) ||
        dns is! String ||
        (dns.isNotEmpty && parseDnsChoice(dns) != dns) ||
        mode is! String ||
        !const ['all', 'include', 'exclude'].contains(mode)) {
      throw const FormatException('profile_settings_invalid');
    }
    return VpnProfileSettings(
      node: node as String?,
      dns: dns,
      mode: mode,
      packages: _strings(value['packages'], 63),
      domains: _strings(value['domains'], 128),
    );
  }

  static List<String> _strings(Object? raw, int limit) {
    if (raw is! List || raw.length > limit || raw.any((v) => v is! String)) {
      throw const FormatException('profile_settings_invalid');
    }
    final values = raw.cast<String>();
    if (values.toSet().length != values.length) {
      throw const FormatException('profile_settings_invalid');
    }
    return List.unmodifiable([...values]..sort());
  }

  Map<String, Object?> toWire() => {
    'node': node,
    'dns': dns,
    'mode': mode,
    'packages': packages,
    'domains': domains,
  };

  bool matches(VpnProfileSettings? other) =>
      other != null &&
      node == other.node &&
      dns == other.dns &&
      mode == other.mode &&
      listEquals(packages, other.packages) &&
      listEquals(domains, other.domains);
}

@immutable
class VpnConnectionProfile {
  const VpnConnectionProfile(this.name, this.settings);
  final String name;
  final VpnProfileSettings settings;

  static String checkedName(String text) {
    final name = text.trim();
    if (name.isEmpty ||
        name.runes.length > 24 ||
        RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(name)) {
      throw const FormatException('profile_name_invalid');
    }
    return name;
  }

  static List<VpnConnectionProfile> decode(String raw) {
    if (raw.length > 262144)
      throw const FormatException('profile_catalog_invalid');
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.length > maxVpnProfiles) {
      throw const FormatException('profile_catalog_invalid');
    }
    final profiles = <VpnConnectionProfile>[];
    final names = <String>{};
    for (final item in decoded) {
      if (item is! Map || item.length != 2 || item['name'] is! String) {
        throw const FormatException('profile_catalog_invalid');
      }
      final name = checkedName(item['name'] as String);
      if (!names.add(name.toLowerCase())) {
        throw const FormatException('profile_name_duplicate');
      }
      profiles.add(
        VpnConnectionProfile(
          name,
          VpnProfileSettings.fromWire(item['settings']),
        ),
      );
    }
    return profiles;
  }

  static String encode(List<VpnConnectionProfile> values) => jsonEncode([
    for (final v in values) {'name': v.name, 'settings': v.settings.toWire()},
  ]);
}

abstract interface class VpnProfilesStore {
  Future<List<VpnConnectionProfile>> read();
  Future<void> write(List<VpnConnectionProfile> profiles);
  Future<VpnProfileSettings> readSettings();
  Future<void> apply(VpnProfileSettings settings);
}

class PlatformVpnProfiles implements VpnProfilesStore {
  const PlatformVpnProfiles();
  static const _channel = MethodChannel('project.vpn/tunnel.v1');

  @override
  Future<List<VpnConnectionProfile>> read() async =>
      VpnConnectionProfile.decode(
        await _channel.invokeMethod<String>('vpnProfilesRead') ?? '[]',
      );

  @override
  Future<void> write(List<VpnConnectionProfile> profiles) =>
      _channel.invokeMethod<void>('vpnProfilesWrite', {
        'json': VpnConnectionProfile.encode(profiles),
      });

  @override
  Future<VpnProfileSettings> readSettings() async =>
      VpnProfileSettings.fromWire(
        await _channel.invokeMethod<Object>('vpnProfileSettingsRead'),
      );

  @override
  Future<void> apply(VpnProfileSettings settings) =>
      _channel.invokeMethod<void>('vpnProfileSettingsApply', {
        'settings': settings.toWire(),
      });
}
