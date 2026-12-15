import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/api.dart';
import 'package:vpn_client/connection.dart' show messageFor;
import 'package:vpn_client/login_screen.dart';
import 'package:vpn_client/orbit_theme.dart';
import 'package:vpn_client/ui/soft_orbit_entrance.dart';

import 'connection_test.dart' show FakeNative;

// TEST ONLY: no credentials or network. A pending request exercises the
// actual Telegram login step without opening a bot.
class _TestLoginApi extends Api {
  _TestLoginApi() : super(Uri.parse('https://example.invalid'));
  var verification = Completer<Map<String, dynamic>>();
  final verificationCodes = <String>[];

  @override
  Future<Map<String, dynamic>?> readPendingLogin() async => {
    'request_id': '11111111-1111-4111-8111-111111111111',
    'verifier': 'TEST ONLY VERIFIER',
    'bot_url': 'https://t.me/example_bot',
    'expires_at': DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 5))
        .toIso8601String(),
  };

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) {
    if (method != 'POST' || path != '/api/v1/auth/verify') {
      throw StateError('Unexpected TEST ONLY API request');
    }
    verificationCodes.add(body!['code'] as String);
    return verification.future;
  }

  @override
  Future<void> writePendingLogin(Map<String, dynamic>? value) async {}

  @override
  Future<void> acceptSession(Map<String, dynamic> value) async {}
}

Future<void> _openTelegramLogin(
  WidgetTester tester,
  _TestLoginApi api, {
  VoidCallback? onSignedIn,
  TextScaler textScaler = TextScaler.noScaling,
  bool reduceMotion = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: orbitTheme(Brightness.dark),
      home: MediaQuery(
        data: MediaQueryData(
          textScaler: textScaler,
          disableAnimations: reduceMotion,
        ),
        child: Scaffold(
          body: LoginScreen(
            api: api,
            native: FakeNative(),
            onSignedIn: onSignedIn ?? () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(
    find.byKey(const Key('telegram-code-field')),
    180,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  final field = find.byKey(const Key('telegram-code-field'));
  final submit = find.widgetWithText(FilledButton, 'Подтвердить вход');

  testWidgets(
    'one narrow masked field accepts native paste without submitting',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var clipboardReads = 0;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          clipboardReads++;
          return {'text': '01a-23 45\n67٨9'};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final semantics = tester.ensureSemantics();
      final api = _TestLoginApi();
      await _openTelegramLogin(tester, api, textScaler: TextScaler.linear(2));
      expect(tester.takeException(), isNull);
      expect(find.byType(TextField), findsOneWidget);
      final input = tester.widget<TextField>(field);
      expect(input.obscureText, isTrue);
      expect(input.keyboardType, TextInputType.number);
      expect(clipboardReads, 0);
      for (var index = 0; index < 8; index++) {
        expect(
          find.byKey(ValueKey('telegram-code-box-$index')),
          findsOneWidget,
        );
      }

      await tester.showKeyboard(field);
      final editable = tester.state<EditableTextState>(
        find.byType(EditableText),
      );
      await editable.pasteText(SelectionChangedCause.toolbar);
      await tester.pump();
      expect(clipboardReads, 1);
      expect(input.controller!.text, '01234567');
      expect(api.verificationCodes, isEmpty);
      final inputSemantics = tester
          .getSemantics(find.byType(EditableText))
          .getSemanticsData();
      expect(find.bySemanticsLabel('Код из Telegram'), findsOneWidget);
      semantics.dispose();
      expect(inputSemantics.value, '••••••••');
      expect(tester.takeException(), isNull);

      // A tap on a middle decorative cell is handled by the real field.
      await tester.tapAt(
        tester.getCenter(find.byKey(const ValueKey('telegram-code-box-3'))),
      );
      await tester.pump();
      final caret = input.controller!.selection.extentOffset;
      expect(caret, anyOf(3, 4));
      final active = tester.widget<AnimatedContainer>(
        find.byKey(ValueKey('telegram-code-box-$caret')),
      );
      final border = (active.decoration! as BoxDecoration).border! as Border;
      expect(border.top.width, 2);

      // Backspace edits the same underlying field at the selected position.
      final edited = '01234567'.replaceRange(caret - 1, caret, '');
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(input.controller!.text, edited);
      await tester.ensureVisible(submit);
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      expect(api.verificationCodes, isEmpty);
    },
  );

  testWidgets(
    'valid code keeps leading zero and submits once by explicit tap',
    (tester) async {
      final api = _TestLoginApi();
      var signedIn = 0;
      await _openTelegramLogin(tester, api, onSignedIn: () => signedIn++);
      await tester.enterText(field, '0123456');
      await tester.pump();
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await tester.enterText(field, '01234567');
      await tester.pump();
      await tester.ensureVisible(submit);
      final action = tester.widget<FilledButton>(submit).onPressed!;
      expect(api.verificationCodes, isEmpty);
      await tester.tap(submit);
      action();
      await tester.pump();
      expect(api.verificationCodes, ['01234567']);
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);

      api.verification.complete({});
      await tester.pumpAndSettle();
      expect(signedIn, 1);
    },
  );

  for (final reduced in [false, true]) {
    testWidgets('rejected code pulse respects reduced motion: $reduced', (
      tester,
    ) async {
      final api = _TestLoginApi();
      await _openTelegramLogin(tester, api, reduceMotion: reduced);
      final pulse = find.byKey(const Key('telegram-code-rejection-pulse'));
      expect(
        find.byType(SoftOrbitEntrance),
        findsNothing,
        reason: 'launch artwork does not belong to the code field',
      );
      final firstBox = tester.widget<AnimatedContainer>(
        find.byKey(const ValueKey('telegram-code-box-0')),
      );
      expect(
        firstBox.duration,
        reduced ? Duration.zero : const Duration(milliseconds: 120),
      );
      await tester.enterText(field, '01234567');
      await tester.pump();
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pump();
      api.verification.completeError(const ClientError('invalid_login'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 85));
      expect(pulse, reduced ? findsNothing : findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      expect(pulse, findsNothing);
      expect(
        find.text('Код не принят. Проверьте его или запросите новый.'),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(field).controller!.text, '01234567');
      expect(api.verificationCodes, ['01234567']);
    });
  }

  testWidgets('a rejected code remains editable and can be corrected', (
    tester,
  ) async {
    final api = _TestLoginApi();
    var signedIn = 0;
    await _openTelegramLogin(tester, api, onSignedIn: () => signedIn++);
    await tester.enterText(field, '01234567');
    await tester.pump();
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    api.verification.completeError(const ClientError('login_failed'));
    await tester.pumpAndSettle();
    expect(find.text(messageFor('login_failed')), findsOneWidget);
    expect(
      find.byKey(const Key('telegram-code-rejection-pulse')),
      findsNothing,
    );
    expect(signedIn, 0);

    api.verification = Completer<Map<String, dynamic>>();
    await tester.enterText(field, '01234568');
    await tester.pump();
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    expect(api.verificationCodes, ['01234567', '01234568']);
    api.verification.complete({});
    await tester.pumpAndSettle();
    expect(signedIn, 1);
  });
}
