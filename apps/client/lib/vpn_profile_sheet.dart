import 'dart:async';

import 'package:flutter/material.dart';

import 'orbit_widgets.dart';
import 'region_picker.dart';
import 'ui/tokens.dart';
import 'vpn_profiles.dart';
import 'window_connection.dart';

/// One compact row, with separate targets for the list and direct creation.
class VpnProfilesRow extends StatelessWidget {
  const VpnProfilesRow({
    super.key,
    required this.controller,
    required this.store,
  });
  final WindowConnectionController controller;
  final VpnProfilesStore store;

  @override
  Widget build(BuildContext context) {
    final tokens = OrbitTokens.of(context);
    void open({bool adding = false}) {
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        enableDrag: false,
        isDismissible: false,
        showDragHandle: false,
        backgroundColor: tokens.surface1,
        constraints: const BoxConstraints(maxWidth: 520),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
        ),
        builder: (_) =>
            _ProfileSheet(controller: controller, store: store, adding: adding),
      );
    }

    return Material(
      type: MaterialType.transparency,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            flex: 3,
            child: InkWell(
              key: const ValueKey('vpn-profiles'),
              borderRadius: const BorderRadius.only(
                bottomLeft: Radius.circular(24),
              ),
              onTap: () => open(),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
                  child: Row(
                    children: [
                      Icon(Icons.tune_rounded, size: 19, color: tokens.accent),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          'Профили VPN',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 19,
                        color: tokens.textMuted,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Flexible(
            flex: 2,
            fit: FlexFit.loose,
            child: TextButton(
              key: const ValueKey('vpn-profile-add'),
              style: TextButton.styleFrom(
                backgroundColor: tokens.accent.withValues(alpha: .14),
                minimumSize: const Size(48, 36),
                tapTargetSize: MaterialTapTargetSize.padded,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
              ),
              onPressed: () => open(adding: true),
              child: const Text(
                '+ Профиль',
                semanticsLabel: 'Добавить профиль',
                textAlign: TextAlign.center,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }
}

class _ProfileSheet extends StatefulWidget {
  const _ProfileSheet({
    required this.controller,
    required this.store,
    required this.adding,
  });
  final bool adding;
  final WindowConnectionController controller;
  final VpnProfilesStore store;

  @override
  State<_ProfileSheet> createState() => _ProfileSheetState();
}

class _ProfileSheetState extends State<_ProfileSheet> {
  List<VpnConnectionProfile>? _profiles;
  VpnProfileSettings? _current;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    await _load();
    if (mounted && widget.adding && ModalRoute.of(context)?.isCurrent == true) {
      await _save();
    }
  }

  Future<VpnProfileSettings> _readCurrent() async {
    final stored = await widget.store.readSettings();
    return VpnProfileSettings(
      node: widget.controller.selectedNode ?? stored.node,
      dns: stored.dns,
      mode: stored.mode,
      packages: stored.packages,
      domains: stored.domains,
    );
  }

  Future<void> _load() => _run(() async {
    final settings = await _readCurrent();
    final list = await widget.store.read();
    if (mounted)
      setState(() {
        _current = settings;
        _profiles = list;
      });
  }, 'Не удалось прочитать профили.');

  Future<void> _run(Future<void> Function() task, String error) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await task();
    } catch (_) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final current = _profiles;
    if (_busy || current == null || current.length >= maxVpnProfiles) return;
    if (_current?.node == null) {
      setState(() => _error = 'Сначала выберите сервер на главном экране.');
      return;
    }
    if (_current?.mode == 'include' && _current!.packages.isEmpty) {
      setState(() => _error = 'Сначала выберите приложения для VPN.');
      return;
    }
    final form = GlobalKey<FormState>();
    String draft = '';
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Новый профиль'),
        scrollable: true,
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Сохраним текущий сервер, DNS и правила маршрутизации.',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              TextFormField(
                autofocus: true,
                maxLength: 24,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                  labelText: 'Название профиля',
                  hintText: 'Например, «Для работы»',
                ),
                onChanged: (value) => draft = value,
                validator: (value) {
                  try {
                    final label = VpnConnectionProfile.checkedName(value ?? '');
                    if (current.any(
                      (p) => p.name.toLowerCase() == label.toLowerCase(),
                    )) {
                      return 'Такой профиль уже есть';
                    }
                  } on FormatException {
                    return 'Введите название';
                  }
                  return null;
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate())
                Navigator.pop(ctx, draft.trim());
            },
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    if (!mounted || name == null) return;
    await _run(() async {
      final settings = await _readCurrent();
      final next = [...current, VpnConnectionProfile(name, settings)];
      await widget.store.write(next);
      if (mounted)
        setState(() {
          _current = settings;
          _profiles = next;
        });
    }, 'Не удалось сохранить профиль.');
  }

  Future<void> _delete(VpnConnectionProfile profile) async {
    if (_busy || _profiles == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить профиль?'),
        content: Text('«${profile.name}». Настройки VPN не изменятся.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _run(() async {
      final next = _profiles!.where((p) => p != profile).toList();
      await widget.store.write(next);
      if (mounted) setState(() => _profiles = next);
    }, 'Не удалось удалить профиль.');
  }

  Future<void> _apply(VpnConnectionProfile profile) => _run(
    () async {
      final controller = widget.controller;
      final navigator = Navigator.of(context);
      final messenger = ScaffoldMessenger.of(context);
      await controller.applyConnectionProfile(
        profile.settings.node,
        () => widget.store.apply(profile.settings),
      );
      if (mounted) {
        navigator.pop();
        messenger.showSnackBar(
          SnackBar(
            content: Text('Профиль «${profile.name}» выбран. VPN не запущен.'),
          ),
        );
      }
    },
    'Не удалось применить профиль. Проверьте сервер, список приложений и состояние VPN.',
  );

  String _summary(VpnProfileSettings settings) {
    final node = widget.controller.nodes
        .where((n) => n.id == settings.node)
        .firstOrNull;
    final server = node == null
        ? settings.node == null
              ? 'Без сервера'
              : 'Сервер недоступен'
        : nodeTitle(node);
    final scope = switch (settings.mode) {
      'include' => 'Только выбранные приложения (${settings.packages.length})',
      'exclude' when settings.packages.isNotEmpty =>
        'Исключения: ${settings.packages.length}',
      _ => 'Все приложения',
    };
    final dns = settings.dns.isEmpty ? '' : ' · DNS ${settings.dns}';
    return '$server\n$scope$dns';
  }

  @override
  Widget build(BuildContext context) {
    final t = OrbitTokens.of(context);
    final text = Theme.of(context).textTheme;
    return PopScope(
      canPop: !_busy,
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: widget.controller,
          builder: (context, _) {
            final canApply = widget.controller.canApplyConnectionProfile;
            final items = _profiles;
            return ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .86,
              ),
              child: ListView(
                key: const ValueKey('vpn-profiles-sheet'),
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('Профили VPN', style: text.headlineSmall),
                      ),
                      IconButton(
                        tooltip: 'Закрыть',
                        onPressed: _busy ? null : () => Navigator.pop(context),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  if (!canApply || (items != null && items.isNotEmpty))
                    Text(
                      canApply
                          ? 'Выберите профиль для следующего подключения.'
                          : 'Чтобы применить профиль, сначала отключите VPN.',
                      style: text.bodySmall,
                    ),
                  const SizedBox(height: 13),
                  if (items == null && _error == null)
                    const Center(child: CircularProgressIndicator())
                  else if (items != null && items.isEmpty)
                    OrbitPanel(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Пока нет профилей', style: text.titleMedium),
                          const SizedBox(height: 6),
                          Text(
                            'Профиль запомнит выбранный сервер, DNS и правила для приложений. Правила можно настроить в разделе «Маршрутизация».',
                            style: text.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  if (_error case final message?)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        message,
                        style: text.bodySmall?.copyWith(color: t.danger),
                      ),
                    ),
                  if (items == null && _error != null)
                    OutlinedButton(
                      onPressed: _busy ? null : _load,
                      child: const Text('Повторить'),
                    ),
                  if (items != null) ...[
                    if (items.isEmpty) const SizedBox(height: 12),
                    if (items.length >= maxVpnProfiles)
                      Text(
                        'Можно сохранить до $maxVpnProfiles профилей. Чтобы добавить новый, удалите один из списка.',
                        style: text.bodySmall,
                      )
                    else
                      FilledButton.tonalIcon(
                        onPressed: _busy ? null : _save,
                        icon: const Icon(Icons.add_rounded),
                        label: const Text(
                          'Добавить профиль',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    if (items.isNotEmpty) const SizedBox(height: 12),
                  ],
                  if (items != null)
                    for (final profile in items) ...[
                      OrbitPanel(
                        selected: profile.settings.matches(_current),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 2,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(
                                  profile.settings.matches(_current)
                                      ? Icons.check_circle_outline_rounded
                                      : Icons.bookmark_border_rounded,
                                  color: t.accent,
                                ),
                                title: Text(
                                  profile.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(_summary(profile.settings)),
                                enabled: !_busy && canApply,
                                onTap: _busy || !canApply
                                    ? null
                                    : () => unawaited(_apply(profile)),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Удалить профиль ${profile.name}',
                              onPressed: _busy
                                  ? null
                                  : () => unawaited(_delete(profile)),
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                size: 20,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
