import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/ui/soft_orbit_launch.dart';

const _overlay = Key('soft-orbit-launch-overlay');
const _action = Key('test-action');
const _actionLabel = 'TEST ONLY action';

/// TEST ONLY: proves the existing app subtree mounts and retains its state.
class _AppChild extends StatefulWidget {
  const _AppChild({required this.focus, required this.onMount});

  final FocusNode focus;
  final VoidCallback onMount;

  @override
  State<_AppChild> createState() => _AppChildState();
}

class _AppChildState extends State<_AppChild> {
  int taps = 0;

  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(
        key: _action,
        focusNode: widget.focus,
        onPressed: () => setState(() => taps++),
        child: Text('$_actionLabel $taps'),
      ),
    ),
  );
}

Widget _app(
  Widget child, {
  bool reduce = false,
  Brightness brightness = Brightness.light,
}) => MaterialApp(
  theme: ThemeData(brightness: brightness),
  themeAnimationDuration: Duration.zero,
  home: child,
  builder: (context, navigator) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      disableAnimations: reduce,
      textScaler: const TextScaler.linear(2.5),
    ),
    child: SoftOrbitLaunch(child: navigator!),
  ),
);

void main() {
  testWidgets('launch fades after resting and ends at 900 ms', (tester) async {
    tester.view.physicalSize = const Size(320, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final semantics = tester.ensureSemantics();
    try {
      var mounts = 0;
      await tester.pumpWidget(
        _app(_AppChild(focus: focus, onMount: () => mounts++)),
      );
      expect(mounts, 1);
      expect(find.byKey(_overlay), findsOneWidget);
      expect(find.text('DetourVPN'), findsOneWidget);
      final original = tester.state<_AppChildState>(find.byType(_AppChild));
      expect(find.bySemanticsLabel('$_actionLabel 0'), findsNothing);

      focus.requestFocus();
      await tester.pump();
      expect(focus.hasFocus, isFalse);
      await tester.tap(find.byKey(_action), warnIfMissed: false);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(original.taps, 0);

      await tester.pump(const Duration(milliseconds: 560));
      expect(tester.widget<Opacity>(find.byKey(_overlay)).opacity, 1);
      await tester.pump(const Duration(milliseconds: 180));
      expect(
        tester.widget<Opacity>(find.byKey(_overlay)).opacity,
        closeTo(1, .001),
      );
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        tester.widget<Opacity>(find.byKey(_overlay)).opacity,
        closeTo(.5, .001),
      );
      await tester.tap(find.byKey(_action), warnIfMissed: false);
      expect(original.taps, 0);
      expect(find.bySemanticsLabel('$_actionLabel 0'), findsNothing);
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.byKey(_overlay), findsNothing);
      expect(find.bySemanticsLabel('$_actionLabel 0'), findsOneWidget);
      expect(
        tester.state<_AppChildState>(find.byType(_AppChild)),
        same(original),
      );
      expect(mounts, 1);
      focus.requestFocus();
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      await tester.tap(find.byKey(_action));
      await tester.pump();
      expect(original.taps, 1);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('reduced motion skips the first frame and never replays', (
    tester,
  ) async {
    final child = const Scaffold(body: Text('TEST ONLY child'));
    await tester.pumpWidget(_app(child, reduce: true));
    expect(find.byKey(_overlay), findsNothing);
    expect(find.text('TEST ONLY child'), findsOneWidget);
    await tester.pumpWidget(_app(child, brightness: Brightness.dark));
    await tester.pump(const Duration(milliseconds: 90));
    expect(find.byKey(_overlay), findsNothing);
  });

  testWidgets('background finishes the overlay without replay on resume', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(const Scaffold(body: Text('TEST ONLY child'))),
    );
    expect(find.byKey(_overlay), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(_overlay), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byKey(_overlay), findsNothing);
  });
}
