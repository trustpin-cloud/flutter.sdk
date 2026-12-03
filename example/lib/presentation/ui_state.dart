import '../domain/model/http_client_kind.dart';
import '../domain/model/verification_report.dart';
import 'log_entry.dart';

/// Single source of truth the screen renders. The ViewModel emits one of
/// these for every state change; the screen diffs the parts it cares about
/// without holding any state of its own.
class UiState {
  final Status status;
  final bool isConfigured;
  final bool isWorking;
  final List<LogEntry> logEntries;
  final String? transientMessage;

  /// The pinned client the test request is sent with.
  final HttpClientKind client;

  /// The latest verification the SDK reported, from `validateConnection` or
  /// from `TrustPin.verificationOutcomes`.
  final VerificationReport? lastVerification;

  const UiState({
    required this.status,
    required this.isConfigured,
    required this.isWorking,
    required this.logEntries,
    this.transientMessage,
    this.client = HttpClientKind.http,
    this.lastVerification,
  });

  static const initial = UiState(
    status: Status.notConfigured,
    isConfigured: false,
    isWorking: false,
    logEntries: [],
  );

  UiState copyWith({
    Status? status,
    bool? isConfigured,
    bool? isWorking,
    List<LogEntry>? logEntries,
    String? transientMessage,
    bool clearTransientMessage = false,
    HttpClientKind? client,
    VerificationReport? lastVerification,
  }) {
    return UiState(
      status: status ?? this.status,
      isConfigured: isConfigured ?? this.isConfigured,
      isWorking: isWorking ?? this.isWorking,
      logEntries: logEntries ?? this.logEntries,
      transientMessage: clearTransientMessage
          ? null
          : (transientMessage ?? this.transientMessage),
      client: client ?? this.client,
      lastVerification: lastVerification ?? this.lastVerification,
    );
  }
}

enum Status { notConfigured, configured, testing }
