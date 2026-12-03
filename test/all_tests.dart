/// Comprehensive test runner for TrustPin Flutter SDK
///
/// This file imports and runs all test suites to ensure complete coverage
/// Run with: flutter test test/all_tests.dart
library;

import 'package:flutter_test/flutter_test.dart';

// Import all test files
import 'http/transport_channel_test.dart' as transport_channel_tests;
import 'http/trustpin_dio_adapter_test.dart' as dio_adapter_tests;
import 'http/trustpin_http_client_test.dart' as http_client_tests;
import 'trustpin_attestation_headers_test.dart' as attestation_headers_tests;
import 'trustpin_exception_test.dart' as exception_tests;
import 'trustpin_sdk_method_channel_test.dart' as method_channel_tests;
import 'trustpin_sdk_platform_interface_test.dart' as platform_interface_tests;
import 'trustpin_log_events_test.dart' as log_events_tests;
import 'trustpin_validate_connection_test.dart' as validate_connection_tests;
import 'trustpin_validation_events_test.dart' as validation_events_tests;

void main() {
  group('TrustPin Flutter SDK - Complete Test Suite', () {
    group('Native HTTP transport', () {
      group('Transport channel', () {
        transport_channel_tests.main();
      });

      group('TrustPinHttpClient', () {
        http_client_tests.main();
      });

      group('TrustPinDioAdapter', () {
        dio_adapter_tests.main();
      });
    });

    group('Method Channel Tests', () {
      method_channel_tests.main();
    });

    group('Platform Interface Tests', () {
      platform_interface_tests.main();
    });

    group('TrustPin.validateConnection Tests', () {
      validate_connection_tests.main();
    });

    group('Validation Events Tests', () {
      validation_events_tests.main();
    });

    group('Log Events Tests', () {
      log_events_tests.main();
    });

    group('Attestation Headers Tests', () {
      attestation_headers_tests.main();
    });

    group('TrustPinException Tests', () {
      exception_tests.main();
    });
  });
}
