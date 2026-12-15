// TEST ONLY. No Android service, real account, production network or signing key.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/api.dart';
import 'package:vpn_client/protected_api_transport.dart';
import 'package:vpn_client/session_store.dart';

const _origin = 'https://api.example.test';
const _token =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

class _Loopback implements ProtectedRelayProvider, SessionStore {
  _Loopback(this.port);
  final int port;
  int writes = 0;

  @override
  Future<ProtectedRelayEndpoint> protectedRelayEndpoint() async =>
      ProtectedRelayEndpoint(port: port, token: _token);

  @override
  Future<Map<String, dynamic>?> read() async => {
    'origin': _origin,
    'refresh_token': 'TEST ONLY synthetic session',
  };

  @override
  Future<void> write(Map<String, dynamic>? value) async => writes++;
}

// Test-only, short-lived, in-memory certificate. No credentials in source or on disk.
Future<SecurityContext> _serverIdentity(String host, bool trusted) async {
  const gitOpenSSL = r'C:\Program Files\Git\usr\bin\openssl.exe';
  final executable = Platform.isWindows && File(gitOpenSSL).existsSync()
      ? gitOpenSSL
      : 'openssl';
  final result = await Process.run(executable, [
    'req',
    '-new',
    '-x509',
    '-newkey',
    'ec',
    '-pkeyopt',
    'ec_paramgen_curve:prime256v1',
    '-nodes',
    '-days',
    '1',
    '-subj',
    '/CN=$host',
    '-addext',
    'subjectAltName=DNS:$host',
    '-keyout',
    '-',
    '-out',
    '-',
  ]).timeout(const Duration(seconds: 10));
  if (result.exitCode != 0)
    throw StateError('Test certificate generation failed');
  final pem = result.stdout as String;
  final split = pem.indexOf('-----BEGIN CERTIFICATE-----');
  if (split <= 0) throw StateError('Missing test certificate');
  final certificate = ascii.encode(pem.substring(split));
  // This test file runs in a separate test isolate. Production has no CA override.
  if (trusted)
    SecurityContext.defaultContext.setTrustedCertificatesBytes(certificate);
  return SecurityContext()
    ..useCertificateChainBytes(certificate)
    ..usePrivateKeyBytes(ascii.encode(pem.substring(0, split)));
}

// Forward opaque bytes exactly like the native relay, after its fixed preface.
Future<void> _forward(Socket client, int port) async {
  Socket? upstream;
  try {
    final remote = upstream = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
    );
    var skip = ascii.encode('DETOUR-RELAY/1 $_token\r\n').length;
    await Future.wait([
      remote.cast<List<int>>().pipe(client),
      client
          .map<List<int>>((chunk) {
            final count = skip.clamp(0, chunk.length);
            skip -= count;
            return chunk.sublist(count);
          })
          .pipe(remote),
    ], eagerError: true);
  } on SocketException {
    // Expected if the verifier rejects the certificate.
  } finally {
    upstream?.destroy();
    client.destroy();
  }
}

void main() {
  test(
    'cancel during a stalled TLS handshake rejects the pending socket',
    () async {
      final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(relay.close);
      final getSocket = protectedApiSocketFactory(
        Uri.parse(_origin),
        _Loopback(relay.port),
      );
      final accepted = relay.first;
      final task = await getSocket(Uri.parse(_origin), null, null);
      final peer = await accepted;
      addTearDown(peer.destroy);
      final attempt = expectLater(task.socket, throwsA(isA<SocketException>()));
      await Future<void>.delayed(const Duration(milliseconds: 25));
      task.cancel();
      await attempt.timeout(const Duration(seconds: 1));
    },
  );

  test(
    'a stalled TLS peer cannot outlive the client connection timeout',
    () async {
      final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(relay.close);
      final client = protectedApiHttpClient(
        Uri.parse(_origin),
        _Loopback(relay.port),
      );
      addTearDown(() => client.close(force: true));
      client.connectionTimeout = const Duration(milliseconds: 200);
      final accepted = relay.first;
      final attempt = expectLater(
        client.getUrl(Uri.parse(_origin)),
        throwsA(isA<SocketException>()),
      );
      final peer = await accepted;
      addTearDown(peer.destroy);
      await attempt.timeout(const Duration(seconds: 2));
    },
  );
  for (final (host, trust, allow) in [
    ('api.example.test', true, true),
    ('wrong.example.test', true, false),
    ('api.example.test', false, false),
  ]) {
    test(
      'relay TLS: host $host trusted=$trust permits refresh=$allow',
      () async {
        final identity = await _serverIdentity(host, trust);
        final origin = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          identity,
        );
        addTearDown(() => origin.close(force: true));
        var requests = 0;
        origin.listen(
          (request) async {
            requests++;
            await request.drain<void>();
            request.response.write(
              jsonEncode({
                'access_token': 'TEST ONLY access',
                'refresh_token': 'TEST ONLY rotated',
              }),
            );
            await request.response.close();
          },
          onError: (Object _) {},
        ); // Failed TLS handshakes never dispatch HTTP.
        final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(relay.close);
        relay.listen((socket) => _forward(socket, origin.port));
        final stub = _Loopback(relay.port);
        final api = Api.protected(
          Uri.parse(_origin),
          relayProvider: stub,
          store: stub,
        );
        addTearDown(api.close);
        if (allow) {
          await api.restoreSession();
        } else {
          await expectLater(api.restoreSession(), throwsA(isA<ClientError>()));
        }
        expect(api.authenticated, allow);
        expect(stub.writes, allow ? 1 : 0);
        expect(requests, allow ? 1 : 0);
      },
    );
  }

  test('headless API session refresh starts TLS before any HTTP', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final stub = _Loopback(server.port);
    final api = Api.protected(
      Uri.parse(_origin),
      relayProvider: stub,
      store: stub,
    );
    addTearDown(api.close);
    final accepted = server.first;
    final attempt = expectLater(
      api.restoreSession(),
      throwsA(
        isA<ClientError>().having((e) => e.code, 'code', 'network_unavailable'),
      ),
    );
    final peer = await accepted.timeout(const Duration(seconds: 3));
    addTearDown(peer.destroy);
    final prefix = ascii.encode('DETOUR-RELAY/1 $_token\r\n');
    final data = await peer
        .expand<int>((bytes) => bytes)
        .take(prefix.length + 6)
        .toList()
        .timeout(const Duration(seconds: 3));
    peer.destroy(); // No TLS endpoint: must fail closed, never retry over raw TCP.
    await attempt;
    expect(data.take(prefix.length), prefix);
    final record = data.skip(prefix.length).toList();
    expect(
      record.first,
      0x16,
      reason: 'TLS handshake record, not an HTTP request',
    );
    expect(record[1], 0x03);
    expect(record[5], 0x01, reason: 'ClientHello');
    expect(api.authenticated, isFalse);
    expect(stub.writes, 0);
  });
}
