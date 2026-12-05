import 'package:dio/dio.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

import '../../domain/model/connection_outcome.dart';
import '../../domain/model/domain_error.dart';
import '../../domain/repository/network_repository.dart';

/// Backed by Dio with [TrustPinDioAdapter]: the request is sent by the
/// platform's HTTP client and pinned by TrustPin in the TLS handshake of
/// every connection, redirect hops included. Body preview is capped at
/// [_bodyPreviewLimit] characters here — the data-layer truncation contract.
class DioNetworkRepository implements NetworkRepository {
  static const int _bodyPreviewLimit = 200;
  static const String _userAgent = 'TrustPin-Flutter-Sample/1.0.0';

  final Dio _dio;

  DioNetworkRepository({Dio? dio})
    : _dio =
          dio ??
          (Dio(
            BaseOptions(
              // Dart timers in the adapter: until the response head, and
              // between body chunks.
              connectTimeout: const Duration(seconds: 30),
              receiveTimeout: const Duration(seconds: 30),
              // Every status reaches the sample, as with package:http.
              validateStatus: (_) => true,
              responseType: ResponseType.plain,
            ),
          )..httpClientAdapter = TrustPinDioAdapter());

  @override
  Future<ConnectionOutcome> get(String url) async {
    try {
      final response = await _dio.get<String>(
        url,
        options: Options(headers: {'User-Agent': _userAgent}),
      );
      final body = response.data ?? '';
      return ConnectionOutcome(
        statusCode: response.statusCode ?? 0,
        message: response.statusMessage ?? '',
        headerCount: response.headers.map.length,
        bodyPreview: body.length > _bodyPreviewLimit
            ? '${body.substring(0, _bodyPreviewLimit)}…'
            : body,
        finalUrl: response.realUri,
      );
    } on DioException catch (e) {
      final error = e.error;
      if (error is TrustPinException) {
        // badCertificate: the server was refused in the handshake.
        // connectionError: TrustPin could not verify it, or an https to
        // http redirect was refused.
        throw PinningError(error.code, error.message);
      }
      if (e.type == DioExceptionType.unknown && error is ArgumentError) {
        throw ValidationError('Invalid URL: ${error.message}');
      }
      throw NetworkError('${e.type.name}: ${e.message ?? error ?? ''}');
    } catch (e) {
      throw UnknownError(e.toString());
    }
  }

  void close() => _dio.close();
}
