import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';
import 'package:trustpin_sdk/trustpin_sdk_method_channel.dart';
import 'package:trustpin_sdk/trustpin_sdk_platform_interface.dart';

class _RecordingPlatform extends TrustPinSDKPlatform
    with MockPlatformInterfaceMixin {
  final List<_ValidateCall> calls = [];

  /// Optional override: when set, validateConnection throws this exception
  /// instead of completing successfully.
  Object? throwOnValidate;

  @override
  Future<void> setup(
    String organizationId,
    String projectId,
    String publicKey, {
    Uri? configurationURL,
    String mode = 'strict',
    String? instanceId,
    String? embeddedConfigurationFile,
  }) =>
      Future.value();

  @override
  Future<void> setLogLevel(String logLevel, {String? instanceId}) =>
      Future.value();

  /// The reply the platform sends for a successful validation.
  Map<Object?, Object?> reply = const {
    'isAccepted': true,
    'matchedPin': 'leafKey',
    'caCoverage': 'notConfigured',
  };

  @override
  Future<Map<Object?, Object?>> validateConnection(
    String host, {
    int port = 443,
    int? timeoutMs,
    String? instanceId,
  }) {
    calls.add(_ValidateCall(host, port, timeoutMs, instanceId));
    final err = throwOnValidate;
    if (err != null) {
      return Future.error(err);
    }
    return Future.value(reply);
  }
}

/// Every wire string the native bridges send, and the Dart value it decodes to.
const _matchedPinWire = {
  'leafCertificate': TrustPinMatchedPin.leafCertificate,
  'leafKey': TrustPinMatchedPin.leafKey,
  'issuerKey': TrustPinMatchedPin.issuerKey,
  'rootKey': TrustPinMatchedPin.rootKey,
  'noPin': TrustPinMatchedPin.noPin,
};

const _caCoverageWire = {
  'matched': TrustPinCACoverage.matched,
  'notMatched': TrustPinCACoverage.notMatched,
  'notConfigured': TrustPinCACoverage.notConfigured,
  'unsupported': TrustPinCACoverage.unsupported,
  'expired': TrustPinCACoverage.expired,
  'ineligibleOrigin': TrustPinCACoverage.ineligibleOrigin,
  'invalidPolicy': TrustPinCACoverage.invalidPolicy,
  'unavailable': TrustPinCACoverage.unavailable,
};

Future<TrustPinException> _rejection(Future<Object?> call) async {
  try {
    await call;
  } on TrustPinException catch (e) {
    return e;
  }
  fail('Expected TrustPinException');
}

class _ValidateCall {
  final String host;
  final int port;
  final int? timeoutMs;
  final String? instanceId;
  _ValidateCall(this.host, this.port, this.timeoutMs, this.instanceId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TrustPin.validateConnection', () {
    late _RecordingPlatform mock;

    setUp(() {
      mock = _RecordingPlatform();
      TrustPinSDKPlatform.instance = mock;
    });

    test('forwards default port and null timeout/instanceId for shared',
        () async {
      await TrustPin.shared.validateConnection('api.example.com');

      expect(mock.calls, hasLength(1));
      expect(mock.calls.single.host, 'api.example.com');
      expect(mock.calls.single.port, 443);
      expect(mock.calls.single.timeoutMs, isNull);
      expect(mock.calls.single.instanceId, isNull);
    });

    test('converts Duration timeout to milliseconds', () async {
      await TrustPin.shared.validateConnection(
        'api.example.com',
        timeout: const Duration(seconds: 7),
      );

      expect(mock.calls.single.timeoutMs, 7000);
    });

    test('forwards custom port', () async {
      await TrustPin.shared.validateConnection(
        'api.example.com',
        port: 8443,
      );

      expect(mock.calls.single.port, 8443);
    });

    test('forwards instanceId for named instances', () async {
      final named = TrustPin.instance('lib.networking');
      await named.validateConnection('api.example.com');

      expect(mock.calls.single.instanceId, 'lib.networking');
    });

    test('omits instanceId for the shared instance', () async {
      await TrustPin.shared.validateConnection('api.example.com');

      expect(mock.calls.single.instanceId, isNull);
    });

    test('returns normally when platform completes successfully', () {
      expect(
        () async => TrustPin.shared.validateConnection('api.example.com'),
        returnsNormally,
      );
    });

    test('wraps PlatformException as TrustPinException with same code',
        () async {
      mock.throwOnValidate = PlatformException(
        code: 'PINS_MISMATCH',
        message: 'no match',
      );

      try {
        await TrustPin.shared.validateConnection('api.example.com');
        fail('Expected TrustPinException');
      } on TrustPinException catch (e) {
        expect(e.code, 'PINS_MISMATCH');
        expect(e.isPinsMismatch, isTrue);
      }
    });

    test('maps FETCH_CERTIFICATE_TIMEOUT through isFetchCertificateTimeout',
        () async {
      mock.throwOnValidate = PlatformException(
        code: 'FETCH_CERTIFICATE_TIMEOUT',
        message: 'timed out',
      );

      try {
        await TrustPin.shared.validateConnection(
          'api.example.com',
          timeout: const Duration(milliseconds: 1),
        );
        fail('Expected TrustPinException');
      } on TrustPinException catch (e) {
        expect(e.isFetchCertificateTimeout, isTrue);
      }
    });

    test('preserves VALIDATE_CONNECTION_ERROR code on generic failures',
        () async {
      mock.throwOnValidate = PlatformException(
        code: 'VALIDATE_CONNECTION_ERROR',
        message: 'something went wrong',
      );

      try {
        await TrustPin.shared.validateConnection('api.example.com');
        fail('Expected TrustPinException');
      } on TrustPinException catch (e) {
        expect(e.code, 'VALIDATE_CONNECTION_ERROR');
      }
    });
  });

  group('TrustPin.validateConnection outcome', () {
    late _RecordingPlatform mock;

    setUp(() {
      mock = _RecordingPlatform();
      TrustPinSDKPlatform.instance = mock;
    });

    test('returns outcome', () async {
      mock.reply = const {
        'isAccepted': true,
        'matchedPin': 'issuerKey',
        'caCoverage': 'matched',
      };

      final outcome =
          await TrustPin.shared.validateConnection('api.example.com');

      expect(outcome.isAccepted, isTrue);
      expect(outcome.matchedPin, TrustPinMatchedPin.issuerKey);
      expect(outcome.caCoverage, TrustPinCACoverage.matched);
    });

    test('decodes every matchedPin', () {
      expect(_matchedPinWire.values.toSet(), TrustPinMatchedPin.values.toSet(),
          reason: 'every Dart value has a wire string');
      _matchedPinWire.forEach((wire, value) {
        final outcome = TrustPinVerificationOutcome.fromMap({
          'isAccepted': true,
          'matchedPin': wire,
          'caCoverage': 'notConfigured',
        });
        expect(outcome.matchedPin, value, reason: wire);
      });
    });

    test('decodes every caCoverage', () {
      expect(_caCoverageWire.values.toSet(), TrustPinCACoverage.values.toSet(),
          reason: 'every Dart value has a wire string');
      _caCoverageWire.forEach((wire, value) {
        final outcome = TrustPinVerificationOutcome.fromMap({
          'isAccepted': false,
          'matchedPin': 'noPin',
          'caCoverage': wire,
        });
        expect(outcome.caCoverage, value, reason: wire);
        expect(outcome.isAccepted, isFalse);
      });
    });

    test('an unknown or missing value fails closed', () async {
      for (final reply in <Map<Object?, Object?>>[
        const {},
        const {'isAccepted': true, 'matchedPin': 'leafKey'},
        const {
          'isAccepted': true,
          'matchedPin': 'LEAF_KEY',
          'caCoverage': 'matched',
        },
        const {
          'isAccepted': true,
          'matchedPin': 'leafKey',
          'caCoverage': 'somethingNew',
        },
        const {
          'isAccepted': 'true',
          'matchedPin': 'leafKey',
          'caCoverage': 'matched',
        },
      ]) {
        mock.reply = reply;
        final e = await _rejection(
            TrustPin.shared.validateConnection('api.example.com'));
        expect(e.code, 'VALIDATE_CONNECTION_ERROR', reason: '$reply');
      }
    });

    test('a reply that is not accepted fails closed', () async {
      mock.reply = const {
        'isAccepted': false,
        'matchedPin': 'noPin',
        'caCoverage': 'notMatched',
      };

      final e = await _rejection(
          TrustPin.shared.validateConnection('api.example.com'));
      expect(e.code, 'VALIDATE_CONNECTION_ERROR');
    });
  });

  group('MethodChannelTrustPinSDK.validateConnection', () {
    late MethodChannelTrustPinSDK platform;
    late List<MethodCall> calls;
    Object? reply;

    setUp(() {
      platform = MethodChannelTrustPinSDK();
      calls = [];
      reply = const {
        'isAccepted': true,
        'matchedPin': 'rootKey',
        'caCoverage': 'unsupported',
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform.methodChannel, (call) async {
        calls.add(call);
        return reply;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform.methodChannel, null);
    });

    test('null timeout omits timeoutMs', () async {
      await platform.validateConnection('api.example.com');

      final args = calls.single.arguments as Map;
      expect(args.containsKey('timeoutMs'), isFalse);
      expect(args['host'], 'api.example.com');
      expect(args['port'], 443);
    });

    test('a timeout is sent in milliseconds', () async {
      await platform.validateConnection('api.example.com', timeoutMs: 15000);

      expect((calls.single.arguments as Map)['timeoutMs'], 15000);
    });

    test('returns the reply map', () async {
      final map = await platform.validateConnection('api.example.com');

      expect(map['matchedPin'], 'rootKey');
      expect(map['caCoverage'], 'unsupported');
    });

    test('a null reply fails closed through TrustPin', () async {
      reply = null;
      final previous = TrustPinSDKPlatform.instance;
      TrustPinSDKPlatform.instance = platform;
      addTearDown(() => TrustPinSDKPlatform.instance = previous);

      final e = await _rejection(
          TrustPin.shared.validateConnection('api.example.com'));
      expect(e.code, 'VALIDATE_CONNECTION_ERROR');
    });
  });

  group('TrustPin.validateConnection host guard', () {
    late _RecordingPlatform mock;

    setUp(() {
      mock = _RecordingPlatform();
      TrustPinSDKPlatform.instance = mock;
    });

    Future<void> expectRejected(String host) async {
      final e = await _rejection(TrustPin.shared.validateConnection(host));
      expect(e.code, 'INVALID_ARGUMENTS', reason: host);
      expect(e.message, contains('pass the host only, in ASCII form'),
          reason: host);
      expect(mock.calls, isEmpty, reason: '$host must not reach the platform');
    }

    test('rejects url', () async {
      await expectRejected('https://api.example.com');
      await expectRejected('https://api.example.com/');
      await expectRejected('api.example.com/path');
    });

    test('rejects host with port', () async {
      await expectRejected('api.example.com:443');
      await expectRejected('[::1]:443');
      await expectRejected('[::1]');
    });

    test('rejects userinfo', () async {
      await expectRejected('user@api.example.com');
      await expectRejected('user:pass@api.example.com');
    });

    test('rejects whitespace, an empty host and a non-ASCII host', () async {
      await expectRejected('');
      await expectRejected(' api.example.com');
      await expectRejected('api.example.com\n');
      await expectRejected('api example.com');
      await expectRejected('bücher.example');
    });

    test('accepts IPv6 literal', () async {
      await TrustPin.shared.validateConnection('::1');
      await TrustPin.shared.validateConnection('2001:db8::1');

      expect(mock.calls.map((c) => c.host), ['::1', '2001:db8::1']);
    });

    test('accepts a host name, an xn-- name and an IPv4 address', () async {
      await TrustPin.shared.validateConnection('api.example.com');
      await TrustPin.shared.validateConnection('xn--bcher-kva.example');
      await TrustPin.shared.validateConnection('192.0.2.1');

      expect(mock.calls, hasLength(3));
    });
  });
}
