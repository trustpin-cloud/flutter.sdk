import 'package:http/http.dart' as http;
import 'package:trustpin_sdk/trustpin_sdk.dart';

import '../../domain/model/connection_outcome.dart';
import '../../domain/model/domain_error.dart';
import '../../domain/repository/network_repository.dart';

/// Backed by [TrustPinHttpClient]: the request is sent by the platform's
/// HTTP client and pinned by TrustPin in the TLS handshake of every
/// connection, redirect hops included. Body preview is capped at
/// [_bodyPreviewLimit] characters here — the data-layer truncation contract.
class HttpNetworkRepository implements NetworkRepository {
  static const int _bodyPreviewLimit = 200;
  static const String _userAgent = 'TrustPin-Flutter-Sample/1.0.0';

  final TrustPinHttpClient _client;

  HttpNetworkRepository({TrustPinHttpClient? client})
    : _client = client ?? TrustPinHttpClient();

  @override
  Future<ConnectionOutcome> get(String url) async {
    final Uri uri;
    try {
      uri = Uri.parse(url);
    } on FormatException catch (e) {
      throw ValidationError('Invalid URL: ${e.message}');
    }
    try {
      final streamed = await _client.send(
        http.Request('GET', uri)..headers['User-Agent'] = _userAgent,
      );
      final response = await http.Response.fromStream(streamed);
      final body = response.body;
      return ConnectionOutcome(
        statusCode: response.statusCode,
        message: response.reasonPhrase ?? '',
        headerCount: response.headers.length,
        bodyPreview: body.length > _bodyPreviewLimit
            ? '${body.substring(0, _bodyPreviewLimit)}…'
            : body,
        finalUrl: streamed.url,
      );
    } on TrustPinException catch (e) {
      // The server was refused in the handshake (PINS_MISMATCH,
      // PLATFORM_TRUST_FAILED, ...), or TrustPin could not verify it.
      throw PinningError(e.code, e.message);
    } on http.ClientException catch (e) {
      // DNS, connection and TLS protocol errors, a redirect limit, a
      // cancelled request.
      throw NetworkError(e.message);
    } catch (e) {
      throw UnknownError(e.toString());
    }
  }

  void close() => _client.close();
}
