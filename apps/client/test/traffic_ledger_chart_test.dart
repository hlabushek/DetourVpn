import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/platform_info.dart';
import 'package:vpn_client/quota.dart';
import 'package:vpn_client/quota_screen.dart';
import 'package:vpn_client/traffic_ledger_chart.dart';

import 'quota_test.dart' show QuotaApi, entry, summary;

// TEST ONLY: account ledger fixtures; never contacts an API or a tunnel.
Map<String, dynamic> row(
  int sequence,
  int amount,
  String source,
  String date,
) => {
  ...entry(sequence),
  'kind': amount > 0 ? 'debit' : 'credit',
  'delta_bytes': -amount,
  'source_type': source,
  'created_at': date,
};

void main() {
  final now = DateTime.parse('2026-03-01T01:00:00Z');
  LedgerDays chart(
    List<Map<String, dynamic>> rows, {
    bool partial = false,
    int days = 7,
  }) => LedgerDays.fromEntries(
    rows.map(QuotaEntry.fromJson),
    snapshot: now,
    days: days,
    partial: partial,
  );

  test(
    'UTC calendar dates, exact integer debits, positive and negative boundaries',
    () {
      final rows = [
        row(10, 25, 'usage', '2026-02-23T00:00:00Z'),
        row(9, 12, 'peer_window', '2026-03-01T02:00:00+03:00'),
        row(8, 3, 'tunnel_lease', '2026-03-01T00:00:00Z'),
        row(7, 4, 'peer_window', '2026-03-01T00:01:00Z'),
        row(6, 80, 'usage', '2026-02-22T23:59:59Z'),
        row(5, 90, 'usage', '2026-03-02T00:00:00Z'),
        row(4, 17, 'peer_window_resolution', '2026-03-01T00:00:00Z'),
        row(3, 18, 'internal', '2026-03-01T00:00:00Z'),
        row(2, -19, 'usage', '2026-03-01T00:00:00Z'),
        row(1, -17, 'reward', '2026-03-01T00:00:00Z'),
      ];
      expect(chart(rows).bytes, [25, 0, 0, 0, 0, 12, 7]);
      expect(chart(rows).total, 44);
      expect(chart(rows, days: 30).total, 124);
      expect(chart(rows, days: 30).first, DateTime.utc(2026, 1, 31));
      expect(chart(rows, partial: true).bytes, [
        25,
        null,
        null,
        null,
        null,
        12,
        7,
      ]);
      expect(chart([], partial: true).bytes, everyElement(isNull));
      expect(chart([]).bytes, everyElement(0));
    },
  );
  test('integer overflow cannot show negative spend', () {
    final one = row(1, maxBytes, 'usage', '2026-03-01T00:00:00Z');
    expect(chart([one]).total, maxBytes);
    expect(() => chart([one, one]), throwsFormatException);
  });

  late QuotaApi api;
  late QuotaController c;
  setUp(() {
    debugIsWindowsOverride = false;
    api = QuotaApi();
    c = QuotaController(api);
  });
  tearDown(() {
    debugIsWindowsOverride = null;
    c.dispose();
  });
  Future<void> show(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: QuotaScreen(
            controller: c,
            embedded: true,
            trafficRateCard: const Text('TEST ONLY rate'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Traffic tab shows partial lower bounds and only explicit paging completes them',
    (tester) async {
      api.totals = summary(revision: 21);
      api.page = {
        'items': [
          row(21, 57, 'peer_window', '2026-03-01T00:00:00Z'),
          for (int i = 20; i >= 2; i--) entry(i),
        ],
        'snapshot_revision': 21,
        'next_before_sequence': 2,
      };
      await c.refresh();
      c.updatedAt = now;
      await show(tester);
      expect(find.text('TEST ONLY rate'), findsOneWidget);
      expect(find.text('Учтённый расход · 7 дней'), findsOneWidget);
      expect(find.text('≥ 57 Б'), findsOneWidget);
      expect(find.textContaining('Неполная история'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ledger-day-0')));
      await tester.pumpAndSettle();
      expect(find.text('23.02 · Нет данных'), findsOneWidget);
      await tester.tap(find.text('30 дней'));
      await tester.pumpAndSettle();
      expect(find.text('Учтённый расход · 30 дней'), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-day-29')), findsOneWidget);
      expect(api.paths, hasLength(2));
      api.page = {
        'items': [row(1, 43, 'tunnel_lease', '2026-02-15T00:00:00Z')],
        'snapshot_revision': 21,
        'next_before_sequence': null,
      };
      await tester.scrollUntilVisible(find.text('Показать ещё'), 400);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Показать ещё'));
      await tester.pumpAndSettle();
      expect(api.paths, hasLength(3));
      expect(api.paths.last, contains('before_sequence=2'));
      await tester.scrollUntilVisible(find.byType(TrafficLedgerChart), -400);
      await tester.pumpAndSettle();
      expect(find.text('Учтённый расход · 30 дней'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TrafficLedgerChart),
          matching: find.text('100 Б'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Неполная история'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'no sample data, stale refresh warning, then account rejection removes chart',
    (tester) async {
      await c.refresh();
      await show(tester);
      expect(find.text('За этот период списаний VPN нет.'), findsOneWidget);
      api.failure = 'network_unavailable';
      await c.refresh();
      await tester.pumpAndSettle();
      expect(find.textContaining('Показан предыдущий снимок'), findsOneWidget);
      api.failure = 'unauthorized';
      await c.refresh();
      await tester.pumpAndSettle();
      expect(find.byType(TrafficLedgerChart), findsNothing);
      expect(find.textContaining('Сессия завершена'), findsOneWidget);
    },
  );

  testWidgets('Windows does not show the Android chart', (tester) async {
    debugIsWindowsOverride = true;
    await c.refresh();
    await show(tester);
    expect(find.byType(TrafficLedgerChart), findsNothing);
  });
}
