import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:trustpin_sample_app/domain/model/connection_outcome.dart';
import 'package:trustpin_sample_app/domain/model/domain_error.dart';
import 'package:trustpin_sample_app/domain/model/http_client_kind.dart';
import 'package:trustpin_sample_app/domain/model/pinning_credentials.dart';
import 'package:trustpin_sample_app/domain/model/verification_report.dart';
import 'package:trustpin_sample_app/domain/repository/configuration_repository.dart';
import 'package:trustpin_sample_app/domain/repository/logger.dart';
import 'package:trustpin_sample_app/domain/repository/network_repository.dart';
import 'package:trustpin_sample_app/domain/repository/verification_repository.dart';
import 'package:trustpin_sample_app/domain/usecase/configure_pinning_from_bundle_use_case.dart';
import 'package:trustpin_sample_app/domain/usecase/configure_pinning_use_case.dart';
import 'package:trustpin_sample_app/domain/usecase/test_pinned_connection_use_case.dart';
import 'package:trustpin_sample_app/domain/usecase/validate_host_use_case.dart';
import 'package:trustpin_sample_app/presentation/main_view_model.dart';
import 'package:trustpin_sample_app/presentation/pinning_tab.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

const _outcome = TrustPinVerificationOutcome(
  isAccepted: true,
  matchedPin: TrustPinMatchedPin.leafKey,
  caCoverage: TrustPinCACoverage.notConfigured,
);

class _Configured implements ConfigurationRepository {
  @override
  bool isConfigured() => true;

  @override
  Future<void> configure(PinningCredentials credentials) async {}

  @override
  Future<void> configureFromBundle() async {}
}

class _RecordingNetwork implements NetworkRepository {
  final List<String> urls = [];

  @override
  Future<ConnectionOutcome> get(String url) async {
    urls.add(url);
    return ConnectionOutcome(
      statusCode: 200,
      message: 'OK',
      headerCount: 1,
      bodyPreview: '{}',
      finalUrl: Uri.parse(url),
    );
  }
}

class _RefusingNetwork implements NetworkRepository {
  @override
  Future<ConnectionOutcome> get(String url) async =>
      throw const PinningError('PINS_MISMATCH', 'no pin matched');
}

class _RecordingVerification implements VerificationRepository {
  final List<(String, int)> calls = [];

  @override
  Future<VerificationReport> validateConnection(
    String host, {
    int port = 443,
  }) async {
    calls.add((host, port));
    return VerificationReport(
      domain: host,
      outcome: _outcome,
      source: VerificationSource.validateConnection,
    );
  }
}

class _SilentLogger implements Logger {
  final List<String> lines = [];

  @override
  void debug(String message) => lines.add(message);
  @override
  void error(String message) => lines.add(message);
  @override
  void info(String message) => lines.add(message);
  @override
  void success(String message) => lines.add(message);
  @override
  void warning(String message) => lines.add(message);
}

void main() {
  group('TestPinnedConnectionUseCase', () {
    test('sends through the selected pinned client', () async {
      final http = _RecordingNetwork();
      final dio = _RecordingNetwork();
      final useCase = TestPinnedConnectionUseCase(_Configured(), {
        HttpClientKind.http: http,
        HttpClientKind.dio: dio,
      }, _SilentLogger());

      await useCase.call(' https://api.example.com/ ', HttpClientKind.dio);

      expect(dio.urls, ['https://api.example.com/']);
      expect(http.urls, isEmpty);
    });

    test('a refused server surfaces as PinningError with its code', () async {
      final logger = _SilentLogger();
      final useCase = TestPinnedConnectionUseCase(_Configured(), {
        HttpClientKind.http: _RefusingNetwork(),
      }, logger);

      await expectLater(
        useCase.call('https://api.example.com/', HttpClientKind.http),
        throwsA(
          isA<PinningError>().having((e) => e.code, 'code', 'PINS_MISMATCH'),
        ),
      );
      expect(logger.lines.last, contains('PINS_MISMATCH'));
    });
  });

  group('ValidateHostUseCase', () {
    test('passes the host and port of a URL, never the URL', () async {
      final verification = _RecordingVerification();
      final useCase = ValidateHostUseCase(
        _Configured(),
        verification,
        _SilentLogger(),
      );

      final report = await useCase.call('https://api.example.com:8443/path');

      expect(verification.calls, [('api.example.com', 8443)]);
      expect(report.outcome.matchedPin, TrustPinMatchedPin.leafKey);
    });

    test('hostAndPort: bare host, default port, IPv6 without brackets', () {
      expect(ValidateHostUseCase.hostAndPort('api.example.com'), (
        'api.example.com',
        443,
      ));
      expect(ValidateHostUseCase.hostAndPort('https://[::1]:8443/'), (
        '::1',
        8443,
      ));
    });
  });

  group('Pinning tab', () {
    late StreamController<TrustPinOutcomeEvent> outcomes;
    late _RecordingNetwork http;
    late _RecordingNetwork dio;
    late _RecordingVerification verification;
    late MainViewModel viewModel;

    setUp(() {
      outcomes = StreamController<TrustPinOutcomeEvent>.broadcast();
      http = _RecordingNetwork();
      dio = _RecordingNetwork();
      verification = _RecordingVerification();
      final configuration = _Configured();
      viewModel = MainViewModel(
        configurationRepository: configuration,
        configure: (logger) => ConfigurePinningUseCase(configuration, logger),
        configureFromBundle: (logger) =>
            ConfigurePinningFromBundleUseCase(configuration, logger),
        testConnection: (logger) => TestPinnedConnectionUseCase(configuration, {
          HttpClientKind.http: http,
          HttpClientKind.dio: dio,
        }, logger),
        validateHost: (logger) =>
            ValidateHostUseCase(configuration, verification, logger),
        validationEvents: const Stream.empty(),
        verificationOutcomes: outcomes.stream,
        sdkLogs: const Stream.empty(),
      );
    });

    tearDown(() => outcomes.close());

    Future<void> pumpTab(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChangeNotifierProvider<MainViewModel>.value(
              value: viewModel,
              child: const PinningTab(),
            ),
          ),
        ),
      );
    }

    testWidgets('the test request goes through the selected client', (
      tester,
    ) async {
      await pumpTab(tester);
      expect(
        find.text(
          'No verification yet. Send a test request or '
          'validate a host.',
        ),
        findsOneWidget,
      );

      await tester.ensureVisible(find.text('Dio'));
      await tester.tap(find.text('Dio'));
      await tester.pump();
      expect(find.textContaining('TrustPinDioAdapter'), findsOneWidget);

      final send = find.text('Test Connection');
      await tester.ensureVisible(send);
      await tester.tap(send);
      await tester.pumpAndSettle();

      expect(dio.urls, ['https://cdn.trustpin.cloud/health.json']);
      expect(http.urls, isEmpty);
    });

    testWidgets('an outcome from verificationOutcomes is shown', (
      tester,
    ) async {
      await pumpTab(tester);

      outcomes.add(
        const TrustPinOutcomeEvent(
          instanceId: 'default',
          domain: 'cdn.trustpin.cloud',
          outcome: TrustPinVerificationOutcome(
            isAccepted: true,
            matchedPin: TrustPinMatchedPin.issuerKey,
            caCoverage: TrustPinCACoverage.matched,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('cdn.trustpin.cloud'), findsOneWidget);
      expect(find.text('issuerKey'), findsOneWidget);
      expect(find.text('matched'), findsOneWidget);
      expect(find.text('verificationOutcomes'), findsOneWidget);
    });

    testWidgets('Validate Host shows the validateConnection outcome', (
      tester,
    ) async {
      await pumpTab(tester);

      final validate = find.text('Validate Host (validateConnection)');
      await tester.ensureVisible(validate);
      await tester.tap(validate);
      await tester.pumpAndSettle();

      expect(verification.calls, [('cdn.trustpin.cloud', 443)]);
      expect(find.text('leafKey'), findsOneWidget);
      expect(find.text('notConfigured'), findsOneWidget);
      expect(find.text('validateConnection'), findsWidgets);
    });
  });
}
