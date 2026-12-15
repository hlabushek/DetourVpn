import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/home_screen.dart';
import 'package:vpn_client/orbit_theme.dart';
import 'package:vpn_client/region_picker.dart';

import 'connection_test.dart' show FakeApi, FakeNative;

void main() {
  const fi = 'Финляндия · Хельсинки';
  const lv = 'B · Рига';
  late ConnectionController controller;

  setUp(() {
    controller = ConnectionController(FakeApi(), FakeNative())
      ..nodes = [
        NodeOption(
          'fi',
          'A',
          'Helsinki',
          'available',
          countryCode: 'FI',
          city: 'Хельсинки',
        ),
        NodeOption(
          'lv',
          'B',
          'Riga',
          'available',
          countryCode: 'LV',
          city: 'Рига',
        ),
      ]
      ..selectNode('fi');
  });
  tearDown(() => controller.dispose());

  Future<void> show(
    WidgetTester tester, {
    bool reduced = false,
    bool home = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: orbitTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
          child: child!,
        ),
        home: home
            ? Scaffold(
                body: ConnectionScreen(
                  controller: controller,
                  onSignOut: () async {},
                ),
              )
            : RegionPickerScreen(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder card(String id) => find.byKey(ValueKey(id));
  Finder check(String id) =>
      find.descendant(of: card(id), matching: find.byIcon(Icons.check));

  double tint(WidgetTester tester, String id) {
    final animation = find.descendant(
      of: card(id),
      matching: find.byKey(const ValueKey('region-selection-highlight')),
    );
    final box = tester.widget<DecoratedBox>(
      find.descendant(of: animation, matching: find.byType(DecoratedBox)),
    );
    return (box.decoration as BoxDecoration).color!.a;
  }

  double identityOpacity(WidgetTester tester, String name) => tester
      .widget<FadeTransition>(
        find
            .ancestor(
              of: find.text(name),
              matching: find.byType(FadeTransition),
            )
            .first,
      )
      .opacity
      .value;

  testWidgets('selection truth changes immediately and both tints animate', (
    tester,
  ) async {
    await show(tester);
    final oldTint = tint(tester, 'fi');
    expect(oldTint, greaterThan(0));
    expect(tint(tester, 'lv'), 0);
    controller.selectNode('lv');
    await tester.pump();
    expect(check('fi'), findsNothing);
    expect(check('lv'), findsOneWidget);
    Semantics cardSemantics(String id) => tester.widget<Semantics>(
      find.descendant(of: card(id), matching: find.byType(Semantics)).first,
    );
    expect(cardSemantics('fi').properties.selected, isFalse);
    expect(cardSemantics('lv').properties.selected, isTrue);
    expect(cardSemantics('lv').properties.onTap, isNotNull);
    expect(tint(tester, 'fi'), oldTint);
    expect(tint(tester, 'lv'), 0);

    await tester.pump(const Duration(milliseconds: 60));
    expect(tint(tester, 'fi'), inExclusiveRange(0, oldTint));
    expect(tint(tester, 'lv'), inExclusiveRange(0, oldTint));
    await tester.pump(const Duration(milliseconds: 120));
    expect(tint(tester, 'fi'), 0);
    expect(tint(tester, 'lv'), oldTint);
  });

  testWidgets('picker snaps with reduced motion and keyboard still selects', (
    tester,
  ) async {
    await show(tester, reduced: true);
    final oldTint = tint(tester, 'fi');
    controller.selectNode('lv');
    await tester.pump();
    expect(tint(tester, 'lv'), oldTint);
    expect(tint(tester, 'fi'), 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab); // Automatic option.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab); // Finland.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(controller.selectedNode, 'fi');
  });

  for (final reduced in [false, true]) {
    testWidgets(
      'home identity moves only on server changes (reduced=$reduced)',
      (tester) async {
        await show(tester, home: true, reduced: reduced);
        expect(identityOpacity(tester, fi), 1);
        controller.selectNode(
          'fi',
        ); // Notifications without a change must not replay.
        await tester.pump();
        expect(identityOpacity(tester, fi), 1);
        controller.selectNode('lv');
        await tester.pump();
        expect(find.text(fi), findsNothing);
        expect(identityOpacity(tester, lv), reduced ? 1 : lessThan(1));
        await tester.pump(const Duration(milliseconds: 180));
        expect(identityOpacity(tester, lv), 1);
      },
    );
  }
}
