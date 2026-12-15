import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'connection.dart';
import 'connection_status.dart';
import 'country_flag.dart';
import 'diagnostic_report.dart';
import 'orbit_widgets.dart';
import 'primary_action.dart';
import 'quota.dart';
import 'quota_screen.dart';
import 'region_picker.dart';
import 'ui/components.dart';
import 'ui/glass_nav.dart';
import 'ui/motion.dart';
import 'ui/orbit_sprite.dart';
import 'ui/tokens.dart';
import 'vpn_profile_sheet.dart';
import 'vpn_profiles.dart';
import 'window_connection.dart';

/// VPN tab: status, orbit, the single connect/disconnect action, region and a
/// compact balance. Presentation only; all decisions stay in the controller.
class ConnectionScreen extends StatelessWidget {
  const ConnectionScreen({
    super.key,
    required this.controller,
    required this.onSignOut,
    this.onOpenTraffic,
    this.profiles,
  });
  final ConnectionController controller;
  final VpnProfilesStore? profiles;

  // ADR-193: the update banner moved out of this screen to the app-wide slot under the app
  // bar (update_ui.dart), so it is visible on every tab.
  final Future<void> Function() onSignOut;

  /// Switches to the Traffic tab. Without it (standalone use) the traffic
  /// screen is pushed instead.
  final VoidCallback? onOpenTraffic;

  void _openTraffic(BuildContext context) {
    unawaited(controller.refreshQuota());
    if (onOpenTraffic != null) {
      onOpenTraffic!();
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => QuotaScreen(controller: controller.quota),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final c = controller;
      final t = OrbitTokens.of(context);
      final text = Theme.of(context).textTheme;
      // ADR-192: one decision for the status, the orbit and both controls (the bottom
      // button and the orbit share `primary`, `runPrimary` and the same gate), so the
      // picture, the text and the action cannot disagree or double-fire.
      final view = resolveHomeView(
        phase: c.phase,
        busy: c.busy,
        disconnecting: c.disconnecting,
        hasLease: c.hasLease,
        remotePending: c.remotePending,
        canRetryClose: c is WindowConnectionController,
        recoveringAfterDrop:
            c is WindowConnectionController && c.recoveringAfterDrop,
        checkingClose: c is WindowConnectionController && c.checkingClose,
        error: c.error,
      );
      final title = view.title;
      final orbit = view.orbit(hasError: c.error != null);
      final orbitCue = switch (view.state) {
        HomeState.connecting when c.phase == ConnectionPhase.connecting =>
          OrbitMotionCue.waiting,
        HomeState.connected => OrbitMotionCue.confirmed,
        _ => OrbitMotionCue.quiet,
      };
      final chosen = c.nodes.where((n) => n.id == c.selectedNode).firstOrNull;
      final q = c.quota.snapshot;
      // ADR-162: a lease on offline grace is shown as degraded, with the time left.
      final degraded = c is WindowConnectionController && c.offlineGrace;
      final subtitle = switch (view.state) {
        HomeState.connected when c.error == null && !degraded =>
          'VPN активен на этом устройстве',
        HomeState.disconnecting =>
          'VPN выключается, подключение закрывается на сервере',
        // ADR-154: a tap that waits for a running check keeps the old phase and text.
        HomeState.connecting when c.phase != ConnectionPhase.connecting =>
          'Проверяется текущее состояние VPN',
        HomeState.recoveryWait =>
          c.remotePending
              ? 'VPN не подключён. После закрытия прошлого подключения на сервере попробуем снова.'
              : 'VPN не подключён. Повторим попытку автоматически.',
        HomeState.closing => 'VPN на телефоне выключен',
        // ADR-192 decision B: the subtitle names the step the button offers.
        HomeState.failed || HomeState.disconnected
            when view.action == PrimaryAction.signIn =>
          'VPN не подключён. Нужно войти снова',
        HomeState.failed || HomeState.disconnected
            when view.action == PrimaryAction.openTraffic =>
          'VPN не подключён: недостаточно трафика',
        // The controller's text may still describe the step that failed; the cause is below.
        HomeState.failed when c.error != null =>
          'VPN не подключён. Причина указана ниже',
        HomeState.stopNeeded =>
          'VPN мог остаться включённым. Нажмите «Отключить VPN»',
        _ => c.detail,
      };
      final primary = view.action;
      void runPrimary() => PrimaryActionGate.shared.dispatch(
        primary,
        connect: c.connect,
        disconnect: c.disconnect,
        cancel: c.disconnect,
        retry: c is WindowConnectionController ? c.retryRevoke : null,
        // Decision B: the existing sign-out path (to the login screen) and Traffic tab.
        signIn: onSignOut,
        openTraffic: () async => _openTraffic(context),
      );

      final Widget action;
      final String actionKey;
      final label = Text(view.label, textAlign: TextAlign.center);
      switch (primary) {
        case PrimaryAction.none:
          actionKey = 'wait';
          action = FilledButton(onPressed: null, child: label);
        case PrimaryAction.retryRevoke:
          // ADR-145 (2.5): retry the server close now instead of a disabled button.
          actionKey = 'retry-revoke';
          action = FilledButton(onPressed: runPrimary, child: label);
        case PrimaryAction.cancel:
          actionKey = 'cancel';
          action = OutlinedButton(
            style: dangerOutlined(context),
            onPressed: runPrimary,
            child: label,
          );
        case PrimaryAction.disconnect:
          actionKey = 'disconnect';
          action = FilledButton(onPressed: runPrimary, child: label);
        case PrimaryAction.connect:
          actionKey = 'connect';
          action = FilledButton(onPressed: runPrimary, child: label);
        case PrimaryAction.signIn:
          actionKey = 'sign-in';
          action = FilledButton(onPressed: runPrimary, child: label);
        case PrimaryAction.openTraffic:
          actionKey = 'open-traffic';
          action = FilledButton(onPressed: runPrimary, child: label);
      }

      return RefreshIndicator(
        onRefresh: () async {
          await c.refresh();
          await c.refreshQuota();
          await c.refreshNodes();
        },
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            32 + GlassNavInset.of(context),
          ),
          children: [
            Semantics(
              liveRegion: true,
              child: OrbitSwitcher(
                child: Column(
                  key: ValueKey('$title|$subtitle'),
                  children: [
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: text.headlineMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      subtitle,
                      textAlign: TextAlign.center,
                      style: text.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: ConnectionLiveStatus(controller: c),
            ),
            const SizedBox(height: 8),
            // Second tap target for the same action as the bottom button. No ripple,
            // no label: the artwork looks the same. Disabled when the button is disabled.
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: primary == PrimaryAction.none ? null : runPrimary,
              child: OrbitBlob(state: orbit, height: 290, motionCue: orbitCue),
            ),
            const SizedBox(height: 16),
            OrbitSwitcher(
              duration: OrbitMotion.fast,
              offset: 0,
              alignment: Alignment.center,
              child: SizedBox(
                key: ValueKey(actionKey),
                width: double.infinity,
                child: action,
              ),
            ),
            const SizedBox(height: 16),
            OrbitAppear(
              index: 1,
              child: _ServerRow(
                serverId: c.selectedNode,
                leading: chosen == null
                    ? const IconTile(Icons.public)
                    : CountryFlag(chosen.countryCode, width: 40),
                title: chosen == null
                    ? (c is WindowConnectionController
                          ? 'Выберите сервер'
                          : 'Первый доступный узел')
                    : nodeTitles(c.nodes)[chosen.id]!,
                onTap: () => RegionPickerScreen.open(context, c),
                footer: c is WindowConnectionController && profiles != null
                    ? VpnProfilesRow(controller: c, store: profiles!)
                    : null,
                trailing: chosen?.probeHost == null
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          LatencyLabel(
                            ms: c.latencyMs[chosen!.id],
                            measuring:
                                c.latencyMeasuring &&
                                !c.latencyMs.containsKey(chosen.id),
                          ),
                          IconButton(
                            tooltip: 'Обновить пинг',
                            onPressed: c.latencyMeasuring
                                ? null
                                : c.measureLatency,
                            icon: const Icon(Icons.refresh_rounded),
                          ),
                        ],
                      ),
              ),
            ),
            const SizedBox(height: 12),
            OrbitAppear(
              index: 2,
              child: OrbitPanel(
                onTap: () => _openTraffic(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Осталось трафика',
                            style: text.bodySmall,
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, color: t.textMuted),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.end,
                      spacing: 8,
                      children: [
                        Text(
                          q == null ? 'Нет данных' : compactBytes(q.available),
                          style: text.headlineMedium,
                        ),
                        if (q != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              'из ${compactBytes(q.granted)}',
                              style: text.bodySmall,
                            ),
                          ),
                      ],
                    ),
                    if (q != null) ...[
                      const SizedBox(height: 12),
                      Semantics(
                        label: 'Точный остаток: ${byteText(q.available)}',
                        child: UsageBar(
                          value: q.granted == 0 ? 0 : q.available / q.granted,
                        ),
                      ),
                    ],
                    if (c.quotaStale && q != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Данные устарели. Обновите остаток.',
                        style: text.bodySmall?.copyWith(color: t.warning),
                      ),
                    ],
                    if (c.quota.error != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Не удалось обновить баланс. Показаны последние доступные данные.',
                        style: text.bodySmall?.copyWith(color: t.warning),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // ADR-139: Always-on VPN status, only when native reported it off or in Lockdown.
            if (alwaysOnHint(c.alwaysOnStatus) case final hint?) ...[
              const SizedBox(height: 16),
              OrbitNotice(text: hint),
            ],
            if (c.error != null) ...[
              const SizedBox(height: 16),
              OrbitNotice(
                danger: view.state != HomeState.recoveryWait,
                text: view.state == HomeState.recoveryWait
                    ? (c is WindowConnectionController &&
                              c.revokeErrorCode != null
                          ? 'Сервер пока не подтвердил закрытие. Проверим ещё раз автоматически.'
                          : 'Прошлое подключение прервалось.')
                    : c is WindowConnectionController && c.checkingClose
                    ? messageFor('native_state_unknown')
                    : messageFor(c.error!),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (diagnosticErrorDetails(
                          c.error,
                          c.diagnosticStage,
                          debugBuild: kDebugMode,
                        )
                        case final details?)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(details, style: text.bodySmall),
                      ),
                    DiagnosticReportButton(
                      error: c.error!,
                      stage: c.diagnosticStage,
                      handshake: c.diagnosticHandshake,
                      handshakeAge: c.diagnosticHandshakeAge,
                      window: c.diagnosticWindow,
                      networkChange: c.diagnosticNetworkChange,
                    ),
                  ],
                ),
              ),
            ],
            if (c.remotePending && view.state == HomeState.closing) ...[
              const SizedBox(height: 16),
              OrbitNotice(
                text: 'Сервер ещё не подтвердил закрытие прошлого подключения.',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 8),
                    Text(
                      c.phase == ConnectionPhase.failed
                          ? 'VPN на телефоне остановлен после ошибки. Сервер ещё подтверждает закрытие этой попытки; подключение станет доступно после подтверждения.'
                          : 'Дождитесь подтверждения закрытия соединения. При потере счётчиков резерв удерживается до операторской сверки.',
                      style: text.bodySmall,
                    ),
                    if (c is! WindowConnectionController)
                      TextButton(
                        onPressed: c.canRecover ? c.recoverExpired : null,
                        child: const Text(
                          'Завершить истёкший lease со списанием резерва',
                        ),
                      ),
                    // ADR-145 (2.5): give up waiting here; the next connect revokes it again.
                    if (c is WindowConnectionController) ...[
                      const SizedBox(height: 8),
                      Text(
                        '«Сбросить» выключает VPN и снимает ожидание в приложении. При следующем подключении приложение снова попросит сервер закрыть старое.',
                        style: text.bodySmall,
                      ),
                      TextButton(
                        key: const ValueKey('force-reset'),
                        onPressed: c.busy ? null : c.forceReset,
                        child: const Text('Сбросить'),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      );
    },
  );
}

/// The button and its focus stay in place. Animate only the new identity,
/// never a cloned outgoing button or a duplicate accessible server name.
class _ServerRow extends StatefulWidget {
  const _ServerRow({
    required this.serverId,
    required this.leading,
    required this.title,
    required this.onTap,
    this.trailing,
    this.footer,
  });

  final String? serverId;
  final Widget leading;
  final String title;
  final VoidCallback onTap;
  final Widget? trailing;
  final Widget? footer;

  @override
  State<_ServerRow> createState() => _ServerRowState();
}

class _ServerRowState extends State<_ServerRow>
    with SingleTickerProviderStateMixin {
  late final _identity = AnimationController(
    vsync: this,
    duration: OrbitMotion.fast,
    value: 1,
  );
  late final _opacity = _identity
      .drive(CurveTween(curve: OrbitMotion.emphasized))
      .drive(Tween<double>(begin: .68, end: 1));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (OrbitMotion.reduced(context)) _identity.value = 1;
  }

  @override
  void didUpdateWidget(covariant _ServerRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId &&
        !OrbitMotion.reduced(context)) {
      _identity.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _identity.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const padding = EdgeInsets.symmetric(horizontal: 16, vertical: 14);
    final row = Row(
      children: [
        FadeTransition(opacity: _opacity, child: widget.leading),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              FadeTransition(
                opacity: _opacity,
                child: Text(
                  widget.title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                'Сменить регион',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        widget.trailing ??
            Icon(
              Icons.chevron_right_rounded,
              color: OrbitTokens.of(context).textMuted,
            ),
      ],
    );
    final footer = widget.footer;
    if (footer == null) {
      return OrbitPanel(padding: padding, onTap: widget.onTap, child: row);
    }
    return OrbitPanel(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(24),
              ),
              onTap: widget.onTap,
              child: Padding(padding: padding, child: row),
            ),
          ),
          Divider(height: 1, color: OrbitTokens.of(context).outline),
          footer,
        ],
      ),
    );
  }
}
