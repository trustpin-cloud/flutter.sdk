import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../src/instance_ids.dart';
import '../trustpin_sdk.dart';
import '../src/http/transport_channel.dart';

/// An `http` client whose requests are sent by the platform's HTTP client,
/// pinned by TrustPin in the TLS handshake of every connection.
///
/// ```dart
/// final client = TrustPinHttpClient(instance: TrustPin.instance('payments'));
/// final response = await client.get(Uri.parse('https://api.example.com/'));
/// ```
///
/// On Android the request goes through OkHttp with TrustPin's `trustPin()`;
/// on iOS and macOS through a `URLSession` with TrustPin's delegate. Each
/// TrustPin instance has its own native client and connections. Call
/// [TrustPin.setup] on the instance before sending requests.
///
/// - **Pinning.** Every `https` connection, including each redirect hop, is
///   validated by the instance during its handshake. A refused server fails
///   the request with a [TrustPinException] (`isPinsMismatch`,
///   `isPlatformTrustFailed`, `isHandshakeRejected`, ...). Nothing is sent to
///   a refused server.
/// - **Redirects** are followed by the native client (`followRedirects`,
///   `maxRedirects`). A redirect from `https` to `http` is refused with
///   `TrustPinException.isInsecureRedirect` before anything is sent to the
///   `http` URL. `Authorization` and `Cookie` are dropped on a hop to another
///   origin.
/// - **Plain `http` URLs** are carried without TLS and therefore without
///   pinning, under App Transport Security or the Android cleartext policy.
/// - **Attestation.** With `trustpin_attest`, requests carry the attestation
///   headers of their own URL; each redirect hop gets its own. A header the
///   request already carries is never replaced.
/// - **Proxy.** The system proxy is used; pinning applies through it, so an
///   intercepting debugging proxy is refused.
/// - **Not pinned:** WebSockets and other `dart:io` sockets.
/// - **Limits.** A connection already open to a host may carry further
///   requests to that host after the pinning configuration changes; a
///   connection is checked when it opens, and a long-lived response on it is
///   not ended by a configuration change; a request already sent is not
///   recalled.
/// - **Requests in flight.** On Android an engine carries at most 128
///   requests at a time: the slots are per engine, shared by all its
///   isolates and clients. A request whose response body is neither read to
///   its end nor cancelled keeps its slot until Dart garbage-collects the
///   response, which then cancels it; read or cancel every response to free
///   it at once. Beyond the cap, a request fails at once with an
///   [http.ClientException] (native code `TOO_MANY_REQUESTS`); it is not
///   queued, so the app can retry it when one ends.
/// - **Reason phrase.** On iOS and macOS, [http.BaseResponse.reasonPhrase]
///   is the standard phrase of the IANA HTTP Status Code Registry for the
///   status code (RFC 9110 and the other RFCs the registry lists; empty for
///   a code the registry does not assign), not the server's: URLSession does
///   not expose it. On Android it is the server's (empty on HTTP/2).
/// - **Background isolates.** A client works in a background isolate once
///   the isolate has called
///   `BackgroundIsolateBinaryMessenger.ensureInitialized` with the root
///   isolate's `RootIsolateToken`. Each isolate has its own requests; none
///   can read or cancel another's.
///
/// Requests implementing [http.Abortable] are supported; aborting, closing
/// the client, or cancelling the response stream subscription cancels the
/// native request. There are no timeouts of the transport's own.
class TrustPinHttpClient extends http.BaseClient {
  /// A client sending through the native client of [instance]
  /// ([TrustPin.shared] when null).
  TrustPinHttpClient({TrustPin? instance})
      : _instanceId = instanceIdOf(instance ?? TrustPin.shared);

  /// Same as [TrustPinHttpClient.new].
  factory TrustPinHttpClient.create({TrustPin? instance}) =>
      TrustPinHttpClient(instance: instance);

  final String? _instanceId;

  /// The calling isolate's channel, looked up per request: a client copied
  /// into another isolate (`Isolate.run(() => client.get(url))`) sends with
  /// that isolate's session, never with the one it was created in.
  TransportChannel get _channel => TransportChannel.shared;
  /// Weakly held: a response dropped unread stays collectable, so its
  /// exchange's finalizer frees the native request slot.
  final Set<WeakReference<TransportExchange>> _inFlight = {};
  bool _closed = false;

  @override
  Future<TrustPinStreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw http.ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
    }
    final bodyStream = request.finalize();
    final headers = <String>[
      for (final entry in request.headers.entries) ...[entry.key, entry.value],
    ];

    // http.Request holds its body: sent inline up to 4 MiB. Anything else
    // (StreamedRequest, MultipartRequest) is streamed, except for methods
    // that carry no body.
    final method = request.method.toUpperCase();
    Uint8List? inline;
    var streamed = false;
    if (request is http.Request &&
        request.bodyBytes.length <= inlineBodyLimit) {
      inline = request.bodyBytes;
      bodyStream.listen(null).cancel();
    } else if (method == 'GET' || method == 'HEAD') {
      inline = await bodyStream.toBytes();
    } else {
      streamed = true;
      // A known length (MultipartRequest computes one) is declared, as
      // IOClient does; the native client then sends that many bytes.
      final length = request.contentLength;
      if (length != null &&
          !request.headers.keys
              .any((k) => k.toLowerCase() == 'content-length')) {
        headers.addAll(['content-length', '$length']);
      }
    }

    final TransportExchange exchange;
    try {
      exchange = await _channel.start(
        instanceId: _instanceId,
        method: request.method,
        url: request.url,
        headers: headers,
        body: inline == null || inline.isEmpty ? null : inline,
        streamed: streamed,
        followRedirects: request.followRedirects,
        maxRedirects: request.maxRedirects,
      );
    } on TransportFailure catch (failure) {
      throw _map(failure, request.url);
    }
    if (_closed) {
      exchange.cancel();
      throw http.RequestAbortedException(request.url);
    }
    final tracked = WeakReference(exchange);
    _inFlight
      ..removeWhere((e) => e.target == null)
      ..add(tracked);
    unawaited(exchange.done.whenComplete(() => _inFlight.remove(tracked)));

    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(exchange.cancel));
    }
    if (streamed) unawaited(exchange.sendBody(bodyStream).catchError((_) {}));

    final TransportHead head;
    try {
      head = await exchange.head;
    } on TransportFailure catch (failure) {
      throw _map(failure, request.url);
    } catch (e) {
      // An error of the request's own body stream.
      throw http.ClientException('$e', request.url);
    }

    final responseHeaders = <String, String>{};
    for (var i = 0; i < head.headers.length; i += 2) {
      final name = head.headers[i].toLowerCase();
      final value = head.headers[i + 1];
      final existing = responseHeaders[name];
      responseHeaders[name] = existing == null ? value : '$existing,$value';
    }

    final url = request.url;
    final stream = exchange.body.handleError(
      (Object e) => throw e is TransportFailure ? _map(e, url) : e,
    );
    return TrustPinStreamedResponse(
      http.ByteStream(stream),
      head.status,
      url: head.url,
      contentLength: head.contentLength,
      request: request,
      headers: responseHeaders,
      isRedirect: _isRedirect(method, head.status),
      reasonPhrase: head.reason,
    );
  }

  /// Cancels this client's requests in flight; other clients are not
  /// affected. Later [send] calls fail.
  @override
  void close() {
    _closed = true;
    for (final exchange in _inFlight.toList()) {
      exchange.target?.cancel();
    }
  }

  /// As `dart:io`'s `HttpClientResponse.isRedirect`.
  static bool _isRedirect(String method, int status) {
    if (method == 'GET' || method == 'HEAD') {
      return const {301, 302, 303, 307, 308}.contains(status);
    }
    if (method == 'POST') return status == 303;
    return false;
  }

  static Exception _map(TransportFailure failure, Uri url) {
    final code = failure.code;
    if (verdictCodes.contains(code) || trustPinFailureCodes.contains(code)) {
      return TrustPinException(code, failure.message);
    }
    switch (code) {
      case 'CANCELLED':
        return http.RequestAbortedException(url);
      case 'REDIRECT_LIMIT':
        return http.ClientException('Redirect limit exceeded', url);
      default:
        return http.ClientException(failure.message, url);
    }
  }
}

/// A response of [TrustPinHttpClient]: [url] is the final URL, after the
/// redirects the native client followed.
class TrustPinStreamedResponse extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  TrustPinStreamedResponse(
    super.stream,
    super.statusCode, {
    required this.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  });

  @override
  final Uri url;
}
