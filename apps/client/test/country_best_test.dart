import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/home_screen.dart';
import 'package:vpn_client/latency_probe.dart';
import 'package:vpn_client/native_tunnel.dart';
import 'package:vpn_client/node_choice.dart';
import 'package:vpn_client/orbit_theme.dart';
import 'package:vpn_client/orbit_widgets.dart';
import 'package:vpn_client/platform_info.dart';
import 'package:vpn_client/region_picker.dart';
import 'package:vpn_client/window_connection.dart';

import 'window_connection_test.dart' show WindowsApi, Native, node;

// TEST ONLY. No real API, probes, device preferences or tunnel.
const second = '77777777-7777-4777-8777-777777777777';
const foreign = '88888888-8888-4888-8888-888888888888';

NodeOption _node(
  String id, {
  String? code = 'FI',
  String reason = 'available',
  String source = 'vps',
  String? probe = '192.0.2.1',
}) => NodeOption(
  id,
  id,
  'test',
  reason,
  countryCode: code,
  source: source,
  probeHost: probe,
  probePort: probe == null ? null : 51899,
);

class _Catalog extends WindowsApi {
  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (path == '${WindowConnectionController.root}/nodes?include=panel') {
      return {
        'checked_at': DateTime.now().toUtc().toIso8601String(),
        'nodes': [
          for (final (id, country, city, ip) in [
            (node, 'FI', 'Хельсинки', 1),
            (second, 'FI', 'Турку', 2),
            (foreign, 'SE', 'Стокгольм', 3),
          ])
            {
              'id': id,
              'country_code': country,
              'city': city,
              'name': 'TEST ONLY $ip',
              'region': city,
              'available': true,
              'probe_host': '192.0.2.$ip',
              'probe_port': 51899,
            },
        ],
      };
    }
    return super.call(method, path, body);
  }
}

class _Native extends Native implements NodePreferenceStore {
  final saved = <String?>[];
  @override
  Future<String?> readSelectedNode() async => saved.lastOrNull;
  @override
  Future<void> writeSelectedNode(String? id) async {
    saved.add(id);
  }
}

class _Meter implements LatencyMeter {
  int calls = 0;
  Completer<int?>? hold;
  final samples = <String, int?>{
    '192.0.2.1': 100,
    '192.0.2.2': 32,
    '192.0.2.3': 5,
  };
  @override
  Future<int?> measure(String host, int port) async {
    calls++;
    if (hold != null) return hold!.future;
    return samples[host];
  }
}

void main() {
  test(
    'available measured nodes compete across all countries and locations',
    () {
      final nodes = [
        _node('unknown', probe: null),
        _node('silent'),
        _node('capacity', reason: 'capacity'),
        _node('panel', source: 'panel'),
        _node('other', code: 'SE'),
        _node('none', code: null),
        _node('slow'),
        _node('winner'),
        _node('zero'),
        _node('negative'),
      ];
      const ping = {
        'unknown': 1,
        'silent': null,
        'capacity': 1,
        'panel': 2,
        'other': 3,
        'none': 4,
        'slow': 720,
        'winner': 680,
        'zero': 0,
        'negative': -1,
      };
      expect(fastestMeasuredNode(nodes, ping, current: 'slow')?.id, 'other');
      expect(
        fastestMeasuredNode(
          nodes.where((n) => n.id != 'other').toList(),
          ping,
        )?.id,
        'none',
      );
      expect(
        fastestMeasuredNode(nodes, {'slow': 720, 'winner': 680})?.id,
        'winner',
      );
      expect(
        fastestMeasuredNode(
          [_node('busy', reason: 'capacity'), _node('p', source: 'panel')],
          {'busy': 1, 'p': 1},
        ),
        isNull,
      );
    },
  );
  test('ties are stable; without a real ping no server is called fastest', () {
    final nodes = [_node('a'), _node('b')];
    expect(fastestMeasuredNode(nodes, {'a': 12, 'b': 12})?.id, 'a');
    expect(
      fastestMeasuredNode(nodes, {'a': 12, 'b': 12}, current: 'b')?.id,
      'b',
    );
    expect(fastestMeasuredNode(nodes, {'a': null, 'b': 0}), isNull);
    expect(fastestMeasuredNode(nodes, {'a': null, 'b': null}), isNull);
    expect(fastestMeasuredNode(nodes, {}, current: 'b'), isNull);
    expect(fastestMeasuredNode(nodes, {'a': 1, 'b': -1})?.id, 'a');
  });
  late _Catalog api;
  late _Native native;
  late _Meter meter;
  late WindowConnectionController c;
  setUp(() {
    debugIsWindowsOverride = false;
    api = _Catalog()..freshCreates = true;
    native = _Native()..age = 0;
    meter = _Meter();
    c =
        WindowConnectionController(
            api,
            native,
            pollInterval: const Duration(days: 1),
            renewBeforeMs: 90000,
          )
          ..latencyMeter = meter
          ..selectedNode = node;
  });
  tearDown(() {
    c.dispose();
    debugIsWindowsOverride = null;
  });

  test('probe completing after the endpoint changes is discarded', () async {
    c.nodes = [_node(node)];
    c.latencyMs[node] = 6;
    meter.hold = Completer<int?>();
    final waiting = c.measureLatency();
    c.nodes = [_node(node, probe: '192.0.2.20')];
    meter.hold!.complete(2);
    await waiting;
    expect(c.latencyMs, isEmpty);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: orbitTheme(Brightness.dark),
        home: Scaffold(
          body: ConnectionScreen(controller: c, onSignOut: () async {}),
        ),
      ),
    );
    await settle(tester);
    final target = find.text('Сменить регион');
    await tester.ensureVisible(target);
    await tester.pump();
    await tester.tap(target);
    await settle(tester);
    expect(find.byType(RegionPickerScreen), findsOneWidget);
  }

  final best = find.byKey(const ValueKey('fastest-server'));
  VoidCallback? action(WidgetTester tester) =>
      tester.widget<OrbitPanel>(best).onTap;
  testWidgets(
    'one global card above the countries saves the lowest-ping node without connecting',
    (tester) async {
      await open(tester);
      expect(find.text('Самый быстрый сервер'), findsOneWidget);
      expect(find.text('Лучший сервер'), findsNothing);
      expect(
        tester.getTopLeft(best).dy,
        lessThan(tester.getTopLeft(find.textContaining('Финляндия')).dy),
      );
      expect(meter.calls, 3);
      await tester.tap(best);
      await settle(tester);
      expect(c.selectedNode, foreign);
      expect(find.byType(RegionPickerScreen), findsNothing);
      expect(find.text('Швеция · Стокгольм'), findsOneWidget);
      expect(native.saved, [foreign]);
      expect(api.creates, 0);
      expect(meter.calls, 6);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'connected switch reuses the normal flow once and persists the new node',
    (tester) async {
      await tester.runAsync(() => c.connect());
      expect(c.hasLease, isTrue);
      await open(tester);
      // The tap uses current measurements, not cached results from opening.
      meter.samples['192.0.2.2'] = 1;
      await tester.tap(best);
      await settle(tester);
      expect(api.deletedNodes, [node]);
      expect(api.creates, 2);
      expect(api.nodeId, second);
      expect(native.saved, [second]);
      expect(c.hasLease, isTrue);
      expect(c.error, isNull);
    },
  );
  testWidgets(
    'a tap joins in-flight measurement once; without an answer it keeps the picker open',
    (tester) async {
      meter.hold = Completer<int?>();
      await open(tester);
      final oldTap = action(tester)!;
      oldTap();
      oldTap();
      await tester.pump();
      expect(find.text('Сравниваем пинг…'), findsOneWidget);
      expect(action(tester), isNull);
      expect(native.saved, isEmpty);
      expect(meter.calls, 3);
      meter.hold!.complete(null);
      await settle(tester);
      expect(find.textContaining('Не удалось измерить пинг'), findsOneWidget);
      expect(find.byType(RegionPickerScreen), findsOneWidget);
      expect(native.saved, isEmpty);
      expect(api.creates, 0);
    },
  );
  testWidgets(
    'a stale catalog blocks automatic choice but still allows a manual pick',
    (tester) async {
      await open(tester);
      final oldTap = action(tester)!;
      c.nodesError = 'api_unavailable';
      c.selectNode(node);
      oldTap();
      expect(native.saved, isEmpty);
      await settle(tester);
      expect(action(tester), isNull);
      await tester.tap(find.text('Турку'));
      await settle(tester);
      expect(native.saved, [second]);
    },
  );
  testWidgets(
    'busy controller and a catalog with no available native servers stay locked',
    (tester) async {
      await open(tester);
      final pending = Completer<void>();
      final applying = c.applyConnectionProfile(node, () => pending.future);
      await tester.pump();
      expect(action(tester), isNull);
      pending.complete();
      await applying;
      c.nodes = [
        _node(node, reason: 'capacity'),
        _node(second, source: 'panel'),
      ];
      c.selectNode(null);
      await settle(tester);
      expect(find.text('Нет доступных серверов'), findsOneWidget);
      expect(action(tester), isNull);
      expect(find.text('Самый быстрый сервер'), findsOneWidget);
      expect(native.saved, isEmpty);
    },
  );
  testWidgets('leaving the picker prevents a late automatic selection', (
    tester,
  ) async {
    await open(tester);
    meter.hold = Completer<int?>();
    await tester.tap(best);
    await tester.pump();
    await tester.pageBack();
    meter.hold!.complete(2);
    await settle(tester);
    expect(native.saved, isEmpty);
    expect(c.selectedNode, node);
    expect(find.byType(RegionPickerScreen), findsNothing);
  });

  testWidgets('a changed catalog cannot use results from the earlier tap', (
    tester,
  ) async {
    await open(tester);
    meter.hold = Completer<int?>();
    await tester.tap(best);
    await tester.pump();
    c.nodes = [...c.nodes];
    meter.hold!.complete(2);
    await settle(tester);
    expect(find.textContaining('Проверка прервалась'), findsOneWidget);
    expect(native.saved, isEmpty);
  });

  testWidgets('no global shortcut on Windows', (tester) async {
    debugIsWindowsOverride = true;
    await open(tester);
    expect(find.text('Самый быстрый сервер'), findsNothing);
    expect(find.text('Турку'), findsOneWidget);
  });
}
