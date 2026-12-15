import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/home_screen.dart';
import 'package:vpn_client/orbit_theme.dart';
import 'package:vpn_client/orbit_widgets.dart';
import 'package:vpn_client/ui/orbit_sprite.dart';

import 'connection_test.dart' show FakeApi, FakeNative;

/// TEST ONLY: publishes local, scripted UI phases. No VPN or API calls.
class _DemoController extends ConnectionController {
  _DemoController() : super(FakeApi(), FakeNative());

  void show(ConnectionPhase next) {
    phase = next;
    error = next == ConnectionPhase.failed ? 'handshake_not_established' : null;
    detail = switch (next) {
      ConnectionPhase.connecting => 'Ожидаем подтверждения туннеля',
      _ => 'VPN выключен',
    };
    notifyListeners();
  }

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}
}

void main() {
  const spriteKey = Key('orbit-moving-sphere');
  const rimKey = Key('orbit-success-rim');

  Offset sphere(WidgetTester tester) {
    final t = tester
        .widget<Transform>(find.byKey(spriteKey))
        .transform
        .getTranslation();
    return Offset(t.x, t.y);
  }

  Future<void> show(
    WidgetTester tester,
    OrbitMotionCue cue, {
    bool reduce = false,
    bool visible = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: orbitTheme(Brightness.dark),
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduce),
          child: TickerMode(
            enabled: visible,
            child: Scaffold(
              body: OrbitBlob(
                state: switch (cue) {
                  OrbitMotionCue.waiting => OrbitState.connecting,
                  OrbitMotionCue.confirmed => OrbitState.connected,
                  OrbitMotionCue.quiet => OrbitState.idle,
                },
                motionCue: cue,
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('one sphere moves only after waiting then settles once', (
    tester,
  ) async {
    await show(tester, OrbitMotionCue.quiet);
    final rest = sphere(tester);
    await show(tester, OrbitMotionCue.waiting);
    await tester.pump(const Duration(milliseconds: 100));
    expect(sphere(tester), rest);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 650));
    expect(sphere(tester), isNot(rest));
    expect(find.byKey(spriteKey), findsOneWidget);
    expect(find.byKey(rimKey), findsNothing);

    await show(tester, OrbitMotionCue.confirmed);
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(rimKey), findsOneWidget);
    final rim = tester.widget<Opacity>(find.byKey(rimKey));
    expect(rim.opacity, greaterThan(0));
    await tester.pumpAndSettle();
    expect(sphere(tester), rest);
    expect(find.byKey(rimKey), findsNothing);

    await show(tester, OrbitMotionCue.confirmed);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(rimKey), findsNothing);
  });

  testWidgets('cancel, hidden pages and reduced motion stop the loop', (
    tester,
  ) async {
    await show(tester, OrbitMotionCue.quiet);
    final rest = sphere(tester);
    await show(tester, OrbitMotionCue.waiting);
    await tester.pump(const Duration(milliseconds: 170));
    await tester.pump(const Duration(milliseconds: 500));
    expect(sphere(tester), isNot(rest));

    await show(tester, OrbitMotionCue.waiting, visible: false);
    await tester.pump(const Duration(seconds: 1));
    expect(sphere(tester), rest);

    await show(tester, OrbitMotionCue.waiting, reduce: true);
    await tester.pump(const Duration(seconds: 1));
    expect(sphere(tester), rest);
    await show(tester, OrbitMotionCue.confirmed, reduce: true);
    expect(find.byKey(rimKey), findsNothing);

    await show(tester, OrbitMotionCue.waiting);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 500));
    expect(sphere(tester), isNot(rest));
    await show(tester, OrbitMotionCue.quiet);
    expect(sphere(tester), rest);
    expect(find.byKey(rimKey), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('recovering is not new connection motion', (tester) async {
    final controller = _DemoController()..show(ConnectionPhase.reconnecting);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: orbitTheme(Brightness.dark),
        home: Scaffold(
          body: ConnectionScreen(
            controller: controller,
            onSignOut: () async {},
          ),
        ),
      ),
    );
    expect(
      tester.widget<OrbitSprite>(find.byType(OrbitSprite)).cue,
      OrbitMotionCue.quiet,
    );
    controller.show(ConnectionPhase.connected);
    await tester.pumpAndSettle();
    expect(find.byKey(rimKey), findsNothing);
    expect(
      tester.widget<OrbitSprite>(find.byType(OrbitSprite)).cue,
      OrbitMotionCue.confirmed,
    );
  });

  testWidgets(
    'a quick success skips the tour; background pauses ongoing motion',
    (tester) async {
      await show(tester, OrbitMotionCue.quiet);
      final rest = sphere(tester);
      await show(tester, OrbitMotionCue.waiting);
      await tester.pump(const Duration(milliseconds: 50));
      await show(tester, OrbitMotionCue.confirmed);
      expect(sphere(tester), rest);
      await tester.pumpAndSettle();
      expect(sphere(tester), rest);

      await show(tester, OrbitMotionCue.waiting);
      await tester.pump(const Duration(milliseconds: 190));
      await tester.pump(const Duration(milliseconds: 520));
      expect(sphere(tester), isNot(rest));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(seconds: 1));
      expect(sphere(tester), rest);
      await show(tester, OrbitMotionCue.confirmed);
      expect(find.byKey(rimKey), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.byKey(rimKey), findsNothing);
    },
  );

  final capture = Platform.environment['DETOUR_MOTION_FRAMES'];
  testWidgets('render optional motion capture on a mock connection', (
    tester,
  ) async {
    final directory = Directory(capture!)..createSync(recursive: true);
    final flutterRoot = Platform.environment['FLUTTER_ROOT']!;
    await tester.runAsync(() async {
      for (final font in {
        'Roboto': 'roboto-regular.ttf',
        'MaterialIcons': 'materialicons-regular.otf',
      }.entries) {
        final bytes = File(
          flutterRoot + '/bin/cache/artifacts/material_fonts/' + font.value,
        ).readAsBytesSync();
        await (FontLoader(
          font.key,
        )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      }
    });
    final dark = _DemoController();
    final light = _DemoController();
    final controllers = [dark, light];
    addTearDown(() {
      for (final controller in controllers) {
        controller.dispose();
      }
    });
    tester.view.physicalSize = const Size(780, 512);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final frameKey = GlobalKey();

    Widget panel(Brightness brightness, _DemoController controller) => Expanded(
      child: Theme(
        data: orbitTheme(brightness),
        child: Scaffold(
          appBar: AppBar(title: const Text('DetourVpn')),
          body: OrbitBackdrop(
            child: ConnectionScreen(
              controller: controller,
              onSignOut: () async {},
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: RepaintBoundary(
          key: frameKey,
          child: Row(
            children: [
              panel(Brightness.dark, dark),
              panel(Brightness.light, light),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (var frame = 0; frame < 201; frame++) {
      final phase = switch (frame) {
        16 || 136 => ConnectionPhase.connecting,
        83 => ConnectionPhase.connected,
        116 => ConnectionPhase.disconnected,
        177 => ConnectionPhase.failed,
        _ => null,
      };
      if (phase != null) {
        for (final controller in controllers) {
          controller.show(phase);
        }
      }
      await tester.pump(const Duration(microseconds: 41667));
      if (frame == 46 || frame == 148) {
        expect(find.byKey(spriteKey), findsNWidgets(2));
        expect(
          find.descendant(
            of: find.byType(OrbitBlob),
            matching: find.byType(RotationTransition),
          ),
          findsNothing,
        );
        expect(
          tester
              .widgetList<OrbitSprite>(find.byType(OrbitSprite))
              .map((s) => s.cue),
          everyElement(OrbitMotionCue.waiting),
        );
      }
      final boundary =
          frameKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final rendered = await boundary.toImage();
        final bytes = (await rendered.toByteData(
          format: ui.ImageByteFormat.png,
        ))!;
        final suffix = frame.toString().padLeft(3, '0');
        await File(
          directory.path + '/frame-' + suffix + '.png',
        ).writeAsBytes(bytes.buffer.asUint8List());
        rendered.dispose();
      });
    }
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  }, skip: capture == null);
}
