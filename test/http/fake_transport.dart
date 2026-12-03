import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A scripted native side of `cloud.trustpin.sdk.flutter/transport`.
///
/// Each `start` creates a [FakeRequest], keyed as native keys it: by the
/// session token and the request id together. A call for a pair that does
/// not exist fails with `INVALID_ARGUMENTS` (`cancel` succeeds). A test
/// answers a request's `head` and each of its `read`s by completing the
/// completers the fake exposes, so the order of channel calls can be
/// observed. `cancel` answers the pending `head` and `read` with
/// `CANCELLED`, as native does.
class FakeTransport {
  FakeTransport() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, _handle);
  }

  static const MethodChannel channel =
      MethodChannel('cloud.trustpin.sdk.flutter/transport');

  final List<MethodCall> calls = [];

  /// Keyed by `'<sessionToken>/<requestId>'`.
  final Map<String, FakeRequest> requests = {};
  final List<String> tokens = [];

  /// The `root` flag of each `attach`, in order.
  final List<bool?> rootFlags = [];

  /// The `run` argument of each `attach`, in order.
  final List<Object?> attachRuns = [];

  /// The run `attach` answers.
  int run = 1;

  /// Tokens of the `detach` calls, in order.
  final List<String> detaches = [];

  /// Error code `start` answers with, when set.
  String? startError;

  /// Whether `write` waits for [FakeRequest.ackWrite] before answering.
  bool holdWrites = false;

  /// Answers `head` immediately with this map, when set.
  Map<String, Object?>? autoHead;

  /// Answers each `read` immediately from this list, then null, when set.
  List<List<int>>? autoBody;

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  Iterable<String> get methods => calls.map((c) => c.method);

  FakeRequest get last => requests.values.last;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? {};
    final token = args['sessionToken'];
    if (token is! String) {
      throw PlatformException(code: 'INVALID_ARGUMENTS', message: 'token');
    }
    if (call.method == 'attach') {
      tokens.add(token);
      rootFlags.add(args['root'] as bool?);
      attachRuns.add(args['run']);
      return run;
    }
    if (call.method == 'detach') {
      detaches.add(token);
      return null;
    }
    final id = args['requestId']! as int;
    final key = '$token/$id';
    switch (call.method) {
      case 'start':
        if (startError != null) {
          throw PlatformException(code: startError!, message: 'refused');
        }
        if (requests.containsKey(key)) {
          throw PlatformException(code: 'INVALID_ARGUMENTS', message: 'in use');
        }
        final request = requests[key] = FakeRequest(id, args, token);
        if (autoHead != null) request.head.complete(autoHead);
        return null;
      case 'cancel':
        requests[key]?._cancel();
        return null;
    }
    final request = requests[key];
    if (request == null) {
      throw PlatformException(code: 'INVALID_ARGUMENTS', message: 'unknown');
    }
    if (request.cancelled) {
      throw PlatformException(code: 'CANCELLED', message: 'gone');
    }
    switch (call.method) {
      case 'write':
        request.writes.add(args['chunk']! as Uint8List);
        if (holdWrites) {
          final ack = Completer<void>();
          request._acks.add(ack);
          await ack.future;
        }
        return null;
      case 'finish':
        request.finished = true;
        return null;
      case 'head':
        return request.head.future;
      case 'read':
        request.readCalls++;
        if (autoBody != null) {
          final index = request.readCalls - 1;
          return index < autoBody!.length
              ? Uint8List.fromList(autoBody![index])
              : null;
        }
        final read = Completer<Uint8List?>();
        request.reads.add(read);
        return read.future;
    }
    throw MissingPluginException(call.method);
  }
}

class FakeRequest {
  FakeRequest(this.id, this.args, this.token);

  final int id;
  final String token;
  final Map<String, Object?> args;
  final List<Uint8List> writes = [];
  final List<Completer<void>> _acks = [];
  final Completer<Map<String, Object?>> head = Completer();
  final List<Completer<Uint8List?>> reads = [];
  bool finished = false;
  bool cancelled = false;
  int readCalls = 0;

  int get pendingAcks => _acks.length;

  void ackWrite() => _acks.removeAt(0).complete();

  void respond({
    int status = 200,
    List<String> headers = const [],
    String? url,
    List<Map<String, Object?>> redirects = const [],
    int contentLength = -1,
  }) {
    head.complete({
      'status': status,
      'reason': 'OK',
      'headers': headers,
      'url': url ?? args['url'],
      'redirects': redirects,
      'contentLength': contentLength,
    });
  }

  void fail(String code) => head
      .completeError(PlatformException(code: code, message: 'native $code'));

  /// Answers the oldest pending read with [bytes] (null: end of body).
  void chunk(List<int>? bytes) => reads
      .firstWhere((r) => !r.isCompleted)
      .complete(bytes == null ? null : Uint8List.fromList(bytes));

  void _cancel() {
    if (cancelled) return;
    cancelled = true;
    final error = PlatformException(code: 'CANCELLED', message: 'cancelled');
    if (!head.isCompleted) head.completeError(error);
    for (final r in reads) {
      if (!r.isCompleted) r.completeError(error);
    }
    for (final a in _acks) {
      if (!a.isCompleted) a.completeError(error);
    }
  }
}

Map<String, Object?> okHead({
  int status = 200,
  List<String> headers = const [],
  String url = 'https://example.com/',
}) =>
    {
      'status': status,
      'reason': 'OK',
      'headers': headers,
      'url': url,
      'redirects': <Object?>[],
      'contentLength': -1,
    };

/// Lets pending microtasks and channel replies run.
Future<void> settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Allocates until [done] holds (a garbage collection ran and its
/// finalizers fired), or gives up after about two seconds.
Future<void> collectGarbageUntil(bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    var junk = <Uint8List>[];
    for (var j = 0; j < 64; j++) {
      junk.add(Uint8List(256 * 1024));
    }
    junk = const [];
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await settle();
  }
}
