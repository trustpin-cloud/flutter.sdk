import 'package:flutter_test/flutter_test.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

void main() {
  group('TrustPinException 8.0.0 getters', () {
    const others = [
      'INVALID_PROJECT_CONFIG',
      'PINS_MISMATCH',
      'INVALID_SERVER_CERT',
      'CONNECTION_FAILED',
    ];

    void expectOnlyOwnCode(
        String code, bool Function(TrustPinException) getter) {
      expect(getter(TrustPinException(code, 'msg')), isTrue,
          reason: '$code getter must be true for its own code');
      for (final other in others) {
        expect(getter(TrustPinException(other, 'msg')), isFalse,
            reason: '$code getter must be false for $other');
      }
    }

    test('isPlatformTrustFailed', () {
      expectOnlyOwnCode(
          'PLATFORM_TRUST_FAILED', (e) => e.isPlatformTrustFailed);
    });

    test('isHandshakeRejected', () {
      expectOnlyOwnCode('HANDSHAKE_REJECTED', (e) => e.isHandshakeRejected);
    });

    test('isInsecureRedirect', () {
      expectOnlyOwnCode('INSECURE_REDIRECT', (e) => e.isInsecureRedirect);
    });

    test('a platform trust failure is not reported as a setup problem', () {
      const e = TrustPinException('PLATFORM_TRUST_FAILED', 'msg');
      expect(e.isInvalidProjectConfig, isFalse);
      expect(e.isConfigIntegrityFailed, isFalse);
    });
  });
}
