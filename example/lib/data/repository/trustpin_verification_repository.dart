import 'package:trustpin_sdk/trustpin_sdk.dart';

import '../../domain/model/domain_error.dart';
import '../../domain/model/verification_report.dart';
import '../../domain/repository/verification_repository.dart';

/// Adapts `TrustPin.validateConnection` to the [VerificationRepository]
/// contract.
class TrustPinVerificationRepository implements VerificationRepository {
  final TrustPin _trustPin;

  TrustPinVerificationRepository({TrustPin? trustPin})
    : _trustPin = trustPin ?? TrustPin.shared;

  @override
  Future<VerificationReport> validateConnection(
    String host, {
    int port = 443,
  }) async {
    try {
      final outcome = await _trustPin.validateConnection(host, port: port);
      return VerificationReport(
        domain: host,
        outcome: outcome,
        source: VerificationSource.validateConnection,
      );
    } on TrustPinException catch (e) {
      throw PinningError(e.code, e.message);
    }
  }
}
