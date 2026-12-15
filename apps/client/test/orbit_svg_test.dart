import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_graphics/vector_graphics.dart' show AssetBytesLoader;
import 'package:vpn_client/api.dart';
import 'package:vpn_client/login_screen.dart';
import 'package:vpn_client/orbit_theme.dart';
import 'package:vpn_client/orbit_widgets.dart';

import 'connection_test.dart' show FakeNative;

void main() {
  testWidgets('welcome borrows the connected palette but not its status mark', (
    tester,
  ) async {
    final api = Api(Uri.parse('https://example.invalid'));
    addTearDown(api.close);

    for (final brightness in Brightness.values) {
      final dark = brightness == Brightness.dark;
      await tester.pumpWidget(
        MaterialApp(
          theme: orbitTheme(brightness),
          themeAnimationDuration: Duration.zero,
          home: Scaffold(
            body: LoginScreen(
              api: api,
              native: FakeNative(),
              onSignedIn: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Добро\nпожаловать'), findsOneWidget);
      expect(
        tester.widget<OrbitBlob>(find.byType(OrbitBlob)).state,
        OrbitState.idle,
      );
      expect(find.byKey(const Key('orbit-status-mark')), findsNothing);
      expect(find.byKey(const Key('orbit-success-rim')), findsNothing);
      expect(
        tester
            .widgetList<SvgPicture>(find.byType(SvgPicture))
            .map((svg) => (svg.bytesLoader as AssetBytesLoader).assetName),
        [
          orbitAsset(OrbitState.connected, dark: dark),
          orbitSphereAsset(OrbitState.connected, dark: dark),
        ],
      );
    }
  });

  testWidgets('all eight assets decode and paint as distinct vectors', (
    tester,
  ) async {
    const sampleSize = 128;
    final samples = <String>{};
    await tester.runAsync(() async {
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      final orbitKeys = manifest.listAssets().where(
        (key) => key.startsWith('assets/orbit_motion/'),
      );
      expect(orbitKeys, hasLength(18));
      expect(orbitKeys, everyElement(endsWith('.svg')));
      for (final dark in [true, false]) {
        for (final state in OrbitState.values) {
          final key = orbitAsset(state, dark: dark);
          final info = await vg.loadPicture(AssetBytesLoader(key), null);
          expect(info.size, const Size.square(1280), reason: key);
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder)..scale(sampleSize / info.size.width);
          canvas.drawPicture(info.picture);
          final rasterSample = recorder.endRecording();
          info.picture.dispose();
          final image = await rasterSample.toImage(sampleSize, sampleSize);
          rasterSample.dispose();
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          image.dispose();
          final center = ((sampleSize ~/ 2) * sampleSize + sampleSize ~/ 2) * 4;
          expect(bytes.getUint8(3), 0, reason: 'transparent corners: $key');
          expect(
            bytes.getUint8(center + 3),
            255,
            reason: 'painted cloud: $key',
          );
          samples.add(
            [
              for (final i in [center - 80, center, center + 80])
                bytes.getUint32(i),
            ].join(':'),
          );
        }
      }
    });
    expect(samples, hasLength(8));
  });

  testWidgets('orbit mapping keeps the same layout and honors reduced motion', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Size? artSize;
    for (final brightness in Brightness.values) {
      for (final state in OrbitState.values) {
        await tester.pumpWidget(
          MaterialApp(
            theme: orbitTheme(brightness),
            home: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: OrbitBlob(state: state, height: 290),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final svgFinder = find.byWidgetPredicate(
          (widget) =>
              widget is SvgPicture &&
              widget.bytesLoader ==
                  AssetBytesLoader(
                    orbitAsset(state, dark: brightness == Brightness.dark),
                  ),
        );
        expect(find.byType(SvgPicture), findsNWidgets(2));
        expect(find.byKey(const Key('orbit-moving-sphere')), findsOneWidget);
        expect(svgFinder, findsOneWidget);
        final svg = tester.widget<SvgPicture>(svgFinder);
        expect(svg.bytesLoader, isA<AssetBytesLoader>());
        expect(
          (svg.bytesLoader as AssetBytesLoader).assetName,
          orbitAsset(state, dark: brightness == Brightness.dark),
        );
        expect(svg.renderingStrategy.name, 'picture');
        final mark = find.byKey(const Key('orbit-status-mark'));
        switch (state) {
          case OrbitState.idle:
          case OrbitState.connecting:
            expect(mark, findsNothing);
          case OrbitState.connected:
          case OrbitState.error:
            expect(mark, findsOneWidget);
            expect(
              tester.getSize(mark),
              Size.square(state == OrbitState.error ? 28 : 30),
            );
        }
        expect(
          find.descendant(
            of: find.byType(OrbitBlob),
            matching: find.byType(RotationTransition),
          ),
          findsNothing,
        );
        artSize ??= tester.getSize(svgFinder);
        expect(tester.getSize(svgFinder), artSize);
        expect(tester.takeException(), isNull);
      }
    }
  });
}
