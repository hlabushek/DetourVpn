import 'package:flutter/material.dart';

import 'connection.dart';
import 'orbit_widgets.dart';
import 'traffic_rate.dart';
import 'ui/tokens.dart';

/// Shows the last ten seconds of VPN activity, not tunnel capacity.
class TrafficRateCard extends StatefulWidget {
  const TrafficRateCard({
    super.key,
    required this.connection,
    this.meter = const PlatformTrafficRateMeter(),
  });

  final ConnectionController connection;
  final TrafficRateMeter meter;

  @override
  State<TrafficRateCard> createState() => _TrafficRateCardState();
}

class _TrafficRateCardState extends State<TrafficRateCard> {
  bool _running = false;
  bool _pathInterrupted = false;
  TrafficRateResult? _result;
  String? _server;
  int? _startedAt;

  bool get _ready =>
      widget.connection.phase == ConnectionPhase.connected &&
      widget.connection.hasLease &&
      !widget.connection.busy;

  bool get _sameConnection =>
      _ready &&
      _server == widget.connection.selectedNode &&
      (_startedAt == null || _startedAt == widget.connection.connectedSinceMs);

  @override
  void initState() {
    super.initState();
    widget.connection.addListener(_connectionChanged);
  }

  @override
  void didUpdateWidget(covariant TrafficRateCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.connection, widget.connection)) {
      oldWidget.connection.removeListener(_connectionChanged);
      widget.connection.addListener(_connectionChanged);
      _pathInterrupted = _running;
      _result = null;
    }
  }

  @override
  void dispose() {
    widget.connection.removeListener(_connectionChanged);
    super.dispose();
  }

  void _connectionChanged() {
    if (_sameConnection) return;
    if (_running) _pathInterrupted = true;
    if (_result?.status == TrafficRateStatus.ok) {
      setState(() => _result = null);
    }
  }

  Future<void> _measure() async {
    if (_running || !_ready) return;
    final c = widget.connection;
    setState(() {
      _running = true;
      _pathInterrupted = false;
      _result = null;
      _server = c.selectedNode;
      _startedAt = c.connectedSinceMs;
    });
    TrafficRateResult result;
    try {
      result = await widget.meter.measure();
    } catch (_) {
      result = const TrafficRateResult(TrafficRateStatus.unavailable);
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _result = identical(c, widget.connection)
          ? _pathInterrupted || !_sameConnection
                ? const TrafficRateResult(TrafficRateStatus.interrupted)
                : result
          : null;
    });
  }

  // Advisory display threshold only. Keep the underlying counters and rate
  // calculation unchanged, and do not infer a stall from a small sample.
  static const _quietKbit = 8;

  static String _rate(int kbit) => kbit < 1000
      ? '$kbit Кбит/с'
      : '${(kbit / 1000).toStringAsFixed(1).replaceFirst('.', ',')} Мбит/с';

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: widget.connection, builder: _panel);

  Widget _panel(BuildContext context, Widget? child) {
    final text = Theme.of(context).textTheme;
    final t = OrbitTokens.of(context);
    final current = _sameConnection ? _result : null;
    final visibleStatus =
        current?.status ??
        (_result?.status == TrafficRateStatus.interrupted
            ? TrafficRateStatus.interrupted
            : null);
    final lowActivity =
        current != null &&
        current.status == TrafficRateStatus.ok &&
        current.downKbit < _quietKbit &&
        current.upKbit < _quietKbit;
    final notice = switch (visibleStatus) {
      TrafficRateStatus.idle =>
        'За 10 секунд трафика почти не было. Это не показатель скорости VPN.',
      TrafficRateStatus.notConnected => 'Нужен подключённый VPN.',
      TrafficRateStatus.interrupted =>
        'Замер прервался. Повторите, когда VPN стабилен.',
      TrafficRateStatus.unavailable => 'Не удалось прочитать данные туннеля.',
      TrafficRateStatus.busy => 'Предыдущий замер ещё идёт.',
      _ => null,
    };

    return OrbitPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.speed_rounded, color: t.accent, size: 23),
              const SizedBox(width: 10),
              Expanded(child: Text('Трафик сейчас', style: text.titleMedium)),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Показывает, сколько данных передаётся по VPN. Это не тест скорости интернета.',
            style: text.bodySmall,
          ),
          const SizedBox(height: 12),
          if (_running) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Semantics(
              liveRegion: true,
              child: const Text(
                'Наблюдаем 10 секунд. Можно открыть видео на этом телефоне и вернуться.',
              ),
            ),
          ] else if (lowActivity)
            Semantics(
              liveRegion: true,
              child: const Text(
                'За 10 секунд было мало трафика. По этому замеру нельзя судить о скорости VPN.',
              ),
            )
          else if (current case final measured?
              when measured.status == TrafficRateStatus.ok)
            Semantics(
              liveRegion: true,
              child: Wrap(
                spacing: 18,
                runSpacing: 8,
                children: [
                  Text('Загрузка: ${_rate(measured.downKbit)}'),
                  Text('Отдача: ${_rate(measured.upKbit)}'),
                ],
              ),
            )
          else if (notice != null)
            Semantics(liveRegion: true, child: Text(notice))
          else if (!_ready)
            const Text('Подключите VPN, чтобы начать замер.')
          else
            Text(
              'Чтобы увидеть нагрузку, запустите видео или загрузку на этом телефоне.',
              style: text.bodySmall,
            ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _ready && !_running ? _measure : null,
            child: Text(
              current == null ? 'Проверить трафик' : 'Повторить замер',
            ),
          ),
        ],
      ),
    );
  }
}
