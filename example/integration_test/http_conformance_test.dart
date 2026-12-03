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
// Documented exclusions, as flags:
// - canWorkInIsolates: the transport is a platform channel; a background
//   isolate must call BackgroundIsolateBinaryMessenger.ensureInitialized
//   first, which the suite's isolate does not.
// - canSendCookieHeaders, canReceiveSetCookieHeaders: cookies are left to
//   the app; Set-Cookie of intermediate redirect hops does not reach Dart.
// - Reason phrase: Apple reports HTTPURLResponse.localizedString, not the
//   server's phrase, and OkHttp reports none on HTTP/2.
import 'package:flutter_test/flutter_test.dart';
import 'package:http_client_conformance_tests/http_client_conformance_tests.dart';
import 'package:integration_test/integration_test.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('TrustPinHttpClient conformance', () {
    testAll(
      TrustPinHttpClient.new,
      canStreamRequestBody: true,
      canStreamResponseBody: true,
      redirectAlwaysAllowed: false,
      canWorkInIsolates: false,
      preservesMethodCase: false,
      supportsFoldedHeaders: true,
      canSendCookieHeaders: false,
      canReceiveSetCookieHeaders: false,
      supportsMultipartRequest: true,
      supportsAbort: true,
    );
  });
}
