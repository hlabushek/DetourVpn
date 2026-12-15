import 'package:flutter/material.dart';

import 'orbit_widgets.dart';
import 'quota.dart';
import 'ui/motion.dart';
import 'ui/tokens.dart';

/// Account history is paged by sequence, not timestamp. When any page is
/// missing, positive buckets are lower bounds and absent days are unknown.
class LedgerDays {
  LedgerDays._(this.first, this.bytes, this.total, this.peak, this.partial);
  final DateTime first;
  final List<int?> bytes;
  final int total;
  final int peak;
  final bool partial;
  DateTime date(int i) => first.add(Duration(days: i));

  factory LedgerDays.fromEntries(
    Iterable<QuotaEntry> entries, {
    required DateTime snapshot,
    required int days,
    required bool partial,
  }) {
    if (days != 7 && days != 30) throw ArgumentError.value(days, 'days');
    final utc = snapshot.toUtc();
    final first = DateTime.utc(utc.year, utc.month, utc.day - days + 1);
    final end = first.add(Duration(days: days));
    final bytes = List<int?>.filled(days, partial ? null : 0);
    int total = 0, peak = 0;
    for (final entry in entries) {
      final time = entry.createdAt;
      if (entry.kind != 'debit' ||
          !const {
            'usage',
            'peer_window',
            'tunnel_lease',
          }.contains(entry.source) ||
          time.isBefore(first) ||
          !time.isBefore(end))
        continue;
      final debit = -entry.delta;
      if (debit > maxBytes - total)
        throw const FormatException('usage_overflow');
      final i = time.difference(first).inDays;
      total += debit;
      final value = (bytes[i] ?? 0) + debit;
      bytes[i] = value;
      if (value > peak) peak = value;
    }
    return LedgerDays._(first, List.unmodifiable(bytes), total, peak, partial);
  }
}

String _date(DateTime d) =>
    '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

class TrafficLedgerChart extends StatefulWidget {
  const TrafficLedgerChart({super.key, required this.controller});
  final QuotaController controller;

  @override
  State<TrafficLedgerChart> createState() => _TrafficLedgerChartState();
}

class _TrafficLedgerChartState extends State<TrafficLedgerChart>
    with AutomaticKeepAliveClientMixin {
  int _days = 7;
  int? _selected;

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = widget.controller;
    final stamp = c.updatedAt;
    if (c.snapshot == null || stamp == null) return const SizedBox.shrink();
    final LedgerDays series;
    try {
      series = LedgerDays.fromEntries(
        c.entries,
        snapshot: stamp,
        days: _days,
        partial: c.nextBefore != null,
      );
    } on FormatException {
      return const OrbitPanel(
        child: Text('Не удалось рассчитать расход. Обновите данные.'),
      );
    }
    final t = OrbitTokens.of(context);
    final text = Theme.of(context).textTheme;
    final partial = series.partial;
    String amount(int? bytes) => bytes == null
        ? 'Нет данных'
        : '${partial ? '≥ ' : ''}${compactBytes(bytes)}';
    final selected = _selected ?? _days - 1;
    return OrbitPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Учтённый расход · $_days дней', style: text.titleMedium),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (series.total > 0)
                Text(amount(series.total), style: text.headlineSmall),
              Wrap(
                spacing: 6,
                children: [
                  for (final n in [7, 30])
                    ChoiceChip(
                      label: Text('$n дней'),
                      showCheckmark: false,
                      selected: _days == n,
                      onSelected: (_) => setState(() {
                        _days = n;
                        _selected = null;
                      }),
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (series.total == 0)
            Text(
              partial
                  ? 'В загруженной части нет списаний VPN.'
                  : 'За этот период списаний VPN нет.',
              style: text.bodyMedium,
            )
          else ...[
            SizedBox(
              height: 88,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (int i = 0; i < _days; i++)
                    Expanded(
                      child: Semantics(
                        button: true,
                        selected: i == selected,
                        label:
                            '${_date(series.date(i))}, ${amount(series.bytes[i])}',
                        child: GestureDetector(
                          key: ValueKey('ledger-day-$i'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => _selected = i),
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            child: _Bar(
                              key: ValueKey(series.date(i)),
                              bytes: series.bytes[i],
                              peak: series.peak,
                              selected: i == selected,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              children: [
                Text(_date(series.first), style: text.bodySmall),
                Text(_date(series.date(_days - 1)), style: text.bodySmall),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '${_date(series.date(selected))} · ${amount(series.bytes[selected])}',
              style: text.bodyMedium,
            ),
          ],
          const SizedBox(height: 8),
          if (c.stale)
            Text(
              'Показан предыдущий снимок. Обновите данные.',
              style: text.bodySmall?.copyWith(color: t.warning),
            ),
          if (partial)
            Text(
              c.stale
                  ? 'Неполная история. Прочерк означает отсутствие данных.'
                  : c.capped
                  ? 'Неполная история: только 500 последних операций. Прочерк означает отсутствие данных.'
                  : 'Неполная история. Прочерк означает отсутствие данных. Внизу истории нажмите «Показать ещё».',
              style: text.bodySmall?.copyWith(color: t.warning),
            ),
          Text(
            'По аккаунту за ${_date(series.first)}–${_date(series.date(_days - 1))}, UTC. Списания могут запаздывать.',
            style: text.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    super.key,
    required this.bytes,
    required this.peak,
    required this.selected,
  });
  final int? bytes;
  final int peak;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final t = OrbitTokens.of(context);
    final value = bytes;
    final color = selected ? t.cta : t.accent;
    if (value == null || value == 0) {
      return Container(
        width: value == null ? 7 : 4,
        height: value == null ? 2 : 4,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(4),
          color: selected ? color : t.textMuted,
        ),
      );
    }
    return FractionallySizedBox(
      widthFactor: .74,
      child: AnimatedContainer(
        duration: OrbitMotion.of(context, OrbitMotion.medium),
        curve: OrbitMotion.emphasized,
        height: (88 * (value / peak)).clamp(3.0, 88.0),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(7),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color, color.withValues(alpha: .56)],
          ),
        ),
      ),
    );
  }
}
