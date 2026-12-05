import '../model/domain_error.dart';
import '../model/verification_report.dart';
import '../repository/configuration_repository.dart';
import '../repository/logger.dart';
import '../repository/verification_repository.dart';

/// Check the server of a URL with `TrustPin.validateConnection` and report
/// how it was accepted (matched pin kind, CA coverage).
///
/// `validateConnection` takes the host only, in ASCII form, so the use case
/// passes the URL's host and port, never the URL itself. The check covers
/// the connection it makes, not the connections of an HTTP client.
class ValidateHostUseCase {
  final ConfigurationRepository _configurationRepository;
  final VerificationRepository _verificationRepository;
  final Logger _logger;

  const ValidateHostUseCase(
    this._configurationRepository,
    this._verificationRepository,
    this._logger,
  );

  Future<VerificationReport> call(String url) async {
    if (!_configurationRepository.isConfigured()) {
      _logger.warning('Validate host failed: TrustPin not configured');
      throw const ValidationError('TrustPin is not configured');
    }

    final (host, port) = hostAndPort(url);
    _logger.info('Validating $host:$port with validateConnection');
    try {
      final report = await _verificationRepository.validateConnection(
        host,
        port: port,
      );
      _logger.success('Server accepted: ${report.summary}');
      return report;
    } on PinningError catch (e) {
      _logger.error('Server refused: ${e.code}: ${e.message}');
      rethrow;
    }
  }

  /// The host and port of [input]: a URL (`https://api.example.com/path`)
  /// or a bare host. An IPv6 literal keeps no brackets, as
  /// `validateConnection` expects.
  static (String, int) hostAndPort(String input) {
    final trimmed = input.trim();
    final uri = Uri.tryParse(
      trimmed.contains('://') ? trimmed : 'https://$trimmed',
    );
    if (uri == null || uri.host.isEmpty) {
      throw ValidationError('Not a URL or host: $trimmed');
    }
    return (uri.host, uri.hasPort ? uri.port : 443);
  }
}
