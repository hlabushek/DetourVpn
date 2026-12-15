import 'dart:async';

import 'package:flutter/material.dart';

import 'connection.dart';
import 'country_flag.dart';
import 'native_tunnel.dart';
import 'node_choice.dart';
import 'orbit_widgets.dart';
import 'panel_servers.dart';
import 'platform_info.dart';
import 'ui/components.dart';
import 'ui/motion.dart';
import 'ui/tokens.dart';
import 'window_connection.dart';

/// "Финляндия · Хельсинки" when the country is known, otherwise the operator
/// name and region. Display only; never used for routing. Inside a country
/// group ([withCountry] false) only the city is shown.
String nodeTitle(NodeOption node, {bool withCountry = true}) {
  final place = node.city ?? node.region;
  final country = countryNames[node.countryCode];
  if (country == null) return '${node.name} · $place';
  return withCountry ? '$country · $place' : place;
}

/// Titles for a whole catalog; equal titles get the operator name appended.
Map<String, String> nodeTitles(
  List<NodeOption> nodes, {
  bool withCountry = true,
}) {
  final base = {
    for (final n in nodes) n.id: nodeTitle(n, withCountry: withCountry),
  };
  final counts = <String, int>{};
  for (final title in base.values) {
    counts[title] = (counts[title] ?? 0) + 1;
  }
  return {
    for (final n in nodes)
      n.id: counts[base[n.id]]! > 1 ? '${base[n.id]} · ${n.name}' : base[n.id]!,
  };
}

/// Manual choice and a one-shot fastest-server shortcut (ADR-211).
class RegionPickerScreen extends StatefulWidget {
  const RegionPickerScreen({super.key, required this.controller});
  final ConnectionController controller;

  static Future<void> open(
    BuildContext context,
    ConnectionController controller,
  ) {
    unawaited(controller.refreshNodes());
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RegionPickerScreen(controller: controller),
      ),
    );
  }

  @override
  State<RegionPickerScreen> createState() => _RegionPickerScreenState();
}

class _RegionPickerScreenState extends State<RegionPickerScreen> {
  bool _checkingFastest = false;
  String? _fastestNote;

  Future<void> _selectFastest() async {
    final c = widget.controller;
    if (_checkingFastest ||
        c.busy ||
        c.nodesLoading ||
        c.nodesError != null ||
        !c.nodes.any(nodeAutoEligible)) {
      return;
    }
    final catalog = c.nodes;
    setState(() {
      _checkingFastest = true;
      _fastestNote = null;
    });
    await c.measureLatency();
    if (!mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) {
      setState(() => _checkingFastest = false);
      return;
    }
    setState(() {
      _checkingFastest = false;
    });
    // A refresh, a manual selection or another operation can overlap the echo.
    if (c.busy ||
        c.nodesLoading ||
        c.nodesError != null ||
        !identical(catalog, c.nodes)) {
      setState(() => _fastestNote = 'Проверка прервалась. Попробуйте ещё раз.');
      return;
    }
    final best = fastestMeasuredNode(
      c.nodes,
      c.latencyMs,
      current: c.selectedNode,
    );
    if (best == null) {
      setState(
        () => _fastestNote = 'Не удалось измерить пинг. Можно выбрать вручную.',
      );
      return;
    }
    _select(best.id);
  }

  void _select(String? value) {
    final c = widget.controller;
    // ADR-119: picking another server while connected or connecting switches to it.
    final switching =
        c is WindowConnectionController &&
        value != null &&
        value != c.selectedNode &&
        (c.hasLease || c.busy);
    if (switching) {
      unawaited(c.switchNode(value));
    } else {
      c.selectNode(value);
    }
    if (c is WindowConnectionController &&
        (switching || c.selectedNode == value) &&
        c.native is NodePreferenceStore) {
      unawaited(_save(c.native as NodePreferenceStore, value));
    }
    Navigator.pop(context);
  }

  Future<void> _save(NodePreferenceStore store, String? selected) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await store.writeSelectedNode(selected);
    } catch (_) {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('Выбор узла не сохранён на этом устройстве'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Выберите сервер')),
    body: OrbitBackdrop(
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: widget.controller,
          builder: (context, _) => _body(context),
        ),
      ),
    ),
  );

  Widget _body(BuildContext context) {
    final c = widget.controller;
    final t = OrbitTokens.of(context);
    // ADR-119: while connected, another server is selectable and switches the tunnel.
    // Only an operation in progress locks the list.
    final locked = c.busy;
    final byCountry = <String?, List<NodeOption>>{};
    for (final node in c.nodes) {
      byCountry.putIfAbsent(node.countryCode, () => []).add(node);
    }
    final showFastest = c is WindowConnectionController && !isWindowsClient;
    final grouped =
        showFastest &&
            byCountry.keys.any((code) => parseCountryCode(code) != null) ||
        byCountry.values.any((list) => list.length > 1);
    final titles = nodeTitles(c.nodes, withCountry: !grouped);
    final fullTitles = grouped ? nodeTitles(c.nodes) : titles;

    var order = 0;
    Widget card(NodeOption node, {bool compact = false}) {
      final state = serverState(node.reason);
      final selected = c.selectedNode == node.id;
      // ADR-159: a failed refresh keeps the last loaded list selectable; the server still
      // validates the node when the lease is created.
      final enabled = !locked && node.reason == 'available';
      return OrbitAppear(
        key: ValueKey(node.id),
        index: order++,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Semantics(
            button: true,
            selected: selected,
            onTap: enabled ? () => _select(node.id) : null,
            enabled: enabled,
            label: '${fullTitles[node.id]}, ${nodeMessage(node.reason)}',
            excludeSemantics: true,
            child: Opacity(
              opacity: enabled || selected ? 1 : .55,
              child: _SelectionHighlight(
                selected: selected,
                child: OrbitPanel(
                  padding: EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: compact ? 12 : 16,
                  ),
                  onTap: enabled ? () => _select(node.id) : null,
                  child: Row(
                    children: [
                      CountryFlag(node.countryCode, width: 36),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              titles[node.id]!,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 16,
                              runSpacing: 4,
                              children: [
                                StateLabel(
                                  label: state.label,
                                  color: state.color(t),
                                ),
                                if (node.probeHost != null)
                                  LatencyLabel(
                                    ms: c.latencyMs[node.id],
                                    measuring:
                                        c.latencyMeasuring &&
                                        !c.latencyMs.containsKey(node.id),
                                  ),
                              ],
                            ),
                            // ADR-115: a panel server is labelled; on Android it says why not.
                            if (node.isPanel) ...[
                              const SizedBox(height: 4),
                              Text(
                                node.reason == panelUnsupportedReason
                                    ? panelServerUnsupportedAndroid
                                    : panelServerLabel,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (selected)
                        Container(
                          width: 26,
                          height: 26,
                          decoration: BoxDecoration(
                            color: t.accent,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.check, size: 18, color: t.onAccent),
                        )
                      else if (enabled)
                        Icon(Icons.chevron_right_rounded, color: t.textMuted),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final empty = !c.nodesLoading && c.nodes.isEmpty && c.nodesError == null;
    return RefreshIndicator(
      onRefresh: c.refreshNodes,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          if (showFastest)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: _FastestCard(
                checking: _checkingFastest,
                caption: switch (c) {
                  _ when _checkingFastest => 'Сравниваем пинг…',
                  _ when c.nodesLoading => 'Загружаем серверы…',
                  _ when c.nodesError != null => 'Сначала обновите список',
                  _ when !c.nodes.any(nodeAutoEligible) =>
                    'Нет доступных серверов',
                  _ => _fastestNote ?? 'По пингу среди всех стран',
                },
                onTap:
                    locked ||
                        _checkingFastest ||
                        c.nodesLoading ||
                        c.nodesError != null ||
                        !c.nodes.any(nodeAutoEligible)
                    ? null
                    : () => unawaited(_selectFastest()),
              ),
            )
          else if (!empty)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text(
                'Подключение будет выполнено к выбранному серверу',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (c.busy)
            const Padding(
              padding: EdgeInsets.only(bottom: 16),
              child: OrbitNotice(
                text: 'Дождитесь завершения подключения или отключения.',
              ),
            )
          else if (c.hasLease)
            const Padding(
              padding: EdgeInsets.only(bottom: 16),
              child: OrbitNotice(
                text: 'Выбор другого сервера переподключит VPN к нему.',
              ),
            ),
          if (c.nodesError != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: OrbitNotice(
                key: const ValueKey('nodes-stale-notice'),
                text: c.nodes.isEmpty
                    ? 'Не удалось загрузить список серверов. Потяните вниз, чтобы повторить.'
                    : 'Список не обновился: показан последний загруженный, статусы могли устареть.',
              ),
            ),
          if (c is! WindowConnectionController)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _SelectionHighlight(
                selected: c.selectedNode == null,
                child: OrbitPanel(
                  onTap: locked ? null : () => _select(null),
                  child: Row(
                    children: [
                      Icon(Icons.public, color: t.accent, size: 28),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Text(
                          'Первый доступный узел',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (grouped)
            for (final entry in byCountry.entries) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 8, 4, 12),
                child: Text.rich(
                  TextSpan(
                    text: countryNames[entry.key] ?? entry.key ?? 'Другие',
                    style: Theme.of(context).textTheme.titleMedium,
                    children: [
                      TextSpan(
                        text: ' · ${_servers(entry.value.length)}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ),
              for (final node in entry.value) card(node, compact: true),
            ]
          else
            for (final node in c.nodes) card(node),
          if (c.nodesLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: LinearProgressIndicator(),
            ),
          if (empty) ...[
            const SizedBox(height: 16),
            OrbitBlob(
              height: 200,
              child: Icon(Icons.dns_outlined, size: 48, color: t.accent),
            ),
            const SizedBox(height: 16),
            Text(
              'Серверы пока не настроены.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            Text(
              'Обновите список позже',
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: t.accent),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            'Доступность по данным агента. Пинг измеряется с этого устройства до сервера; скорость не измеряется.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (c.nodesUpdatedAt != null)
            Text(
              'Проверка: ${c.nodesUpdatedAt!.toLocal().toString().substring(0, 19)}',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: c.nodesLoading || c.latencyMeasuring
                ? null
                : c.refreshNodes,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Обновить список и пинг'),
          ),
        ],
      ),
    );
  }

  static String _servers(int n) {
    final mod10 = n % 10, mod100 = n % 100;
    if (mod10 == 1 && mod100 != 11) return '$n сервер';
    if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) {
      return '$n сервера';
    }
    return '$n серверов';
  }
}

/// One full-width Soft Orbit card above the country list.
class _FastestCard extends StatelessWidget {
  const _FastestCard({
    required this.checking,
    required this.caption,
    this.onTap,
  });
  final bool checking;
  final String caption;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = OrbitTokens.of(context);
    final styles = Theme.of(context).textTheme;
    return OrbitPanel(
      key: const ValueKey('fastest-server'),
      tone: t.accent,
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: Stack(
        children: [
          Positioned(
            right: -24,
            top: -36,
            child: IgnorePointer(
              child: Container(
                width: 122,
                height: 122,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: t.accent.withValues(alpha: .16)),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: t.accent.withValues(alpha: .20)),
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
            child: Row(
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: t.accent.withValues(alpha: .17),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.bolt_rounded, size: 25, color: t.accent),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Самый быстрый сервер', style: styles.titleMedium),
                      const SizedBox(height: 3),
                      Semantics(
                        liveRegion: true,
                        child: Text(caption, style: styles.bodySmall),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (checking)
                  SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: t.accent,
                    ),
                  )
                else
                  Icon(
                    Icons.chevron_right_rounded,
                    color: onTap == null ? t.textMuted : t.accent,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Only paint animates: focus, actions, and the check are always current.
class _SelectionHighlight extends StatelessWidget {
  const _SelectionHighlight({required this.selected, required this.child});

  final bool selected;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = OrbitTokens.of(context);
    return Stack(
      fit: StackFit.passthrough,
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedContainer(
              key: const ValueKey('region-selection-highlight'),
              duration: OrbitMotion.of(context, OrbitMotion.fast),
              curve: OrbitMotion.emphasized,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(OrbitTokens.radiusL),
                border: Border.all(
                  color: t.accent.withValues(alpha: selected ? 1 : 0),
                  width: 1.5,
                ),
                color: t.accent.withValues(alpha: selected ? .07 : 0),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
