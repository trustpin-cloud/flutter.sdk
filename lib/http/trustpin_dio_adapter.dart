import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../src/instance_ids.dart';
import '../trustpin_sdk.dart';
import '../src/http/transport_channel.dart';

/// A Dio [HttpClientAdapter] whose requests are sent by the platform's HTTP
/// client, pinned by TrustPin in the TLS handshake of every connection.
///
/// ```dart
/// final dio = Dio()..httpClientAdapter = TrustPinDioAdapter(instance: pin);
/// ```
///
/// The transport is the one of [TrustPinHttpClient]; see it for pinning,
/// redirects, plain `http` URLs, attestation, the proxy, the limits
/// (including requests in flight: `TOO_MANY_REQUESTS` is a
/// [DioExceptionType.connectionError]), the reason phrase and background
/// isolates.
///
/// - A refused server fails the request with
///   [DioExceptionType.badCertificate] and a [TrustPinException] as `error`.
///   Other TrustPin failures and an `https` to `http` redirect are
///   [DioExceptionType.connectionError] with a [TrustPinException].
/// - A redirect beyond `maxRedirects` is [DioExceptionType.badResponse].
/// - Timeouts are Dart timers: `connectTimeout` until the response head,
///   `sendTimeout` per request-body write, `receiveTimeout` between body
///   chunks. Each cancels the native request.
/// - A request body that ends within 4 MiB is sent in one piece, so a 307 or
///   308 redirect can send it again; a longer one is streamed and such a
///   redirect fails the request.
/// - [ResponseBody.redirects] lists the redirects the native client followed.
class TrustPinDioAdapter implements HttpClientAdapter {
  /// An adapter sending through the native client of [instance]
  /// ([TrustPin.shared] when null).
  TrustPinDioAdapter({TrustPin? instance})
      : _instanceId = instanceIdOf(instance ?? TrustPin.shared);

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
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (_closed) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'The adapter was closed.',
      );
    }

    final headers = <String>[];
    options.headers.forEach((name, value) {
      if (value == null) return;
      if (value is Iterable) {
        for (final v in value) {
          headers
            ..add(name)
            ..add('$v');
        }
      } else {
        headers
          ..add(name)
          ..add('$value');
      }
    });

    // Up to 4 MiB of the body is buffered: a body that ends within it is
    // sent inline (replayable on 307 and 308); a longer one is streamed,
    // starting with the buffered prefix.
    Uint8List? inline;
    Stream<List<int>>? rest;
    if (requestStream != null) {
      final prefix = await _bufferPrefix(requestStream);
      if (prefix.rest == null) {
        inline = prefix.bytes;
      } else {
        rest = prefix.rest;
      }
    }

    final connectTimeout = _positive(options.connectTimeout);
    final started = DateTime.now();
    final TransportExchange exchange;
    try {
      var start = _channel.start(
        instanceId: _instanceId,
        method: options.method,
        url: options.uri,
        headers: headers,
        body: inline == null || inline.isEmpty ? null : inline,
        streamed: rest != null,
        followRedirects: options.followRedirects,
        maxRedirects: options.maxRedirects,
      );
      if (connectTimeout != null) {
        start = start.timeout(connectTimeout, onTimeout: () {
          // The exchange, if it is created later, is cancelled below.
          start.then((created) => created.cancel()).ignore();
          throw DioException.connectionTimeout(
            requestOptions: options,
            timeout: connectTimeout,
          );
        });
      }
      exchange = await start;
    } on TransportFailure catch (failure) {
      throw _map(failure, options);
    }
    final tracked = WeakReference(exchange);
    _inFlight
      ..removeWhere((e) => e.target == null)
      ..add(tracked);
    unawaited(exchange.done.whenComplete(() => _inFlight.remove(tracked)));
    if (_closed) exchange.cancel();

    // Dio itself reports the CancelToken's error; the adapter only stops
    // the native request.
    cancelFuture?.whenComplete(exchange.cancel);

    final sendTimeout = _positive(options.sendTimeout);
    if (rest != null) {
      unawaited(exchange
          .sendBody(
            rest,
            guardWrite: sendTimeout == null
                ? null
                : (write) => write.timeout(sendTimeout, onTimeout: () {
                      final error = DioException.sendTimeout(
                        timeout: sendTimeout,
                        requestOptions: options,
                      );
                      exchange.cancel(error);
                      throw error;
                    }),
          )
          .catchError((Object _) {}));
    }

    TransportHead head;
    try {
      var headFuture = exchange.head;
      if (connectTimeout != null) {
        final left = connectTimeout - DateTime.now().difference(started);
        headFuture = headFuture.timeout(
          left.isNegative ? Duration.zero : left,
          onTimeout: () {
            final error = DioException.connectionTimeout(
              requestOptions: options,
              timeout: connectTimeout,
            );
            exchange.cancel(error);
            throw error;
          },
        );
      }
      head = await headFuture;
    } on TransportFailure catch (failure) {
      throw _map(failure, options);
    } on DioException {
      rethrow;
    } catch (e, s) {
      // An error of the request's own body stream.
      throw DioException(requestOptions: options, error: e, stackTrace: s);
    }

    final responseHeaders = <String, List<String>>{};
    for (var i = 0; i < head.headers.length; i += 2) {
      responseHeaders
          .putIfAbsent(head.headers[i].toLowerCase(), () => [])
          .add(head.headers[i + 1]);
    }

    Stream<Uint8List> stream = exchange.body.handleError(
      (Object e) => throw e is TransportFailure ? _map(e, options) : e,
    );
    final receiveTimeout = _positive(options.receiveTimeout);
    if (receiveTimeout != null) {
      stream = stream.timeout(receiveTimeout, onTimeout: (sink) {
        final error = DioException.receiveTimeout(
          timeout: receiveTimeout,
          requestOptions: options,
        );
        exchange.cancel(error);
        sink
          ..addError(error)
          ..close();
      });
    }

    return ResponseBody(
      stream,
      head.status,
      statusMessage: head.reason,
      headers: responseHeaders,
      isRedirect: head.redirects.isNotEmpty ||
          const {301, 302, 303, 307, 308}.contains(head.status),
      redirects: [
        for (final r in head.redirects)
          RedirectRecord(r.status, r.method, r.url),
      ],
      onClose: exchange.cancel,
    );
  }

  /// Stops new requests; with [force], cancels the requests in flight.
  @override
  void close({bool force = false}) {
    _closed = true;
    if (force) {
      for (final exchange in _inFlight.toList()) {
        exchange.target?.cancel();
      }
    }
  }

  static Duration? _positive(Duration? d) =>
      d != null && d > Duration.zero ? d : null;

  static DioException _map(TransportFailure failure, RequestOptions options) {
    final code = failure.code;
    if (verdictCodes.contains(code)) {
      return DioException.badCertificate(
        requestOptions: options,
        error: TrustPinException(code, failure.message),
      );
    }
    if (trustPinFailureCodes.contains(code)) {
      return DioException.connectionError(
        requestOptions: options,
        reason: failure.message,
        error: TrustPinException(code, failure.message),
      );
    }
    switch (code) {
      case 'CANCELLED':
        return DioException.requestCancelled(
          requestOptions: options,
          reason: failure.message,
        );
      case 'REDIRECT_LIMIT':
        return DioException(
          requestOptions: options,
          type: DioExceptionType.badResponse,
          message: 'Redirect limit exceeded',
        );
      default:
        return DioException.connectionError(
          requestOptions: options,
          reason: failure.message,
          error: failure,
        );
    }
  }
}

class _Prefix {
  _Prefix(this.bytes, this.rest);
  final Uint8List bytes;

  /// The whole body as a stream (prefix first) when it is longer than the
  /// limit; `null` when [bytes] is the whole body.
  final Stream<List<int>>? rest;
}

/// Reads up to [inlineBodyLimit] bytes of [stream]. When the stream ends
/// within the limit, returns them as the whole body; otherwise returns a
/// stream of the prefix followed by the remainder (the subscription is
/// paused meanwhile, so nothing more is buffered).
Future<_Prefix> _bufferPrefix(Stream<Uint8List> stream) {
  final builder = BytesBuilder(copy: false);
  final completer = Completer<_Prefix>();
  late final StreamSubscription<Uint8List> sub;
  sub = stream.listen(
    (chunk) {
      builder.add(chunk);
      if (builder.length > inlineBodyLimit) {
        sub.pause();
        final prefix = builder.takeBytes();
        final controller = StreamController<List<int>>(
          onListen: () {},
          onPause: sub.pause,
          onResume: sub.resume,
          onCancel: sub.cancel,
        );
        controller.add(prefix);
        sub.onData(controller.add);
        sub.onError(controller.addError);
        sub.onDone(controller.close);
        controller.onListen = sub.resume;
        completer.complete(_Prefix(prefix, controller.stream));
      }
    },
    onError: (Object e, StackTrace s) {
      if (!completer.isCompleted) completer.completeError(e, s);
    },
    onDone: () {
      if (!completer.isCompleted) {
        completer.complete(_Prefix(builder.takeBytes(), null));
      }
    },
    cancelOnError: true,
  );
  return completer.future;
}
