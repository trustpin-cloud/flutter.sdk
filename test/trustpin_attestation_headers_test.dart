import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';
import 'package:trustpin_sdk/trustpin_sdk_platform_interface.dart';

const _header = 'TrustPin-Attestation';

/// A platform whose "attestation provider" answers for [attestedHosts] with
/// `token-<host>`, as the native provider registered by trustpin_attest would.
class _AttestingPlatform extends TrustPinSDKPlatform
    with MockPlatformInterfaceMixin {
  final Set<String> attestedHosts;
  final List<String> validatedHosts = [];
  final List<_HeadersCall> headerCalls = [];
  Object? throwOnHeaders;

  _AttestingPlatform({this.attestedHosts = const {}});

  Map<String, String> _provider(String url) {
    final uri = Uri.parse(url);
    if (uri.scheme != 'https' || !attestedHosts.contains(uri.host)) {
      return const {};
    }
    return {_header: 'token-${uri.host}'};
  }

  @override
  Future<Map<Object?, Object?>> validateConnection(
    String host, {
    int port = 443,
    int? timeoutMs,
    String? instanceId,
  }) async {
    validatedHosts.add(host);
    if (host == 'mitm.example.com') {
      throw PlatformException(code: 'PINS_MISMATCH', message: 'mismatch');
    }
    return const {
      'isAccepted': true,
      'matchedPin': 'leafKey',
      'caCoverage': 'notConfigured'
    };
  }

  @override
  Future<Map<String, String>> attestationHeaders(
    String url, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? instanceId,
  }) async {
    headerCalls.add(_HeadersCall(
        'attestationHeaders', url, method, Map.of(headers), instanceId));
    final error = throwOnHeaders;
    if (error != null) throw error;
    return _provider(url);
  }

  @override
  Future<Map<String, String>> redirectedRequestHeaders(
    String url, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? instanceId,
  }) async {
    headerCalls.add(_HeadersCall(
        'redirectedRequestHeaders', url, method, Map.of(headers), instanceId));
    final error = throwOnHeaders;
    if (error != null) throw error;
    return {
      for (final entry in headers.entries)
        if (entry.key.toLowerCase() != _header.toLowerCase())
          entry.key: entry.value,
      ..._provider(url),
    };
  }
}

class _HeadersCall {
  final String name;
  final String url;
  final String method;
  final Map<String, String> headers;
  final String? instanceId;

  _HeadersCall(this.name, this.url, this.method, this.headers, this.instanceId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _AttestingPlatform platform;

  setUp(() {
    platform = _AttestingPlatform(
      attestedHosts: {'api.example.com', 'eu.example.com'},
    );
    TrustPinSDKPlatform.instance = platform;
  });

  group('TrustPin.attestationHeaders', () {
    test('returns the provider headers for an attested HTTPS URL', () async {
      final headers = await TrustPin.shared.attestationHeaders(
        Uri.parse('https://api.example.com/home'),
        method: 'POST',
        headers: {'Authorization': 'Bearer abc'},
      );

      expect(headers, {_header: 'token-api.example.com'});
      final call = platform.headerCalls.single;
      expect(call.method, 'POST');
      expect(call.headers, {'Authorization': 'Bearer abc'});
      expect(call.instanceId, isNull);
    });

    test('passes the named instance id', () async {
      await TrustPin.instance('com.example.lib')
          .attestationHeaders(Uri.parse('https://api.example.com/'));

      expect(platform.headerCalls.single.instanceId, 'com.example.lib');
    });

    test('leaves the HTTPS rule to the native SDK', () async {
      final headers = await TrustPin.shared
          .attestationHeaders(Uri.parse('http://api.example.com/'));

      expect(headers, isEmpty);
      expect(platform.headerCalls.single.url, 'http://api.example.com/');
    });

    test('never throws: a platform error gives no headers', () async {
      platform.throwOnHeaders =
          PlatformException(code: 'ATTESTATION_HEADERS_ERROR');

      final headers = await TrustPin.shared
          .attestationHeaders(Uri.parse('https://api.example.com/'));

      expect(headers, isEmpty);
    });
  });

  group('TrustPin.redirectedRequestHeaders', () {
    test('never throws: a platform error removes the attestation header',
        () async {
      platform.throwOnHeaders = MissingPluginException();

      final headers = await TrustPin.shared.redirectedRequestHeaders(
        Uri.parse('https://other.example.com/'),
        headers: {'trustpin-attestation': 'old', 'Accept': 'text/plain'},
      );

      expect(headers, {'Accept': 'text/plain'});
    });
  });
}
