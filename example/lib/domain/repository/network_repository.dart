import '../model/connection_outcome.dart';

/// Boundary for sending a GET through one of the pinned HTTP clients
/// (`TrustPinHttpClient` or `TrustPinDioAdapter`). Implementations cap the
/// body preview inside the data layer so the use case logs whatever it
/// receives.
abstract interface class NetworkRepository {
  Future<ConnectionOutcome> get(String url);
}
