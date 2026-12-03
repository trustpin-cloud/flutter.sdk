// The Dart side of the native HTTP transport (plan 1.2). Not exported:
// TrustPinHttpClient and TrustPinDioAdapter are the public API.

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Channel of the native transport.
const String transportChannelName = 'cloud.trustpin.sdk.flutter/transport';

/// A buffered body up to this size is sent inline with `start`.
const int inlineBodyLimit = 4 * 1024 * 1024;

/// The largest chunk of one `write`.
const int writeChunkSize = 64 * 1024;

/// The largest chunk one `read` asks for.
const int readChunkSize = 64 * 1024;

/// Codes for which TrustPin refused the server in the handshake.
const Set<String> verdictCodes = {
  'PINS_MISMATCH',
  'ALL_PINS_EXPIRED',
  'DOMAIN_NOT_REGISTERED',
  'PLATFORM_TRUST_FAILED',
  'HANDSHAKE_REJECTED',
};

/// Lifecycle or transient TrustPin failures inside the handshake or at client
/// creation, and the transport's own `INSECURE_REDIRECT`: all are reported as
/// a `TrustPinException`.
const Set<String> trustPinFailureCodes = {
  'INVALID_PROJECT_CONFIG',
  'ERROR_FETCHING_PINNING_INFO',
  'CONFIGURATION_VALIDATION_FAILED',
  'CONFIG_INTEGRITY_FAILED',
  'FETCH_CERTIFICATE_TIMEOUT',
  'INVALID_SERVER_CERT',
  'UNSUPPORTED_DEVICE',
  'SSL_CONTEXT_SETUP_FAILED',
  'SETUP_IN_PROGRESS',
  'LOCK_TIMEOUT',
  'ALREADY_INITIALIZED',
  'UNKNOWN_ERROR',
  'INSECURE_REDIRECT',
};

/// A failed transport request, with the native code (plan 1.2, "Errors").
/// The client and the adapter map it to their own exception types.
class TransportFailure implements Exception {
  const TransportFailure(this.code, this.message);

  /// The code of a channel failure (no native plugin, a malformed reply).
  static const String channelFailed = 'CONNECTION_FAILED';

  final String code;
  final String message;

  bool get isCancelled => code == 'CANCELLED';

  @override
  String toString() => 'TransportFailure($code): $message';
}

/// One redirect the native client followed.
class TransportRedirect {
  const TransportRedirect(this.status, this.method, this.url);
  final int status;
  final String method;
  final Uri url;
}

/// The response head (`head` reply).
class TransportHead {
  const TransportHead({
    required this.status,
    required this.reason,
    required this.headers,
    required this.url,
    required this.redirects,
    required this.contentLength,
  });

  final int status;
  final String reason;

  /// Flat: name, value, name, value; repeated names kept in order.
  final List<String> headers;

  /// The final URL, after redirects.
  final Uri url;
  final List<TransportRedirect> redirects;

  /// `null` when unknown (or decoded by the native client).
  final int? contentLength;

  static final RegExp _unsafeInValue = RegExp('[\r\n\x00]');
  static final RegExp _contentLength = RegExp(r'^[0-9]+$');

  /// Throws [FormatException] for a malformed reply, including a
  /// `Content-Length` that is not one non-negative integer.
  factory TransportHead.fromWire(Object? wire) {
    if (wire is! Map) throw const FormatException('head');
    final status = wire['status'];
    final headers = wire['headers'];
    final url = wire['url'];
    if (status is! int || headers is! List || url is! String) {
      throw const FormatException('head');
    }
    final flat = [
      for (final h in headers.cast<String>())
        // RFC 9110: CR, LF and NUL in a field value are replaced with SP.
        h.replaceAll(_unsafeInValue, ' '),
    ];
    if (flat.length.isOdd) throw const FormatException('headers');
    for (var i = 0; i < flat.length; i += 2) {
      if (flat[i].toLowerCase() == 'content-length' &&
          !_contentLength.hasMatch(flat[i + 1].trim())) {
        throw const FormatException('content-length');
      }
    }
    final redirects = <TransportRedirect>[
      for (final r in (wire['redirects'] as List?) ?? const [])
        if (r is Map)
          TransportRedirect(
            r['status'] as int,
            r['method'] as String,
            Uri.parse(r['url'] as String),
          ),
    ];
    final length = wire['contentLength'];
    return TransportHead(
      status: status,
      reason: (wire['reason'] as String?) ?? '',
      headers: flat,
      url: Uri.parse(url),
      redirects: redirects,
      contentLength: length is int && length >= 0 ? length : null,
    );
  }
}

/// The transport channel of one isolate session.
///
/// Every call carries this session's token, and native keys its requests by
/// the token and the request id together, so two isolates on one engine (the
/// root isolate and a background isolate, each with its own session) never
/// reach each other's requests. Request ids are unique per session.
///
/// The first request sends `attach` with the token and whether this is the
/// root isolate. Only a root-isolate attach cancels the requests of earlier
/// sessions (a hot restart); a background isolate's attach cancels nothing.
///
/// A background isolate's session sends `detach` once it has no request
/// left (none starting, none open), so native drops its entry: the end of an
/// isolate is not observable, and isolates that come and go must not grow
/// native's session table. Its next request attaches again, with the run
/// native gave it. The root session never detaches. `detach` cancels
/// nothing, and native keeps a session that still has a request.
///
/// A background isolate must call
/// `BackgroundIsolateBinaryMessenger.ensureInitialized` with the root
/// isolate's `RootIsolateToken` before its first request.
class TransportChannel {
  TransportChannel({MethodChannel? channel, bool? rootIsolate})
      : _channel = channel ?? const MethodChannel(transportChannelName),
        _rootIsolate = rootIsolate ?? RootIsolateToken.instance != null;

  /// The channel the client and the adapter use: one per isolate.
  static final TransportChannel shared = TransportChannel();

  final MethodChannel _channel;
  final bool _rootIsolate;
  final String _sessionToken = _newToken();
  Future<void>? _attached;
  int _lastRequestId = 0;

  /// The run native answered to the last `attach`.
  int? _run;

  /// Starts not answered yet.
  int _starting = 0;

  /// Requests started and not ended (nor collected).
  final Set<int> _open = {};

  static String _newToken() {
    final random = Random.secure();
    return List.generate(
            16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Future<void> _attach() => _attached ??= _invoke<Object>(
        'attach',
        {'root': _rootIsolate, if (_run != null) 'run': _run},
      ).then((run) {
        if (run is int) _run = run;
      }).catchError((Object e) {
        _attached = null; // retried by the next request
        throw e;
      });

  /// A background session with no request left detaches (see the class).
  void _detachIfIdle() {
    if (_rootIsolate || _starting > 0 || _open.isNotEmpty) return;
    if (_attached == null) return;
    _attached = null;
    _invoke<void>('detach', const {}).ignore();
  }

  /// The exchange [id] ended: its cancel, if any, is already sent.
  void _exchangeEnded(int id) {
    if (_open.remove(id)) _detachIfIdle();
  }

  /// The finalizer's callback: the exchange [id] was garbage-collected
  /// without being read to its end or cancelled, so native still holds its
  /// request and its slot. Cancels it.
  @visibleForTesting
  void onExchangeCollected(int id) {
    if (!_open.remove(id)) return;
    _invoke<void>('cancel', {'requestId': id}).ignore();
    _detachIfIdle();
  }

  /// Starts a request and asks for its head at once. Throws
  /// [TransportFailure] when native refuses it.
  Future<TransportExchange> start({
    required String? instanceId,
    required String method,
    required Uri url,
    required List<String> headers,
    Uint8List? body,
    bool streamed = false,
    bool followRedirects = true,
    int maxRedirects = 5,
  }) async {
    _starting++;
    final int id;
    try {
      await _attach();
      id = ++_lastRequestId;
      await _invoke<void>('start', {
        'requestId': id,
        'instanceId': instanceId,
        'method': method,
        'url': url.toString(),
        'headers': headers,
        'body': streamed ? null : body,
        'streamedBody': streamed,
        'followRedirects': followRedirects,
        'maxRedirects': maxRedirects,
      });
    } on Object {
      _starting--;
      _detachIfIdle();
      rethrow;
    }
    _starting--;
    _open.add(id);
    return TransportExchange._(this, id);
  }

  /// Every error of a channel call becomes a [TransportFailure]: a native
  /// code, or [TransportFailure.channelFailed] for anything else.
  /// Every call carries the session token.
  Future<T?> _invoke<T>(String method, Map<String, Object?> arguments) async {
    try {
      return await _channel.invokeMethod<T>(
        method,
        {...arguments, 'sessionToken': _sessionToken},
      );
    } on PlatformException catch (e) {
      throw TransportFailure(e.code, e.message ?? e.code);
    } on MissingPluginException {
      throw const TransportFailure(
        TransportFailure.channelFailed,
        'the native HTTP transport is not available on this platform',
      );
    } catch (e) {
      throw TransportFailure(TransportFailure.channelFailed, '$e');
    }
  }
}

/// One request on the transport: its head, its streamed body, its response
/// body, and its cancellation.
///
/// Fail closed: once cancelled (or failed), the head and the body only ever
/// report the failure, whatever native replies later.
///
/// An exchange holds one of its engine's request slots (native caps the
/// requests in flight per engine, all isolates together) until its body is
/// read to the end, it fails, or it is cancelled. One dropped without any of
/// these is cancelled when Dart garbage-collects it, which may be much later.
class TransportExchange {
  TransportExchange._(this._channel, this.id) {
    _finalizer.attach(this, _Collected(_channel, id), detach: this);
    _channel._invoke<Object>('head', {'requestId': id}).then(
      (wire) {
        if (_ended != null) return;
        try {
          _head.complete(TransportHead.fromWire(wire));
        } on Object {
          _end(const TransportFailure(
            TransportFailure.channelFailed,
            'malformed response head',
          ));
        }
      },
      onError: (Object e) {
        // Native has already dropped the request.
        _nativeDone = true;
        _end(e is TransportFailure
            ? e
            : TransportFailure(TransportFailure.channelFailed, '$e'));
      },
    );
    _head.future.ignore();
  }

  /// Cancels the native request of an exchange collected while open.
  static final Finalizer<_Collected> _finalizer =
      Finalizer((c) => c.channel.onExchangeCollected(c.id));

  final TransportChannel _channel;
  final int id;
  final Completer<TransportHead> _head = Completer();
  late final StreamController<Uint8List> _body = StreamController(
    onListen: _pump,
    onResume: _pump,
    onCancel: () {
      _listenerCancelled = true;
      _end(const TransportFailure('CANCELLED', 'response stream cancelled'));
    },
  );
  bool _reading = false;
  bool _listenerCancelled = false;
  bool _nativeDone = false;
  TransportFailure? _ended;
  final Completer<void> _done = Completer();

  /// The response head, or a [TransportFailure].
  Future<TransportHead> get head => _head.future;

  /// The response body, read from native only while it is listened to and
  /// not paused, one chunk at a time. Cancelling the subscription cancels
  /// the request. Errors are [TransportFailure]s.
  Stream<Uint8List> get body => _body.stream;

  /// Completes when the exchange is over: body read to its end, failed or
  /// cancelled.
  Future<void> get done => _done.future;

  bool get isCancelled => _ended?.isCancelled ?? false;

  /// Writes [stream] as the streamed request body, each chunk acknowledged
  /// by native before the next is sent, then `finish`. A failed write stops
  /// the body: the head carries the request's failure. An error of
  /// [stream] itself cancels the request and fails the head with it.
  Future<void> sendBody(
    Stream<List<int>> stream, {
    Future<void> Function(Future<void> write)? guardWrite,
  }) async {
    final completer = Completer<void>();
    late final StreamSubscription<List<int>> sub;
    sub = stream.listen(
      (data) {
        sub.pause();
        _writeAll(data, guardWrite).then((accepted) {
          if (!accepted || _ended != null) {
            sub.cancel();
            if (!completer.isCompleted) completer.complete();
          } else {
            sub.resume();
          }
        }, onError: (Object e) {
          sub.cancel();
          if (!completer.isCompleted) completer.completeError(e);
        });
      },
      onError: (Object e, StackTrace s) {
        sub.cancel();
        cancel(e);
        if (!completer.isCompleted) completer.completeError(e, s);
      },
      onDone: () {
        if (_ended != null) {
          if (!completer.isCompleted) completer.complete();
          return;
        }
        _channel._invoke<void>('finish', {'requestId': id}).then(
          (_) => completer.isCompleted ? null : completer.complete(),
          onError: (Object _) =>
              completer.isCompleted ? null : completer.complete(),
        );
      },
      cancelOnError: true,
    );
    return completer.future;
  }

  /// Whether native accepted every byte of [data].
  Future<bool> _writeAll(
    List<int> data,
    Future<void> Function(Future<void> write)? guardWrite,
  ) async {
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    for (var offset = 0; offset < bytes.length; offset += writeChunkSize) {
      if (_ended != null) return false;
      final end = min(offset + writeChunkSize, bytes.length);
      final write = _channel._invoke<void>('write', {
        'requestId': id,
        'chunk': Uint8List.sublistView(bytes, offset, end),
      });
      try {
        await (guardWrite == null ? write : guardWrite(write));
      } on TransportFailure {
        // The request failed or was cancelled: its head says why.
        return false;
      }
    }
    return true;
  }

  /// Cancels the request: native is told once, and the head (if pending)
  /// and the body (if open) fail with [error], a `CANCELLED`
  /// [TransportFailure] by default. Idempotent.
  void cancel([Object? error]) {
    _end(error ?? const TransportFailure('CANCELLED', 'request cancelled'));
  }

  void _end(Object error) {
    if (_ended != null) return;
    _ended = error is TransportFailure
        ? error
        : TransportFailure('CANCELLED', '$error');
    if (!_nativeDone) {
      _nativeDone = true;
      _channel._invoke<void>('cancel', {'requestId': id}).ignore();
    }
    _released();
    if (!_head.isCompleted) _head.completeError(error);
    // A listener that cancelled its subscription is gone: nothing to tell.
    // A body not listened to yet keeps the failure for its first listener.
    if (!_listenerCancelled && !_body.isClosed) {
      _body.addError(error);
      _body.close();
    }
    if (!_done.isCompleted) _done.complete();
  }

  Future<void> _pump() async {
    if (_reading) return;
    _reading = true;
    try {
      await _head.future;
      while (_ended == null && _body.hasListener && !_body.isPaused) {
        final chunk = await _channel._invoke<Uint8List>(
          'read',
          {'requestId': id, 'max': readChunkSize},
        );
        if (_ended != null) return;
        if (chunk == null) {
          _nativeDone = true;
          _ended = const TransportFailure('DONE', 'end of body');
          _released();
          await _body.close();
          if (!_done.isCompleted) _done.complete();
          return;
        }
        _body.add(chunk);
      }
    } on TransportFailure catch (e) {
      if (_ended == null) {
        _nativeDone = true;
        _end(e);
      }
    } on Object {
      // The head failed: already reported through the head.
    } finally {
      _reading = false;
    }
  }

  /// Native no longer holds the request: its slot is free.
  void _released() {
    _finalizer.detach(this);
    _channel._exchangeEnded(id);
  }

  @visibleForTesting
  bool get ended => _ended != null;
}

/// What the finalizer of an exchange needs: never the exchange itself.
class _Collected {
  const _Collected(this.channel, this.id);
  final TransportChannel channel;
  final int id;
}
