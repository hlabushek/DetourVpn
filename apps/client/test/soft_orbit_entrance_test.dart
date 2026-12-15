import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_graphics/vector_graphics.dart' show AssetBytesLoader;
import 'package:vpn_client/orbit_widgets.dart';
import 'package:vpn_client/ui/orbit_contour.dart';
import 'package:vpn_client/ui/soft_orbit_entrance.dart';

const _cloud = Key('soft-orbit-entrance-cloud');
const _sphere = Key('soft-orbit-entrance-sphere');
const _defaultWidth = 144.0;

Offset _position(WidgetTester tester) {
  final translation = tester
      .widget<Transform>(find.byKey(_sphere))
      .transform
      .getTranslation();
  return Offset(translation.x, translation.y);
}

Offset _expectedPosition(double width, double turns) =>
    (orbitContourPosition(turns) - const Offset(640, 640)) *
    (width * 1.12 / 1280);

void _expectPosition(WidgetTester tester, double width, double turns) {
  final expected = _expectedPosition(width, turns);
  final actual = _position(tester);
  expect(actual.dx, closeTo(expected.dx, 0.00001));
  expect(actual.dy, closeTo(expected.dy, 0.00001));
}

Widget _home({
  bool animate = true,
  bool reduce = false,
  bool visible = true,
  double width = 240,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reduce),
  child: TickerMode(
    enabled: visible,
    child: Scaffold(
      body: Center(
        child: SizedBox(
          width: width,
          child: SoftOrbitEntrance(animate: animate),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('one colorful sphere traces the final contour only once', (
    tester,
  ) async {
    Future<void> show(Brightness brightness, {double width = 240}) =>
        tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            themeAnimationDuration: Duration.zero,
            home: _home(width: width),
          ),
        );

    await show(Brightness.dark);
    _expectPosition(tester, _defaultWidth, -.14);
    final sx = tester.widget<Opacity>(find.byKey(_cloud));
    expect(sx.opacity, .8);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 330));
    _expectPosition(
      tester,
      _defaultWidth,
      -.14 * (1 - Curves.easeInOutSine.transform(.5)),
    );
    expect(find.byKey(_sphere), findsOneWidget);
    expect(find.byType(SvgPicture), findsNWidgets(2));

    await tester.pump(const Duration(milliseconds: 330));
    _expectPosition(tester, _defaultWidth, 0);
    expect(tester.widget<Opacity>(find.byKey(_cloud)).opacity, 1);
    expect(
      tester
          .widgetList<SvgPicture>(find.byType(SvgPicture))
          .map((svg) => (svg.bytesLoader as AssetBytesLoader).assetName),
      [
        orbitAsset(OrbitState.connected, dark: true),
        orbitSphereAsset(OrbitState.connected, dark: true),
      ],
    );

    await show(Brightness.light, width: 96);
    _expectPosition(tester, 96, 0);
    expect(tester.widget<Opacity>(find.byKey(_cloud)).opacity, 1);
    expect(
      tester
          .widgetList<SvgPicture>(find.byType(SvgPicture))
          .map((svg) => (svg.bytesLoader as AssetBytesLoader).assetName),
      [
        orbitAsset(OrbitState.connected, dark: false),
        orbitSphereAsset(OrbitState.connected, dark: false),
      ],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('skipped entrance never starts when motion becomes allowed', (
    tester,
  ) async {
    await tester.pumpWidget(MaterialApp(home: _home(reduce: true)));
    _expectPosition(tester, _defaultWidth, 0);
    await tester.pumpWidget(MaterialApp(home: _home()));
    await tester.pump(const Duration(milliseconds: 180));
    _expectPosition(tester, _defaultWidth, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(home: _home(animate: false)));
    _expectPosition(tester, _defaultWidth, 0);
    await tester.pumpWidget(MaterialApp(home: _home()));
    _expectPosition(tester, _defaultWidth, 0);
  });

  testWidgets('inactive and covered routes settle and never restart', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: _home()),
    );
    _expectPosition(tester, _defaultWidth, -.14);
    navigator.currentState!.push<void>(
      PageRouteBuilder<void>(
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (context, animation, secondaryAnimation) =>
            const Scaffold(body: Text('TEST ONLY overlay')),
      ),
    );
    await tester.pump();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    _expectPosition(tester, _defaultWidth, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(home: _home()));
    _expectPosition(tester, _defaultWidth, -.14);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    _expectPosition(tester, _defaultWidth, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    _expectPosition(tester, _defaultWidth, 0);
  });

  testWidgets('art is decorative and never intercepts other controls', (
    tester,
  ) async {
    var taps = 0;
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: Stack(
              alignment: Alignment.center,
              children: [
                TextButton(
                  onPressed: () => taps++,
                  child: const Text('TEST ONLY'),
                ),
                const SizedBox(
                  width: _defaultWidth,
                  child: SoftOrbitEntrance(animate: false),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('TEST ONLY'));
    expect(taps, 1);
    expect(
      tester.widgetList<ExcludeSemantics>(
        find.descendant(
          of: find.byType(SoftOrbitEntrance),
          matching: find.byType(ExcludeSemantics),
        ),
      ),
      isNotEmpty,
    );
    semantics.dispose();
  });
}
