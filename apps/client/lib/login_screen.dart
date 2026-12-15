import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'auth_replay_probe.dart';
import 'connection.dart';
import 'native_tunnel.dart';
import 'orbit_widgets.dart';
import 'ui/components.dart';
import 'ui/motion.dart';
import 'ui/tokens.dart';

enum _LoginMode { welcome, telegram, code }

const _telegramCodeLength = 8;
final _telegramCodePattern = RegExp(r'^[0-9]{8}$');

/// Welcome → Telegram sign-in or a one-time device code (ADR-093).
/// The request logic is unchanged; only the layout is split into steps.
class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.api,
    required this.native,
    required this.onSignedIn,
  });
  final Api api;
  final NativeTunnel native;
  final VoidCallback onSignedIn;
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final code = TextEditingController();
  final linkCode = TextEditingController();
  _LoginMode mode = _LoginMode.welcome;
  Map<String, dynamic>? challenge;
  bool working = false;
  bool accepted = false;
  bool restoringChallenge = true;
  int _rejectionRevision = 0;
  String? error;

  @override
  void initState() {
    super.initState();
    unawaited(_restoreChallenge());
  }

  Map<String, dynamic>? _validChallenge(Map<String, dynamic>? value) {
    if (value == null) return null;
    final requestId = value['request_id'];
    final verifier = value['verifier'];
    final botUrl = value['bot_url'];
    final expiresAt = value['expires_at'];
    if (requestId is! String ||
        !RegExp(
          r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$',
        ).hasMatch(requestId) ||
        verifier is! String ||
        verifier.isEmpty ||
        verifier.length > 128 ||
        botUrl is! String ||
        expiresAt is! String) {
      return null;
    }
    final uri = Uri.tryParse(botUrl);
    final expiry = DateTime.tryParse(expiresAt)?.toUtc();
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 't.me' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        expiry == null ||
        !expiry.isAfter(DateTime.now().toUtc())) {
      return null;
    }
    return {
      'request_id': requestId,
      'verifier': verifier,
      'bot_url': botUrl,
      'expires_at': expiry.toIso8601String(),
    };
  }

  Future<void> _restoreChallenge() async {
    try {
      final saved = await widget.api.readPendingLogin();
      final restored = _validChallenge(saved);
      if (restored != null) {
        challenge = restored;
        mode = _LoginMode.telegram;
      } else if (saved != null) {
        await widget.api.writePendingLogin(null);
        error =
            'Сохранённая попытка входа больше недействительна. Запросите новый код.';
      }
    } catch (_) {
      error = 'Не удалось восстановить попытку входа. Запросите новый код.';
    } finally {
      if (mounted) setState(() => restoringChallenge = false);
    }
  }

  Future<void> perform(Future<void> Function() action) async {
    if (working) return;
    setState(() {
      working = true;
      error = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted)
        setState(
          () => error = messageFor(e is ClientError ? e.code : 'login_failed'),
        );
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  @override
  void dispose() {
    code.clear();
    code.dispose();
    linkCode.clear();
    linkCode.dispose();
    challenge = null;
    super.dispose();
  }

  Future<void> _start() => perform(() async {
    final value = await widget.api.call('POST', '/api/v1/auth/start');
    final pending = _validChallenge(value);
    if (pending == null) throw const ClientError('invalid_response');
    await widget.api.writePendingLogin(pending);
    code.clear();
    if (mounted) {
      setState(() {
        challenge = pending;
        mode = _LoginMode.telegram;
      });
    }
  });

  Future<void> _verify() => perform(() async {
    final enteredCode = code.text;
    if (!_telegramCodePattern.hasMatch(enteredCode) || challenge == null)
      return;
    final dialogContext = context;
    final request = <String, dynamic>{
      'request_id': challenge!['request_id'],
      'verifier': challenge!['verifier'],
      'code': enteredCode,
    };
    final Map<String, dynamic> value;
    try {
      value = await widget.api.call('POST', '/api/v1/auth/verify', request);
    } on ClientError catch (failure) {
      if (failure.code != 'invalid_login') rethrow;
      // Do not distinguish a wrong code from an expired or consumed attempt.
      if (mounted) {
        setState(() {
          error = 'Код не принят. Проверьте его или запросите новый.';
          if (code.text == enteredCode) _rejectionRevision++;
        });
      }
      return;
    }
    final probeResult = i026DuplicateOtpProbeEnabled
        ? await probeDuplicateOtpReplay(widget.api, request, value)
        : null;
    await widget.api.writePendingLogin(null);
    await widget.api.acceptSession(value);
    code.clear();
    challenge = null;
    if (probeResult != null && dialogContext.mounted) {
      final message = switch (probeResult) {
        DuplicateOtpReplayResult.rejected =>
          'Проверка пройдена: сервер отклонил повторное использование OTP.',
        DuplicateOtpReplayResult.accepted =>
          'ОШИБКА БЕЗОПАСНОСТИ: сервер принял OTP повторно. Вторичная сессия отозвана; друзей пока не приглашать.',
        DuplicateOtpReplayResult.inconclusive =>
          'Проверка не завершена: ответ на повторный запрос не удалось подтвердить.',
        DuplicateOtpReplayResult.cleanupFailed =>
          'Проверка не завершена: не удалось подтвердить отзыв повторной сессии.',
      };
      await showDialog<void>(
        context: dialogContext,
        builder: (context) => AlertDialog(
          title: const Text('Проверка повторного OTP'),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Продолжить'),
            ),
          ],
        ),
      );
    }
    widget.onSignedIn();
  });

  Future<void> _redeem() => perform(() async {
    final value = await widget.api.call('POST', '/api/v1/auth/link/redeem', {
      'code': linkCode.text.trim(),
    });
    await widget.api.writePendingLogin(null);
    await widget.api.acceptSession(value);
    linkCode.clear();
    widget.onSignedIn();
  });

  Widget _step(BuildContext context, String title, String subtitle) {
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: IconButton(
            tooltip: 'Назад',
            onPressed: working
                ? null
                : () => setState(() {
                    mode = _LoginMode.welcome;
                    error = null;
                  }),
            icon: const Icon(Icons.arrow_back_rounded),
          ),
        ),
        const SizedBox(height: 8),
        Text(title, textAlign: TextAlign.center, style: text.headlineSmall),
        const SizedBox(height: 8),
        Text(subtitle, textAlign: TextAlign.center, style: text.bodySmall),
        const SizedBox(height: 24),
      ],
    );
  }

  List<Widget> _welcome(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return [
      OrbitBlob(
        artworkPalette: OrbitState.connected,
        height: 260,
        child: Text(
          'Добро\nпожаловать',
          textAlign: TextAlign.center,
          style: text.headlineMedium,
        ),
      ),
      Text(
        'Войдите через Telegram. Ключ устройства создаётся на этом телефоне.',
        textAlign: TextAlign.center,
        style: text.bodyMedium,
      ),
      const SizedBox(height: 16),
      // Beta notice (docs/beta-privacy-notice.md): consent is per sign-in, nothing is stored.
      Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: const Key('consent-check'),
          onTap: working ? null : () => setState(() => accepted = !accepted),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Checkbox(
                value: accepted,
                onChanged: working
                    ? null
                    : (value) => setState(() => accepted = value ?? false),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    'Это закрытая бета без гарантий. Сервер хранит ваш Telegram-ID, '
                    'устройства и расход трафика, а адрес подключения может попасть в '
                    'технические журналы до 7 дней. Сайты и DNS не собираются.',
                    style: text.bodySmall,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 8),
      ..._errorSlot(),
      FilledButton.icon(
        onPressed: working || restoringChallenge
            ? null
            : challenge != null
            ? () => setState(() => mode = _LoginMode.telegram)
            : accepted
            ? _start
            : null,
        icon: const Icon(Icons.send_rounded),
        label: Text(
          restoringChallenge
              ? 'Восстановление входа…'
              : challenge == null
              ? 'Войти через Telegram'
              : 'Продолжить вход',
        ),
      ),
      const SizedBox(height: 8),
      TextButton(
        key: const Key('link-code-open'),
        onPressed: working || !accepted
            ? null
            : () => setState(() {
                mode = _LoginMode.code;
                error = null;
              }),
        child: const Text('У меня есть код устройства'),
      ),
      const SizedBox(height: 24),
      Text(
        'Android запросит разрешение VPN только после нажатия «Подключить». '
        'Доступ зависит от подписки, квоты и готовности узла. '
        'Ключ устройства и сессия зашифрованы с помощью Android Keystore; '
        'просмотренные сайты и DNS-запросы не отправляются в API приложения.',
        textAlign: TextAlign.center,
        style: text.bodySmall,
      ),
    ];
  }

  List<Widget> _telegram(BuildContext context) {
    final t = OrbitTokens.of(context);
    final text = Theme.of(context).textTheme;
    return [
      _step(
        context,
        'Вход через Telegram',
        'Откройте бота, нажмите Start и введите полученный код.',
      ),
      OrbitPanel(
        selected: true,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        onTap: working
            ? null
            : () => perform(
                () => widget.native.openLogin(challenge!['bot_url'] as String),
              ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Color(0xff2aabee),
              ),
              child: const Icon(
                Icons.send_rounded,
                color: Colors.white,
                size: 20,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Text('Открыть бота в Telegram', style: text.titleMedium),
            ),
            Icon(Icons.open_in_new_rounded, color: t.textMuted, size: 20),
          ],
        ),
      ),
      const SizedBox(height: 24),
      _TelegramCodeField(
        controller: code,
        rejectionRevision: _rejectionRevision,
      ),
      const SizedBox(height: 8),
      ..._errorSlot(),
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: code,
        builder: (context, value, child) => FilledButton(
          onPressed: working || !_telegramCodePattern.hasMatch(value.text)
              ? null
              : _verify,
          child: child,
        ),
        child: const Text('Подтвердить вход'),
      ),
      const SizedBox(height: 16),
      Row(
        children: [
          Icon(Icons.info_outline, size: 18, color: t.textMuted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Не отправляйте код в чат поддержки.',
              style: text.bodySmall,
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      TextButton(
        onPressed: working || restoringChallenge ? null : _start,
        child: const Text('Получить новый код входа'),
      ),
    ];
  }

  List<Widget> _code(BuildContext context) => [
    _step(
      context,
      'Вход по коду',
      'Введите одноразовый код, который передал владелец аккаунта. '
          'Устройство подключится как гостевое: оно пользуется VPN за счёт трафика владельца, '
          'но не управляет аккаунтом.',
    ),
    TextField(
      key: const Key('link-code-field'),
      controller: linkCode,
      autocorrect: false,
      enableSuggestions: false,
      textCapitalization: TextCapitalization.characters,
      maxLength: 32,
      style: Theme.of(context).textTheme.titleLarge?.copyWith(letterSpacing: 3),
      decoration: const InputDecoration(
        labelText: 'Код устройства',
        hintText: 'XXXX-XXXX',
      ),
    ),
    const SizedBox(height: 8),
    ..._errorSlot(),
    FilledButton(
      key: const Key('link-code-submit'),
      onPressed: working ? null : _redeem,
      child: const Text('Подключить это устройство'),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final shown = mode == _LoginMode.telegram && challenge == null
        ? _LoginMode.welcome
        : mode;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
      children: [
        OrbitSwitcher(
          offset: .04,
          child: Column(
            key: ValueKey(shown),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: switch (shown) {
              _LoginMode.welcome => _welcome(context),
              _LoginMode.telegram => _telegram(context),
              _LoginMode.code => _code(context),
            },
          ),
        ),
        if (working || restoringChallenge)
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: LinearProgressIndicator(),
          ),
      ],
    );
  }

  /// Errors sit right above the step's main action so they stay in view.
  List<Widget> _errorSlot() => [
    if (error != null) ...[
      OrbitNotice(danger: true, text: error!),
      const SizedBox(height: 16),
    ],
  ];
}

/// A single real editable owns focus, input, selection, and the paste menu.
/// The boxes only paint fill/selection state; they never contain the digits.
class _TelegramCodeField extends StatefulWidget {
  const _TelegramCodeField({
    required this.controller,
    required this.rejectionRevision,
  });

  final TextEditingController controller;
  final int rejectionRevision;

  @override
  State<_TelegramCodeField> createState() => _TelegramCodeFieldState();
}

class _TelegramCodeFieldState extends State<_TelegramCodeField>
    with SingleTickerProviderStateMixin {
  final _focus = FocusNode();
  late final _rejection = AnimationController(
    vsync: this,
    value: 1,
    duration: const Duration(milliseconds: 320),
  );
  bool _motionAllowed = false;
  static const _label = 'Код из Telegram';
  static const _mask = '•';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motionAllowed =
        !OrbitMotion.reduced(context) && TickerMode.valuesOf(context).enabled;
    if (!_motionAllowed && _rejection.isAnimating) _rejection.value = 1;
  }

  @override
  void didUpdateWidget(_TelegramCodeField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_motionAllowed &&
        oldWidget.rejectionRevision != widget.rejectionRevision) {
      _rejection.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _rejection.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final textStyle = theme.textTheme.bodyMedium!.copyWith(
      color: Colors.transparent,
      fontSize: 14,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(child: Text(_label, style: theme.textTheme.bodySmall)),
        const SizedBox(height: 8),
        Directionality(
          textDirection: TextDirection.ltr,
          child: LayoutBuilder(
            builder: (context, constraints) {
              const gap = 4.0;
              final width =
                  (constraints.maxWidth - (_telegramCodeLength - 1) * gap) /
                  _telegramCodeLength;
              final glyph = TextPainter(
                text: TextSpan(text: _mask, style: textStyle),
                textDirection: TextDirection.ltr,
                textScaler: MediaQuery.textScalerOf(context),
              )..layout();
              final pitch = width + gap;
              final spacing = (pitch - glyph.width)
                  .clamp(0.0, double.infinity)
                  .toDouble();
              glyph.dispose();
              return SizedBox(
                height: 52,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: ExcludeSemantics(
                        child: IgnorePointer(
                          child: ListenableBuilder(
                            listenable: Listenable.merge([
                              _focus,
                              widget.controller,
                            ]),
                            builder: (context, _) {
                              final value = widget.controller.value;
                              final cursor =
                                  (value.selection.isValid
                                          ? value.selection.extentOffset
                                          : value.text.length)
                                      .clamp(0, _telegramCodeLength - 1);
                              return Row(
                                children: [
                                  for (
                                    var index = 0;
                                    index < _telegramCodeLength;
                                    index++
                                  ) ...[
                                    if (index != 0) const SizedBox(width: gap),
                                    Expanded(
                                      child: AnimatedContainer(
                                        key: ValueKey(
                                          'telegram-code-box-$index',
                                        ),
                                        duration: OrbitMotion.of(
                                          context,
                                          const Duration(milliseconds: 120),
                                        ),
                                        curve: Curves.easeOutCubic,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color:
                                              _focus.hasFocus && cursor == index
                                              ? Color.alphaBlend(
                                                  theme.colorScheme.primary
                                                      .withValues(alpha: .10),
                                                  theme.colorScheme.surface,
                                                )
                                              : theme.colorScheme.surface,
                                          borderRadius: BorderRadius.circular(
                                            9,
                                          ),
                                          border: Border.all(
                                            color:
                                                _focus.hasFocus &&
                                                    cursor == index
                                                ? theme.colorScheme.primary
                                                : theme.colorScheme.outline,
                                            width:
                                                _focus.hasFocus &&
                                                    cursor == index
                                                ? 2
                                                : 1,
                                          ),
                                        ),
                                        child: index < value.text.length
                                            ? Icon(
                                                Icons.circle,
                                                size: 8,
                                                color:
                                                    theme.colorScheme.onSurface,
                                              )
                                            : null,
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                    Positioned.fill(
                      child: TextField(
                        key: const Key('telegram-code-field'),
                        controller: widget.controller,
                        focusNode: _focus,
                        obscureText: true,
                        obscuringCharacter: _mask,
                        autocorrect: false,
                        enableSuggestions: false,
                        showCursor: false,
                        onChanged: (_) {
                          if (_rejection.isAnimating) _rejection.value = 1;
                        },
                        style: textStyle.copyWith(letterSpacing: spacing),
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(RegExp(r'[0-9]')),
                          LengthLimitingTextInputFormatter(
                            _telegramCodeLength,
                            maxLengthEnforcement: MaxLengthEnforcement.enforced,
                          ),
                        ],
                        decoration: const InputDecoration(
                          labelText: _label,
                          floatingLabelBehavior: FloatingLabelBehavior.never,
                          labelStyle: TextStyle(color: Colors.transparent),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                    Positioned.fill(
                      child: IgnorePointer(
                        child: ExcludeSemantics(
                          child: AnimatedBuilder(
                            animation: _rejection,
                            builder: (context, _) {
                              final time = _rejection.value;
                              if (time == 0 || time == 1) {
                                return const SizedBox.expand();
                              }
                              const peak = .24;
                              final strength = time < peak
                                  ? time / peak
                                  : Curves.easeOut.transform(
                                      (1 - time) / (1 - peak),
                                    );
                              return DecoratedBox(
                                key: const Key('telegram-code-rejection-pulse'),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(
                                    color: theme.colorScheme.error.withValues(
                                      alpha: .72 * strength,
                                    ),
                                    width: 1.5,
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
