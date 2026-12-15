import 'dart:async';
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
import 'package:vpn_client/ui/components.dart';
import 'package:vpn_client/ui/glass_nav.dart';
import 'package:vpn_client/vpn_profiles.dart';
import 'package:vpn_client/window_connection.dart';

import 'window_connection_test.dart' show StateNative, WindowsApi, node;

const otherNode = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const initial = VpnProfileSettings(
  node: node,
  dns: '',
  mode: 'all',
  packages: [],
  domains: [],
);
const telegram = VpnProfileSettings(
  node: otherNode,
  dns: '1.1.1.1',
  mode: 'include',
  packages: ['org.telegram.messenger'],
  domains: [],
);
const list = [
  VpnConnectionProfile('Повседневный', initial),
  VpnConnectionProfile('Только Telegram', telegram),
];

class MemoryProfiles implements VpnProfilesStore {
  MemoryProfiles([this.values = list]);
  VpnProfileSettings settings = initial;
  List<VpnConnectionProfile> values;
  int applied = 0;
  bool failApply = false;

  @override
  Future<List<VpnConnectionProfile>> read() async => values;
  @override
  Future<VpnProfileSettings> readSettings() async => settings;
  @override
  Future<void> write(List<VpnConnectionProfile> profiles) async =>
      values = [...profiles];
  @override
  Future<void> apply(VpnProfileSettings settings) async {
    if (failApply) throw StateError('test only');
    this.settings = settings;
    applied++;
  }
}

WindowConnectionController controller() {
  final c = WindowConnectionController(
    WindowsApi(),
    StateNative(),
    autoReconnectDelay: null,
  )..selectedNode = node;
  c.nodes.addAll([
    NodeOption(
      node,
      'Стокгольм',
      'Швеция',
      'available',
      countryCode: 'SE',
      city: 'Стокгольм',
    ),
    NodeOption(
      otherNode,
      'Хельсинки',
      'Финляндия',
      'available',
      countryCode: 'FI',
      city: 'Хельсинки',
    ),
  ]);
  addTearDown(c.dispose);
  return c;
}

class _ConnectedController extends WindowConnectionController {
  _ConnectedController()
    : super(WindowsApi(), StateNative(), autoReconnectDelay: null);

  @override
  bool get hasLease => true;
}

Widget screen(
  WindowConnectionController c,
  MemoryProfiles store, {
  GlobalKey? boundary,
  bool preview = false,
}) {
  final orbit = orbitTheme(Brightness.dark);
  const previewFamily = 'PreviewRoboto';
  final theme = preview
      ? orbit.copyWith(
          textTheme: orbit.textTheme.apply(fontFamily: previewFamily),
          textButtonTheme: TextButtonThemeData(
            style: orbit.textButtonTheme.style?.copyWith(
              textStyle: WidgetStatePropertyAll(
                orbit.textTheme.labelLarge?.copyWith(
                  fontFamily: previewFamily,
                  fontSize: 15,
                ),
              ),
            ),
          ),
          listTileTheme: orbit.listTileTheme.copyWith(
            subtitleTextStyle: orbit.textTheme.bodySmall?.copyWith(
              fontFamily: previewFamily,
            ),
          ),
          filledButtonTheme: FilledButtonThemeData(
            style: orbit.filledButtonTheme.style?.copyWith(
              textStyle: WidgetStatePropertyAll(
                orbit.textTheme.labelLarge?.copyWith(fontFamily: previewFamily),
              ),
            ),
          ),
        )
      : orbit;
  return RepaintBoundary(
    key: boundary,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: Builder(
        builder: (context) => Scaffold(
          extendBody: preview,
          appBar: AppBar(
            title: const OrbitLogo(),
            actions: [
              IconButton(
                tooltip: 'Настройки',
                onPressed: () {},
                icon: const Icon(Icons.settings_outlined),
              ),
              const SizedBox(width: 4),
            ],
          ),
          bottomNavigationBar: preview
              ? GlassNavBar(
                  items: const [
                    GlassNavItem(
                      icon: Icons.home_outlined,
                      selectedIcon: Icons.home_rounded,
                      label: 'VPN',
                    ),
                    GlassNavItem(
                      icon: Icons.bar_chart_rounded,
                      selectedIcon: Icons.insert_chart_rounded,
                      label: 'Трафик',
                    ),
                    GlassNavItem(
                      icon: Icons.person_outline_rounded,
                      selectedIcon: Icons.person_rounded,
                      label: 'Профиль',
                    ),
                  ],
                  selectedIndex: 0,
                  onSelected: (_) {},
                )
              : null,
          body: OrbitBackdrop(
            child: GlassNavInset(
              inset: preview ? GlassNavBar.insetOf(context) : 0,
              child: ConnectionScreen(
                controller: c,
                onSignOut: () async {},
                profiles: store,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

Future<void> open(WidgetTester tester) async {
  final row = find.byKey(const ValueKey('vpn-profiles'));
  await tester.ensureVisible(row);
  await tester.pump();
  await tester.tap(row);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  test(
    'catalog round trip keeps application scope and rejects corrupt data',
    () {
      final raw = VpnConnectionProfile.encode(list);
      final decoded = VpnConnectionProfile.decode(raw);
      expect(decoded.map((p) => p.name), ['Повседневный', 'Только Telegram']);
      expect(decoded.last.settings.matches(telegram), isTrue);
      expect(decoded.last.settings.matches(initial), isFalse);
      expect(() => VpnConnectionProfile.decode('[{}]'), throwsFormatException);
      expect(
        () => VpnConnectionProfile.decode(
          VpnConnectionProfile.encode([...list, list.last]),
        ),
        throwsFormatException,
      );
      expect(
        () => VpnConnectionProfile.checkedName('   '),
        throwsFormatException,
      );
    },
  );

  test(
    'controller serializes apply and never selects an unavailable node',
    () async {
      final c = controller();
      final pending = Completer<void>();
      final first = c.applyConnectionProfile(otherNode, () => pending.future);
      expect(c.busy, isTrue);
      await expectLater(
        c.applyConnectionProfile(node, () async {}),
        throwsA(isA<Exception>()),
      );
      pending.complete();
      await first;
      expect(c.selectedNode, otherNode);
      expect(c.hasLease, isFalse);
      await expectLater(
        c.applyConnectionProfile('missing', () async {}),
        throwsA(isA<Exception>()),
      );
      await expectLater(
        c.applyConnectionProfile(
          node,
          () async => throw StateError('test only'),
        ),
        throwsA(isA<StateError>()),
      );
      expect(c.selectedNode, otherNode);
      expect(c.busy, isFalse);
    },
  );

  testWidgets(
    'one narrow home row; choosing profile changes settings, not VPN',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = controller(), store = MemoryProfiles();
      await tester.pumpWidget(screen(c, store));
      await tester.pump(const Duration(milliseconds: 420));
      expect(find.byKey(const ValueKey('vpn-profiles')), findsOneWidget);
      expect(find.text('Только Telegram'), findsNothing);
      expect(find.text('Подключить'), findsWidgets);
      await open(tester);
      expect(find.text('Только Telegram'), findsOneWidget);
      expect(
        find.textContaining('Только выбранные приложения'),
        findsOneWidget,
      );
      await tester.tap(find.text('Только Telegram'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(store.applied, 1);
      expect(store.settings.matches(telegram), isTrue);
      expect(c.selectedNode, otherNode);
      expect(c.hasLease, isFalse);
      expect(find.text('Только Telegram'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('capture and delete a preset do not change routing', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = controller(), store = MemoryProfiles([]);
    c.selectedNode = otherNode;
    await tester.pumpWidget(screen(c, store));
    await open(tester);
    expect(find.text('Пока нет профилей'), findsOneWidget);
    expect(find.textContaining('в разделе «Маршрутизация»'), findsOneWidget);
    await tester.tap(find.text('Добавить профиль'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.enterText(find.byType(TextFormField), 'Для поездок');
    await tester.tap(find.text('Сохранить'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(store.values.single.name, 'Для поездок');
    expect(store.values.single.settings.node, otherNode);
    expect(store.applied, 0);
    await tester.tap(find.byTooltip('Удалить профиль Для поездок'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Удалить'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(store.values, isEmpty);
    expect(store.applied, 0);
    expect(c.selectedNode, otherNode);
  });

  testWidgets(
    'the visible home shortcut opens the name dialog and saves without applying',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = controller(), store = MemoryProfiles([]);
      await tester.pumpWidget(screen(c, store));
      await tester.pump(const Duration(milliseconds: 450));
      final direct = find.text('+ Профиль');
      expect(direct.hitTestable(), findsOneWidget);
      await tester.tap(direct);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.text('Новый профиль'), findsOneWidget);
      expect(find.text('Название профиля'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField), 'Для работы');
      await tester.tap(find.text('Сохранить'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(store.values.single.name, 'Для работы');
      expect(store.applied, 0);
      expect(c.hasLease, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('direct add explains missing server without writing', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = controller()..selectedNode = null;
    final store = MemoryProfiles([])
      ..settings = const VpnProfileSettings(
        node: null,
        dns: '',
        mode: 'all',
        packages: [],
        domains: [],
      );
    await tester.pumpWidget(screen(c, store));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.tap(find.text('+ Профиль'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(
      find.text('Сначала выберите сервер на главном экране.'),
      findsOneWidget,
    );
    expect(find.byType(TextFormField), findsNothing);
    expect(store.values, isEmpty);
    expect(store.applied, 0);
  });

  testWidgets('connected test controller cannot apply a preset', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = _ConnectedController()..selectedNode = node;
    addTearDown(c.dispose);
    final store = MemoryProfiles();
    expect(c.hasLease, isTrue);
    await tester.pumpWidget(screen(c, store));
    await open(tester);
    expect(
      find.text('Чтобы применить профиль, сначала отключите VPN.'),
      findsOneWidget,
    );
    final tile = tester.widget<ListTile>(
      find.widgetWithText(ListTile, 'Только Telegram'),
    );
    expect(tile.onTap, isNull);
    expect(store.applied, 0);
  });

  final previewDir = Platform.environment['DETOUR_PROFILES_PREVIEW_DIR'];
  testWidgets('render optional preview of the real home row and modal', (
    tester,
  ) async {
    final directory = previewDir!;
    final font = await tester.runAsync(() async {
      final fonts = Platform.environment['DETOUR_PROFILES_PREVIEW_FONTS']!;
      Future<ByteData> fontData(String name) async =>
          ByteData.sublistView(await File('$fonts/$name').readAsBytes());
      await (FontLoader('PreviewRoboto')
            ..addFont(fontData('roboto-regular.ttf'))
            ..addFont(fontData('roboto-medium.ttf'))
            ..addFont(fontData('roboto-bold.ttf')))
          .load();
      await (FontLoader(
        'MaterialIcons',
      )..addFont(fontData('materialicons-regular.otf'))).load();
      return true;
    });
    expect(font, isTrue);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = controller(), store = MemoryProfiles(), key = GlobalKey();
    await tester.pumpWidget(screen(c, store, boundary: key, preview: true));
    await tester.pump(const Duration(milliseconds: 550));
    Future<void> save(String name) async {
      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final img = await boundary.toImage(pixelRatio: 2);
        final data = (await img.toByteData(format: ui.ImageByteFormat.png))!;
        await File('$directory/$name').writeAsBytes(data.buffer.asUint8List());
        img.dispose();
      });
    }

    await save('DetourVPN-profiles-home.png');
    await open(tester);
    await save('DetourVPN-profiles-sheet.png');
    await tester.tap(find.byTooltip('Закрыть'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    store.values = [];
    await open(tester);
    await save('DetourVPN-profiles-empty.png');
  }, skip: previewDir == null);
}
