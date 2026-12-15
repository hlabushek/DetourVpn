// TEST ONLY. No real API, server, credentials or Android widget host.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/connection.dart';
import 'package:vpn_client/home_widget_location.dart';
import 'package:vpn_client/window_connection.dart';

import 'window_connection_test.dart' show IntentNative, WindowsApi, node;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  NodeOption server(String? code, String? city) => NodeOption(
    node,
    'test.example.invalid',
    'test',
    'available',
    countryCode: code,
    city: city,
    probeHost: 'test.example.invalid',
  );
  test('only known countries and bounded city labels reach the widget', () {
    expect(widgetLocation(server('FI', 'Хельсинки')), 'Финляндия · Хельсинки');
    expect(widgetLocation(server('DE', 'test.example.invalid')), 'Германия');
    expect(widgetLocation(server('EE', '192.0.2.1:1234')), 'Эстония');
    expect(widgetLocation(server('SE', 'a' * 64)), 'Швеция');
    expect(widgetLocation(server('XX', 'Unknown')), isNull);
    expect(widgetLocation(server(null, null)), isNull);
  });

  test(
    'no saved preference or initial unverified connection can publish a server',
    () async {
      const channel = MethodChannel('project.vpn/home-widget.v1');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final sent = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent.add(call);
        return null;
      });
      final api = WindowsApi();
      final native = IntentNative()..age = 0;
      final controller =
          WindowConnectionController(
              api,
              native,
              pollInterval: const Duration(days: 1),
            )
            ..nodes = [server('FI', 'Хельсинки')]
            ..selectNode(node);
      final hints = HomeWidgetLocation(controller);
      addTearDown(() {
        hints.dispose();
        controller.dispose();
        messenger.setMockMethodCallHandler(channel, null);
      });
      expect(sent, isEmpty);
      await controller.connect();
      expect(sent, isEmpty);
      await controller.refresh();
      expect(controller.phase, ConnectionPhase.connected);
      expect(sent.single.method, 'location');
      expect(sent.single.arguments, {
        'connection': controller.confirmedWidgetConnection,
        'label': 'Финляндия · Хельсинки',
      });
      expect(controller.confirmedWidgetConnection, isNotNull);
      await controller.refresh();
      await controller.disconnect();
      expect(controller.confirmedWidgetConnection, isNull);
      expect(sent, hasLength(1));
    },
  );
}
