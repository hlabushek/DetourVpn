import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

final class ProtectedRelayEndpoint {
  const ProtectedRelayEndpoint({required this.port, required this.token});

  final int port;
  final String token;

  bool get isValid =>
      port >= 1024 &&
      port <= 65535 &&
      RegExp(r'^[0-9a-f]{64}$').hasMatch(token);
}

abstract interface class ProtectedRelayProvider {
  Future<ProtectedRelayEndpoint> protectedRelayEndpoint();
}

final class PlatformProtectedRelayProvider implements ProtectedRelayProvider {
  static const _channel = MethodChannel('project.vpn/tunnel.v1');

  @override
  Future<ProtectedRelayEndpoint> protectedRelayEndpoint() async {
    final value = await _channel.invokeMapMethod<String, Object?>(
      'protectedRelayRead',
    );
    final port = value?['port'];
    final token = value?['token'];
    if (port is! int || token is! String) {
      throw const SocketException('Protected relay unavailable');
    }
    final endpoint = ProtectedRelayEndpoint(port: port, token: token);
    if (!endpoint.isValid) {
      throw const SocketException('Protected relay unavailable');
    }
    return endpoint;
  }
}

typedef ProtectedSocketFactory =
    Future<ConnectionTask<Socket>> Function(
      Uri uri,
      String? proxyHost,
      int? proxyPort,
    );

/// Uses an authenticated loopback relay only for the configured API origin.
/// With a DIRECT connectionFactory, HttpClient uses exactly the supplied socket.
/// The relay is opaque TCP: finish verified TLS here before HttpClient sees it.
ProtectedSocketFactory protectedApiSocketFactory(
  Uri apiOrigin,
  ProtectedRelayProvider relayProvider,
) {
  if (apiOrigin.scheme != 'https' ||
      apiOrigin.host.isEmpty ||
      apiOrigin.userInfo.isNotEmpty ||
      apiOrigin.hasQuery ||
      apiOrigin.hasFragment ||
      (apiOrigin.path.isNotEmpty && apiOrigin.path != '/')) {
    throw ArgumentError.value(apiOrigin, 'apiOrigin');
  }

  return (uri, proxyHost, proxyPort) async {
    if (proxyHost != null ||
        proxyPort != null ||
        uri.scheme != 'https' ||
        uri.host != apiOrigin.host ||
        uri.port != apiOrigin.port ||
        uri.userInfo.isNotEmpty) {
      throw const SocketException('Protected API origin rejected');
    }

    final endpoint = await relayProvider.protectedRelayEndpoint();
    if (!endpoint.isValid) {
      throw const SocketException('Protected relay unavailable');
    }

    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      endpoint.port,
      timeout: const Duration(seconds: 5),
    );
    try {
      socket.add(ascii.encode('DETOUR-RELAY/1 ${endpoint.token}\r\n'));
      await socket.flush();
      final result = Completer<Socket>();
      SecureSocket? upgraded;
      void fail() {
        upgraded?.destroy();
        socket.destroy();
        if (!result.isCompleted) {
          result.completeError(
            const SocketException('Protected TLS unavailable'),
          );
        }
      }

      // The loopback peer is not the TLS identity. Use the pinned origin for
      // both SNI and the default platform trust/hostname checks. No fallback.
      unawaited(
        SecureSocket.secure(socket, host: apiOrigin.host).then<void>((secure) {
          if (result.isCompleted) {
            secure.destroy(); // cancelled or timed out during the handshake
          } else {
            upgraded = secure;
            result.complete(secure);
          }
        }, onError: (Object _) => fail()),
      );
      return ConnectionTask.fromSocket<Socket>(result.future, fail);
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  };
}

HttpClient protectedApiHttpClient(
  Uri apiOrigin,
  ProtectedRelayProvider relayProvider,
) {
  final client = HttpClient();
  client.connectionTimeout = const Duration(seconds: 5);
  client.findProxy = (uri) => 'DIRECT';
  client.connectionFactory = protectedApiSocketFactory(
    apiOrigin,
    relayProvider,
  );
  return client;
}
