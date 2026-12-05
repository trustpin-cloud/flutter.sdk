// package:http's client conformance suite against TrustPinHttpClient, on a
// device, simulator or macOS (plan F11):
//
//   flutter test integration_test/http_conformance_test.dart -d <device>
//
// The suite's servers are plain-HTTP loopback servers in the test process,
// so nothing is pinned: this checks the transport's plumbing (bodies,
// streaming, headers, redirects, errors, abort), not TrustPin. Plain `http`
// URLs go through the same native client as `https` ones (AM-242). No
// TrustPin setup is needed for them.
//
// Background isolates: the transport is a platform channel, so a background
// isolate calls BackgroundIsolateBinaryMessenger.ensureInitialized with the
// root isolate's token before its first request; the client factory below
// does that when it runs outside the root isolate.
//
// Documented exclusions, as flags:
// - canSendCookieHeaders, canReceiveSetCookieHeaders: cookies are left to
//   the app; Set-Cookie of intermediate redirect hops does not reach Dart.
//
// Reason phrase: Apple reports the standard RFC 9110 phrase for the status
// code, not the server's (AM-243); OkHttp reports the server's, none on
// HTTP/2.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_client_conformance_tests/http_client_conformance_tests.dart';
import 'package:integration_test/integration_test.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final rootIsolateToken = RootIsolateToken.instance!;
  TrustPinHttpClient client() {
    if (RootIsolateToken.instance == null) {
      BackgroundIsolateBinaryMessenger.ensureInitialized(rootIsolateToken);
    }
    return TrustPinHttpClient();
  }

  group('TrustPinHttpClient conformance', () {
    testAll(
      client,
      canStreamRequestBody: true,
      canStreamResponseBody: true,
      redirectAlwaysAllowed: false,
      canWorkInIsolates: true,
      preservesMethodCase: false,
      supportsFoldedHeaders: true,
      canSendCookieHeaders: false,
      canReceiveSetCookieHeaders: false,
      supportsMultipartRequest: true,
      supportsAbort: true,
    );
  });
}
