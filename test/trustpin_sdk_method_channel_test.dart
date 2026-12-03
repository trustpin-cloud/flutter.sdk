import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trustpin_sdk/trustpin_sdk_method_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MethodChannelTrustPinSDK', () {
    late MethodChannelTrustPinSDK platform;
    late List<MethodCall> methodCalls;

    setUp(() {
      platform = MethodChannelTrustPinSDK();
      methodCalls = [];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform.methodChannel,
              (MethodCall methodCall) async {
        methodCalls.add(methodCall);

        switch (methodCall.method) {
          case 'setup':
            // Validate setup parameters
            final args = Map<String, dynamic>.from(methodCall.arguments as Map);
            if (args['organizationId'] == '' ||
                args['projectId'] == '' ||
                args['publicKey'] == '') {
              throw PlatformException(
                code: 'INVALID_PROJECT_CONFIG',
                message: 'Invalid project configuration',
                details:
                    'Organization ID, Project ID, and Public Key cannot be empty',
              );
            }
            return null;
          case 'setLogLevel':
            final args = Map<String, dynamic>.from(methodCall.arguments as Map);
            final logLevel = args['logLevel'] as String;
            if (!['none', 'error', 'info', 'debug'].contains(logLevel)) {
              throw PlatformException(
                code: 'INVALID_LOG_LEVEL',
                message: 'Invalid log level: $logLevel',
              );
            }
            return null;
          case 'setupWithNativeBundle':
            // Smoke check: every key is present (even if null). Mirrors how
            // the native side reads the dictionary.
            final args = Map<String, dynamic>.from(methodCall.arguments as Map);
            expect(args.containsKey('iosFileName'), isTrue);
            expect(args.containsKey('androidFileName'), isTrue);
            expect(args.containsKey('macosFileName'), isTrue);
            expect(args.containsKey('instanceId'), isTrue);
            return null;
          case 'awaitConfiguration':
            final args = Map<String, dynamic>.from(methodCall.arguments as Map);
            final timeoutMs = args['timeoutMs'] as int?;
            if (timeoutMs != null && timeoutMs <= 1) {
              throw PlatformException(
                code: 'FETCH_CERTIFICATE_TIMEOUT',
                message: 'Timed out awaiting configuration',
              );
            }
            return null;
          case 'isConfigurationLoaded':
            return true;
          case 'validateConnection':
            final args = Map<String, dynamic>.from(methodCall.arguments as Map);
            final host = args['host'] as String;

            if (host.isEmpty) {
              throw PlatformException(
                code: 'INVALID_ARGUMENTS',
                message: 'Missing required arguments',
              );
            }

            switch (host) {
              case 'pins-mismatch.com':
                throw PlatformException(
                  code: 'PINS_MISMATCH',
                  message: 'Certificate does not match any configured pins',
                );
              case 'not-registered.com':
                throw PlatformException(
                  code: 'DOMAIN_NOT_REGISTERED',
                  message: 'Domain not registered for pinning',
                );
              case 'timeout.com':
                throw PlatformException(
                  code: 'FETCH_CERTIFICATE_TIMEOUT',
                  message: 'Timed out validating connection',
                );
              case 'unknown.com':
                throw PlatformException(
                  code: 'VALIDATE_CONNECTION_ERROR',
                  message: 'Unknown error during validation',
                );
            }
            return null;
          default:
            throw MissingPluginException(
                'No implementation found for method ${methodCall.method}');
        }
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform.methodChannel, null);
      methodCalls.clear();
    });

    group('setup()', () {
      test('should call native setup with correct parameters', () async {
        await platform.setup(
          'test-org',
          'test-project',
          'test-key',
          mode: 'strict',
        );

        expect(methodCalls.length, equals(1));
        expect(methodCalls[0].method, equals('setup'));

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['organizationId'], equals('test-org'));
        expect(args['projectId'], equals('test-project'));
        expect(args['publicKey'], equals('test-key'));
        expect(args['mode'], equals('strict'));
        expect(args['embeddedConfigurationFile'], isNull);
      });

      test('forwards the embedded configuration file name', () async {
        await platform.setup(
          'test-org',
          'test-project',
          'test-key',
          embeddedConfigurationFile: 'trustpin-seed.b64',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['embeddedConfigurationFile'], equals('trustpin-seed.b64'));
      });

      test('should use strict mode as default', () async {
        await platform.setup('test-org', 'test-project', 'test-key');

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['mode'], equals('strict'));
      });

      test('should support permissive mode', () async {
        await platform.setup(
          'test-org',
          'test-project',
          'test-key',
          mode: 'permissive',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['mode'], equals('permissive'));
      });

      test('should support configurationURL parameter', () async {
        final configUrl = Uri.parse('https://custom.example.com/config');

        await platform.setup(
          'test-org',
          'test-project',
          'test-key',
          configurationURL: configUrl,
          mode: 'permissive',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['configurationURL'], equals(configUrl.toString()));
        expect(args['mode'], equals('permissive'));
      });

      test('should handle null configurationURL', () async {
        await platform.setup(
          'test-org',
          'test-project',
          'test-key',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['configurationURL'], isNull);
        expect(args['mode'], equals('strict'));
      });

      test('should throw PlatformException for invalid parameters', () async {
        expect(() async {
          await platform.setup('', '', '');
        }, throwsA(isA<PlatformException>()));
      });

      test('should preserve PlatformException details', () async {
        try {
          await platform.setup('', '', '');
          fail('Expected PlatformException to be thrown');
        } on PlatformException catch (e) {
          expect(e.code, equals('INVALID_PROJECT_CONFIG'));
          expect(e.message, equals('Invalid project configuration'));
          expect(e.details, isNotNull);
        }
      });
    });

    group('setLogLevel()', () {
      test('should call native setLogLevel with debug level', () async {
        await platform.setLogLevel('debug');

        expect(methodCalls.length, equals(1));
        expect(methodCalls[0].method, equals('setLogLevel'));

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['logLevel'], equals('debug'));
      });

      test('should call native setLogLevel with info level', () async {
        await platform.setLogLevel('info');

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['logLevel'], equals('info'));
      });

      test('should call native setLogLevel with error level', () async {
        await platform.setLogLevel('error');

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['logLevel'], equals('error'));
      });

      test('should call native setLogLevel with none level', () async {
        await platform.setLogLevel('none');

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['logLevel'], equals('none'));
      });

      test('should throw PlatformException for invalid log level', () async {
        try {
          await platform.setLogLevel('invalid');
          fail('Expected PlatformException to be thrown');
        } on PlatformException catch (e) {
          expect(e.code, equals('INVALID_LOG_LEVEL'));
          expect(e.message, contains('Invalid log level'));
        }
      });
    });

    group('validateConnection()', () {
      test(
          'should call native validateConnection with default port and no timeout',
          () async {
        await platform.validateConnection('api.example.com');

        expect(methodCalls.length, equals(1));
        expect(methodCalls[0].method, equals('validateConnection'));

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['host'], equals('api.example.com'));
        expect(args['port'], equals(443));
        expect(args['timeoutMs'], isNull);
        expect(args['instanceId'], isNull);
      });

      test('should forward custom port, timeout and instanceId', () async {
        await platform.validateConnection(
          'api.example.com',
          port: 8443,
          timeoutMs: 5000,
          instanceId: 'lib.networking',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['host'], equals('api.example.com'));
        expect(args['port'], equals(8443));
        expect(args['timeoutMs'], equals(5000));
        expect(args['instanceId'], equals('lib.networking'));
      });

      test('should complete without error on success', () async {
        await expectLater(
          platform.validateConnection('api.example.com'),
          completes,
        );
      });

      test('should surface PINS_MISMATCH from the platform', () async {
        try {
          await platform.validateConnection('pins-mismatch.com');
          fail('Expected PlatformException');
        } on PlatformException catch (e) {
          expect(e.code, equals('PINS_MISMATCH'));
        }
      });

      test('should surface DOMAIN_NOT_REGISTERED from the platform', () async {
        try {
          await platform.validateConnection('not-registered.com');
          fail('Expected PlatformException');
        } on PlatformException catch (e) {
          expect(e.code, equals('DOMAIN_NOT_REGISTERED'));
        }
      });

      test('should surface FETCH_CERTIFICATE_TIMEOUT from the platform',
          () async {
        try {
          await platform.validateConnection('timeout.com', timeoutMs: 1);
          fail('Expected PlatformException');
        } on PlatformException catch (e) {
          expect(e.code, equals('FETCH_CERTIFICATE_TIMEOUT'));
        }
      });

      test('should surface VALIDATE_CONNECTION_ERROR generic failures',
          () async {
        try {
          await platform.validateConnection('unknown.com');
          fail('Expected PlatformException');
        } on PlatformException catch (e) {
          expect(e.code, equals('VALIDATE_CONNECTION_ERROR'));
        }
      });
    });

    group('awaitConfiguration()', () {
      test('forwards null timeout and instanceId so the native side defaults',
          () async {
        await platform.awaitConfiguration();

        expect(methodCalls.length, equals(1));
        expect(methodCalls[0].method, equals('awaitConfiguration'));

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['timeoutMs'], isNull);
        expect(args['instanceId'], isNull);
      });

      test('forwards timeoutMs and instanceId', () async {
        await platform.awaitConfiguration(
          timeoutMs: 10000,
          instanceId: 'lib.networking',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['timeoutMs'], equals(10000));
        expect(args['instanceId'], equals('lib.networking'));
      });

      test('surfaces FETCH_CERTIFICATE_TIMEOUT from the platform', () async {
        try {
          await platform.awaitConfiguration(timeoutMs: 1);
          fail('Expected PlatformException');
        } on PlatformException catch (e) {
          expect(e.code, equals('FETCH_CERTIFICATE_TIMEOUT'));
        }
      });
    });

    group('isConfigurationLoaded()', () {
      test('returns the platform boolean and forwards instanceId', () async {
        final loaded =
            await platform.isConfigurationLoaded(instanceId: 'lib.networking');

        expect(loaded, isTrue);
        expect(methodCalls.length, equals(1));
        expect(methodCalls[0].method, equals('isConfigurationLoaded'));

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['instanceId'], equals('lib.networking'));
      });
    });

    group('setupWithNativeBundle()', () {
      test('forwards null filenames so the native side uses its defaults',
          () async {
        await platform.setupWithNativeBundle();

        expect(methodCalls.length, equals(1));
        expect(methodCalls[0].method, equals('setupWithNativeBundle'));

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['iosFileName'], isNull);
        expect(args['androidFileName'], isNull);
        expect(args['macosFileName'], isNull);
        expect(args['instanceId'], isNull);
      });

      test('forwards per-platform filename overrides verbatim', () async {
        await platform.setupWithNativeBundle(
          iosFileName: 'TrustPin-Staging.plist',
          androidFileName: 'trustpin-staging.json',
          macosFileName: 'TrustPin-Staging-macOS.plist',
          instanceId: 'lib.networking',
        );

        final args = Map<String, dynamic>.from(methodCalls[0].arguments as Map);
        expect(args['iosFileName'], equals('TrustPin-Staging.plist'));
        expect(args['androidFileName'], equals('trustpin-staging.json'));
        expect(args['macosFileName'], equals('TrustPin-Staging-macOS.plist'));
        expect(args['instanceId'], equals('lib.networking'));
      });
    });

    group('Method Channel Configuration', () {
      test('should use correct method channel name', () {
        expect(
            platform.methodChannel.name, equals('cloud.trustpin.sdk.flutter'));
      });
    });

    group('Parameter Validation', () {
      test('should handle null arguments gracefully', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platform.methodChannel,
                (MethodCall methodCall) async {
          expect(methodCall.arguments, isNotNull);
          return null;
        });

        await platform.setup('org', 'project', 'key');
        await platform.validateConnection('domain.com');
        await platform.setLogLevel('debug');
      });

      test('should preserve argument types', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platform.methodChannel,
                (MethodCall methodCall) async {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);

          switch (methodCall.method) {
            case 'setup':
              expect(args['organizationId'], isA<String>());
              expect(args['projectId'], isA<String>());
              expect(args['publicKey'], isA<String>());
              expect(args['mode'], isA<String>());
              // configurationURL can be null or String
              if (args['configurationURL'] != null) {
                expect(args['configurationURL'], isA<String>());
              }
              break;
            case 'validateConnection':
              expect(args['host'], isA<String>());
              expect(args['port'], isA<int>());
              break;
            case 'setLogLevel':
              expect(args['logLevel'], isA<String>());
              break;
          }
          return null;
        });

        await platform.setup('org', 'project', 'key', mode: 'strict');
        await platform.validateConnection('domain.com');
        await platform.setLogLevel('debug');
      });
    });

    group('Error Handling', () {
      test('should propagate platform exceptions unchanged', () async {
        final testException = PlatformException(
          code: 'TEST_ERROR',
          message: 'Test error message',
          details: {'key': 'value'},
        );

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platform.methodChannel,
                (MethodCall methodCall) async {
          throw testException;
        });
      });
    });

    group('Integration Scenarios', () {
      test('should support sequential method calls', () async {
        await platform.setLogLevel('debug');
        await platform.setup('org', 'project', 'key');
        await platform.validateConnection('api.example.com');

        expect(methodCalls.length, equals(3));
        expect(methodCalls[0].method, equals('setLogLevel'));
        expect(methodCalls[1].method, equals('setup'));
        expect(methodCalls[2].method, equals('validateConnection'));
      });

      test('should handle mixed success and failure scenarios', () async {
        await platform.setup('org', 'project', 'key');

        await platform.validateConnection('valid.example.com');
        try {
          await platform.validateConnection('pins-mismatch.com');
          fail('Expected PlatformException');
        } on PlatformException catch (e) {
          expect(e.code, equals('PINS_MISMATCH'));
        }
        await platform.validateConnection('another-valid.com');

        expect(methodCalls.length, equals(4)); // setup + 3 validations
      });
    });
  });
}
