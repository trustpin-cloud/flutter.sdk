import '../model/connection_outcome.dart';
import '../model/domain_error.dart';
import '../model/http_client_kind.dart';
import '../repository/configuration_repository.dart';
import '../repository/logger.dart';
import '../repository/network_repository.dart';

/// Perform an HTTPS GET against a URL through the chosen pinned client
/// (`TrustPinHttpClient` or `TrustPinDioAdapter`). TrustPin verifies the
/// server in the TLS handshake of the request's own connection: a refused
/// server fails the request before anything is sent.
///
/// Logs the high-level milestones at info/success/error and the request
/// details at debug. The body preview is whatever the [NetworkRepository]
/// returns — truncation lives at the data boundary.
class TestPinnedConnectionUseCase {
  final ConfigurationRepository _configurationRepository;
  final Map<HttpClientKind, NetworkRepository> _networkRepositories;
  final Logger _logger;

  const TestPinnedConnectionUseCase(
    this._configurationRepository,
    this._networkRepositories,
    this._logger,
  );

  Future<ConnectionOutcome> call(String url, HttpClientKind client) async {
    if (!_configurationRepository.isConfigured()) {
      _logger.warning('Test connection failed: TrustPin not configured');
      throw const ValidationError('TrustPin is not configured');
    }

    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      _logger.warning('Test connection failed: No URL provided');
      throw const ValidationError('No URL provided');
    }

    final repository = _networkRepositories[client];
    if (repository == null) {
      throw ValidationError('No ${client.className} in this build');
    }

    _logger.info('Testing connection to: $trimmed');
    if (trimmed.toLowerCase().startsWith('https://')) {
      _logger.info(
        'Sending through ${client.className}, pinned in the handshake',
      );
    } else {
      _logger.warning(
        'Sending through ${client.className}: not an https URL, so not '
        'pinned (no TLS)',
      );
    }
    _logger.debug('Method: GET');
    _logger.debug('URL: $trimmed');
    _logger.debug('User-Agent: TrustPin-Flutter-Sample/1.0.0');

    try {
      final outcome = await repository.get(trimmed);
      _logger.success('Connection test successful!');
      _logger.debug('Status: ${outcome.statusCode} ${outcome.message}');
      if (outcome.finalUrl.toString() != trimmed) {
        _logger.debug('Final URL: ${outcome.finalUrl}');
      }
      _logger.debug('Headers: ${outcome.headerCount}');
      _logger.debug('Response preview: ${outcome.bodyPreview}');
      return outcome;
    } on PinningError catch (e) {
      _logger.error('TrustPin refused the connection: ${e.code}: ${e.message}');
      rethrow;
    } on DomainError catch (e) {
      _logger.error('Connection failed: ${e.message}');
      rethrow;
    }
  }
}
