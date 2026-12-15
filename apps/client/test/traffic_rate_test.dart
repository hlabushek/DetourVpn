import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/quota_screen.dart';
import 'package:vpn_client/traffic_rate.dart';
import 'package:vpn_client/traffic_rate_card.dart';

import 'window_connection_test.dart' show Native, WindowsApi, node;

class _ConnectedController extends ConnectionController {
  _ConnectedController() : super(WindowsApi(), Native()) {
    phase = ConnectionPhase.connected;
    selectedNode = node;
  }

  @override
  bool get hasLease => phase == ConnectionPhase.connected;

  void setDisconnected() {
    phase = ConnectionPhase.disconnected;
    notifyListeners();
  }

  void reconnectToSameNode() {
    phase = ConnectionPhase.connected;
    notifyListeners();
  }
}

void main() {
  const channel = MethodChannel('project.vpn/tunnel.v1');

  test(
    'unexpected or malformed native wire data is never displayed as a rate',
    () {
      for (final raw in [
        null,
        <Object?>[],
        {'status': 'ok', 'downKbit': -1, 'upKbit': 10},
        {'status': 'ok', 'downKbit': 10.1, 'upKbit': 10},
        {'status': 'x'},
      ]) {
        expect(
          TrafficRateResult.fromWire(raw).status,
          TrafficRateStatus.unavailable,
        );
      }
    },
  );

  late _ConnectedController c;
  late Completer<Map<String, Object>> pending;
  late int calls;
  setUp(() {
    c = _ConnectedController();
    calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'measureTrafficRate');
          expect(call.arguments, isNull);
          calls++;
          return pending.future;
        });
  });
  tearDown(() {
    c.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> open(WidgetTester tester) async {
    pending = Completer<Map<String, Object>>();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: QuotaScreen(
          controller: c.quota,
          trafficRateCard: TrafficRateCard(connection: c),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.ensureVisible(find.text('Проверить трафик'));
    await tester.pump();
  }

  testWidgets('Traffic button starts once and renders paired rates', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('Трафик сейчас'), findsOneWidget);
    final button = find.widgetWithText(TextButton, 'Проверить трафик');
    final original = tester.widget<TextButton>(button).onPressed!;
    original();
    original();
    await tester.pump();
    expect(calls, 1);
    expect(find.textContaining('Наблюдаем 10 секунд'), findsOneWidget);
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    // The test API returns no balance; the resulting notice must not replace
    // the in-flight measurement widget when its sibling rows change.
    await c.quota.refresh();
    await tester.pump();
    expect(find.textContaining('Наблюдаем 10 секунд'), findsOneWidget);
    pending.complete({'status': 'ok', 'downKbit': 9600, 'upKbit': 500});
    await tester.pumpAndSettle();
    expect(find.text('Загрузка: 9,6 Мбит/с'), findsOneWidget);
    expect(find.text('Отдача: 500 Кбит/с'), findsOneWidget);
    expect(find.text('Повторить замер'), findsOneWidget);
    c.setDisconnected();
    await tester.pumpAndSettle();
    expect(find.textContaining('9,6'), findsNothing);
  });

  testWidgets(
    'idle traffic and a disconnect are not displayed as slow speeds',
    (tester) async {
      await open(tester);
      await tester.tap(find.text('Проверить трафик'));
      await tester.pump();
      pending.complete({'status': 'idle'});
      await tester.pumpAndSettle();
      expect(find.textContaining('трафика почти не было'), findsOneWidget);
      expect(find.textContaining('Кбит/с'), findsNothing);
      pending = Completer<Map<String, Object>>();
      await tester.tap(find.text('Повторить замер'));
      await tester.pump();
      c.setDisconnected();
      c.reconnectToSameNode();
      pending.complete({'status': 'ok', 'downKbit': 9600, 'upKbit': 500});
      await tester.pumpAndSettle();
      expect(find.textContaining('Замер прервался'), findsOneWidget);
      expect(find.textContaining('трафика почти не было'), findsNothing);
      expect(find.textContaining('Кбит/с'), findsNothing);
    },
  );

  testWidgets('2 and 3 kbit/s are low activity, not a speed result', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Проверить трафик'));
    await tester.pump();
    pending.complete({'status': 'ok', 'downKbit': 2, 'upKbit': 3});
    await tester.pumpAndSettle();
    expect(find.textContaining('было мало трафика'), findsOneWidget);
    expect(find.textContaining('нельзя судить о скорости VPN'), findsOneWidget);
    expect(find.textContaining('Кбит/с'), findsNothing);
    expect(find.text('Повторить замер'), findsOneWidget);
  });

  testWidgets('one-sided transfers still show the observed activity', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Проверить трафик'));
    await tester.pump();
    pending.complete({'status': 'ok', 'downKbit': 2, 'upKbit': 8});
    await tester.pumpAndSettle();
    expect(find.text('Отдача: 8 Кбит/с'), findsOneWidget);
    expect(find.textContaining('было мало трафика'), findsNothing);
  });

  testWidgets('cannot sample a disconnected device', (tester) async {
    c.setDisconnected();
    await open(tester);
    expect(find.textContaining('Подключите VPN'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.widgetWithText(TextButton, 'Проверить трафик'),
          )
          .onPressed,
      isNull,
    );
    expect(calls, 0);
  });
}
