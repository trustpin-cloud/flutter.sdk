import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

import '../domain/model/domain_error.dart';
import '../domain/model/pinning_credentials.dart';
import '../domain/model/verification_report.dart';
import '../domain/repository/configuration_repository.dart';
import '../domain/repository/logger.dart';
import '../domain/usecase/configure_pinning_from_bundle_use_case.dart';
import '../domain/usecase/configure_pinning_use_case.dart';
import '../domain/usecase/test_pinned_connection_use_case.dart';
import '../domain/usecase/validate_host_use_case.dart';
import 'log_entry.dart';
import 'ui_action.dart';
import 'ui_log_sink.dart';
import 'ui_state.dart';

/// Use-case factory shape — each call returns a fresh use case bound to the
/// supplied [Logger]. Mirrors the Kotlin `(logger) -> UseCase` shape so a
/// request-scoped sink can be injected per action.
typedef ConfigureFactory = ConfigurePinningUseCase Function(Logger logger);
typedef ConfigureFromBundleFactory =
    ConfigurePinningFromBundleUseCase Function(Logger logger);
typedef TestConnectionFactory =
    TestPinnedConnectionUseCase Function(Logger logger);
typedef ValidateHostFactory = ValidateHostUseCase Function(Logger logger);

/// Orchestrates the Pinning tab's use cases. Holds the canonical
/// [UiState] and exposes a single [dispatch] entry point — the widget tree
/// has no direct handle on the repositories or use cases.
class MainViewModel extends ChangeNotifier {
  final ConfigurationRepository _configurationRepository;
  final ConfigureFactory _configure;
  final ConfigureFromBundleFactory _configureFromBundle;
  final TestConnectionFactory _testConnection;
  final ValidateHostFactory _validateHost;

  UiState _state = UiState.initial;

  UiState get state => _state;

  late final UiLogSink _logSink = UiLogSink((entry) {
    _update((s) => s.copyWith(logEntries: [...s.logEntries, entry]));
  });

  /// Pin-validation verdicts from the native SDK (`TrustPin.validationEvents`).
  /// Fires for definitive verdicts only; the connection has already been
  /// allowed or rejected by the time an event arrives.
  late final StreamSubscription<TrustPinValidationEvent> _validationEvents;

  /// The native SDK's own log output (`TrustPin.logs`), routed into the same
  /// in-app feed as the sample's narrative so SDK-internal chatter is visible
  /// next to it.
  late final StreamSubscription<TrustPinLogEvent> _sdkLogs;

  /// How each verification was decided (`TrustPin.verificationOutcomes`):
  /// one event per verification, including the handshakes of the pinned
  /// requests, with the matched pin kind and the CA coverage.
  late final StreamSubscription<TrustPinOutcomeEvent> _outcomes;

  /// The streams default to the SDK's; tests pass their own.
  MainViewModel({
    required ConfigurationRepository configurationRepository,
    required ConfigureFactory configure,
    required ConfigureFromBundleFactory configureFromBundle,
    required TestConnectionFactory testConnection,
    required ValidateHostFactory validateHost,
    Stream<TrustPinValidationEvent>? validationEvents,
    Stream<TrustPinOutcomeEvent>? verificationOutcomes,
    Stream<TrustPinLogEvent>? sdkLogs,
  }) : _configurationRepository = configurationRepository,
       _configure = configure,
       _configureFromBundle = configureFromBundle,
       _testConnection = testConnection,
       _validateHost = validateHost {
    _validationEvents = (validationEvents ?? TrustPin.validationEvents).listen(
      _onValidationEvent,
      onError: (Object e) => _logSink.error('Validation event stream: $e'),
    );
    _outcomes = (verificationOutcomes ?? TrustPin.verificationOutcomes).listen(
      _onOutcome,
      onError: (Object e) => _logSink.error('Outcome stream: $e'),
    );
    _sdkLogs = (sdkLogs ?? TrustPin.logs).listen(
      _onSdkLog,
      onError: (Object e) => _logSink.error('SDK log stream: $e'),
    );
    _logSink.info('TrustPin Flutter Sample started');
    _logSink.info('TrustPin configured for info-level logging');
    _state = _state.copyWith(
      isConfigured: _configurationRepository.isConfigured(),
    );
  }

  /// Telemetry hook: a real app would record failures with its analytics or
  /// crash-reporting pipeline; the sample folds them into the log feed.
  void _onValidationEvent(TrustPinValidationEvent event) {
    if (event.isSuccess) {
      _logSink.success('Pin validation succeeded for ${event.domain}');
    } else {
      _logSink.warning(
        'Pin validation FAILED for ${event.domain}: ${event.error!.code}',
      );
    }
  }

  void _onOutcome(TrustPinOutcomeEvent event) {
    final report = VerificationReport(
      domain: event.domain,
      outcome: event.outcome,
      source: VerificationSource.outcomeStream,
    );
    _logSink.info('Verification outcome for ${report.summary}');
    _update((s) => s.copyWith(lastVerification: report));
  }

  void _onSdkLog(TrustPinLogEvent event) {
    final message = '[TrustPinKit] ${event.message}';
    switch (event.level) {
      case TrustPinLogLevel.error:
        _logSink.error(message);
      case TrustPinLogLevel.debug:
        _logSink.debug(message);
      case TrustPinLogLevel.info || TrustPinLogLevel.none:
        _logSink.info(message);
    }
  }

  @override
  void dispose() {
    _validationEvents.cancel();
    _outcomes.cancel();
    _sdkLogs.cancel();
    super.dispose();
  }

  Future<void> dispatch(UiAction action) async {
    switch (action) {
      case ConfigureAction():
        await _handleConfigure(action);
      case ConfigureFromBundleAction():
        await _handleConfigureFromBundle();
      case SelectClientAction():
        _update((s) => s.copyWith(client: action.client));
      case TestConnectionAction():
        await _handleTestConnection(action.url);
      case ValidateHostAction():
        await _handleValidateHost(action.url);
      case ClearLogAction():
        _update((s) => s.copyWith(logEntries: const <LogEntry>[]));
        _logSink.info('Welcome to TrustPin Flutter Sample');
        _logSink.info('Configure TrustPin and test connections...');
        _logSink.info('🧹 Log cleared');
      case ConsumeTransientMessageAction():
        _update((s) => s.copyWith(clearTransientMessage: true));
    }
  }

  Future<void> _handleConfigure(ConfigureAction action) async {
    _update((s) => s.copyWith(isWorking: true));
    try {
      await _configure(_logSink).call(
        PinningCredentials(
          organizationId: action.organizationId,
          projectId: action.projectId,
          publicKey: action.publicKey,
          mode: TrustPinMode.strict,
        ),
      );
      _update(
        (s) => s.copyWith(
          isConfigured: true,
          isWorking: false,
          status: Status.configured,
          transientMessage: 'TrustPin configured successfully!',
        ),
      );
    } on DomainError catch (e) {
      _update(
        (s) => s.copyWith(
          isConfigured: _configurationRepository.isConfigured(),
          isWorking: false,
          transientMessage: 'Configuration failed: ${e.message}',
        ),
      );
    }
  }

  Future<void> _handleConfigureFromBundle() async {
    _update((s) => s.copyWith(isWorking: true));
    try {
      await _configureFromBundle(_logSink).call();
      _update(
        (s) => s.copyWith(
          isConfigured: true,
          isWorking: false,
          status: Status.configured,
          transientMessage: 'TrustPin configured from native bundle',
        ),
      );
    } on DomainError catch (e) {
      _update(
        (s) => s.copyWith(
          isConfigured: _configurationRepository.isConfigured(),
          isWorking: false,
          transientMessage: 'Configuration failed: ${e.message}',
        ),
      );
    }
  }

  Future<void> _handleTestConnection(String url) async {
    _update((s) => s.copyWith(isWorking: true, status: Status.testing));
    try {
      await _testConnection(_logSink).call(url, _state.client);
      _update(
        (s) => s.copyWith(
          isWorking: false,
          status: Status.configured,
          transientMessage: 'Connection test successful!',
        ),
      );
    } on DomainError catch (e) {
      _update(
        (s) => s.copyWith(
          isWorking: false,
          status: s.isConfigured ? Status.configured : Status.notConfigured,
          transientMessage: _messageFor(e),
        ),
      );
    }
  }

  Future<void> _handleValidateHost(String url) async {
    _update((s) => s.copyWith(isWorking: true, status: Status.testing));
    try {
      final report = await _validateHost(_logSink).call(url);
      _update(
        (s) => s.copyWith(
          isWorking: false,
          status: Status.configured,
          lastVerification: report,
          transientMessage: 'Server accepted by validateConnection',
        ),
      );
    } on DomainError catch (e) {
      _update(
        (s) => s.copyWith(
          isWorking: false,
          status: s.isConfigured ? Status.configured : Status.notConfigured,
          transientMessage: _messageFor(e),
        ),
      );
    }
  }

  String _messageFor(DomainError e) => switch (e) {
    PinningError(:final code) => 'TrustPin refused the server: $code',
    AttestationError() => 'Attestation failed: ${e.message}',
    NetworkError() => 'Connection failed: ${e.message}',
    ValidationError() => e.message,
    UnknownError() => 'Unexpected error: ${e.message}',
  };

  void _update(UiState Function(UiState) reducer) {
    _state = reducer(_state);
    notifyListeners();
  }
}
