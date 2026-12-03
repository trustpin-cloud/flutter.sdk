import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trustpin_sdk/src/http/transport_channel.dart';

import 'fake_transport.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeTransport native;
  late TransportChannel channel;

  setUp(() {
    native = FakeTransport();
    channel = TransportChannel();
  });

  tearDown(() => native.dispose());

  Future<TransportExchange> open({bool streamed = false, Uint8List? body}) =>
      channel.start(
        instanceId: null,
        method: streamed ? 'POST' : 'GET',
        url: Uri.parse('https://example.com/a'),
        headers: const ['Accept', 'a', 'Accept', 'b'],
        body: body,
        streamed: streamed,
      );

  test('attach on first use', () async {
    expect(native.calls, isEmpty);
    await open();
    await open();
    expect(native.methods.where((m) => m == 'attach'), hasLength(1));
    expect(native.calls.first.method, 'attach');
    expect(native.tokens.single, isNotEmpty);

    // Another isolate session gets another token.
    await TransportChannel().start(
      instanceId: 'payments',
      method: 'GET',
      url: Uri.parse('https://example.com/'),
      headers: const [],
    );
    expect(native.tokens, hasLength(2));
    expect(native.tokens[0], isNot(native.tokens[1]));
  });

  test('every call carries the session token', () async {
    final exchange = await open(streamed: true);
    await exchange.sendBody(Stream.value([1, 2, 3]));
    native.last.respond();
    await exchange.head;
    final reading = exchange.body.toList();
    await settle();
    native.last.chunk(null);
    await reading;
    final other = await open();
    other.cancel();
    await settle();

    final token = native.tokens.single;
    expect(
      native.methods.toSet(),
      containsAll(
          ['attach', 'start', 'write', 'finish', 'head', 'read', 'cancel']),
    );
    for (final call in native.calls) {
      expect((call.arguments as Map)['sessionToken'], token,
          reason: '${call.method} carries the token');
    }
  });

  test('attach says whether this is the root isolate', () async {
    await open();
    expect(native.rootFlags, [isTrue]);

    await TransportChannel(rootIsolate: false).start(
      instanceId: null,
      method: 'GET',
      url: Uri.parse('https://example.com/'),
      headers: const [],
    );
    expect(native.rootFlags, [isTrue, isFalse]);
  });

  test('two sessions with the same request id stay separate', () async {
    final root = await open();
    final background = await TransportChannel(rootIsolate: false).start(
      instanceId: null,
      method: 'GET',
      url: Uri.parse('https://example.com/b'),
      headers: const [],
    );
    expect(root.id, background.id, reason: 'ids are per session');
    expect(native.requests, hasLength(2));
    final rootRequest =
        native.requests.values.firstWhere((r) => r.token == native.tokens[0]);
    final backgroundRequest =
        native.requests.values.firstWhere((r) => r.token == native.tokens[1]);

    // Cancelling one session's request leaves the other's alone.
    background.cancel();
    await settle();
    expect(backgroundRequest.cancelled, isTrue);
    expect(rootRequest.cancelled, isFalse);

    // The root request gets its own head and body, nothing of the other.
    rootRequest.respond(status: 201);
    expect((await root.head).status, 201);
    final body = root.body.toList();
    await settle();
    rootRequest.chunk([7]);
    await settle();
    rootRequest.chunk(null);
    expect(await body, [
      [7]
    ]);
  });

  Future<TransportExchange> openOn(TransportChannel on) => on.start(
        instanceId: null,
        method: 'GET',
        url: Uri.parse('https://example.com/b'),
        headers: const [],
      );

  Future<void> drain(TransportExchange exchange) async {
    native.requests.values
        .firstWhere((r) => r.id == exchange.id && !r.head.isCompleted)
        .respond();
    final reading = exchange.body.toList();
    await settle();
    native.requests.values.lastWhere((r) => r.id == exchange.id).chunk(null);
    await reading;
    await settle();
  }

  group('session detach', () {
    test('a background session detaches when its last request ends', () async {
      native.run = 4;
      final background = TransportChannel(rootIsolate: false);
      final first = await openOn(background);
      expect(native.detaches, isEmpty);
      await drain(first);
      expect(native.detaches, [native.tokens.single]);

      // The next request attaches again, with the run it was given.
      final second = await openOn(background);
      expect(native.attachRuns, [null, 4]);
      second.cancel();
      await settle();
      expect(native.detaches, hasLength(2));
      expect(native.methods.toList().sublist(native.methods.length - 2),
          ['cancel', 'detach'],
          reason: 'the cancel reaches native before the detach');
    });

    test('a background session keeps its place while a request is live',
        () async {
      final background = TransportChannel(rootIsolate: false);
      final first = await openOn(background);
      final second = await openOn(background);
      first.cancel();
      await settle();
      expect(native.detaches, isEmpty, reason: 'the second is still live');
      await drain(second);
      expect(native.detaches, hasLength(1));
    });

    test('a failed start counts as ended', () async {
      final background = TransportChannel(rootIsolate: false);
      native.startError = 'TOO_MANY_REQUESTS';
      await expectLater(openOn(background), throwsA(isA<TransportFailure>()));
      await settle();
      expect(native.detaches, hasLength(1));
    });

    test('the root session never detaches', () async {
      final exchange = await open();
      await drain(exchange);
      exchange.cancel();
      await settle();
      expect(native.detaches, isEmpty);
    });
  });

  group('finalizer', () {
    test('a collected exchange cancels its native request', () async {
      final background = TransportChannel(rootIsolate: false);
      final exchange = await openOn(background);
      // What the finalizer runs once the exchange is garbage-collected.
      background.onExchangeCollected(exchange.id);
      await settle();
      expect(native.last.cancelled, isTrue);
      expect(native.methods.where((m) => m == 'cancel'), hasLength(1));
      expect(native.detaches, hasLength(1), reason: 'its slot is released');

      background.onExchangeCollected(exchange.id);
      await settle();
      expect(native.methods.where((m) => m == 'cancel'), hasLength(1),
          reason: 'once');
    });

    test('an exchange that ended sends nothing when collected', () async {
      final exchange = await open();
      await drain(exchange);
      final before = native.calls.length;
      channel.onExchangeCollected(exchange.id);
      await settle();
      expect(native.calls, hasLength(before));
    });
  });

  test('start sends the request as the protocol says', () async {
    await open(body: Uint8List.fromList([1, 2, 3]));
    final start = native.calls.firstWhere((c) => c.method == 'start');
    final args = (start.arguments as Map).cast<String, Object?>();
    expect(args['method'], 'GET');
    expect(args['url'], 'https://example.com/a');
    expect(args['headers'], ['Accept', 'a', 'Accept', 'b']);
    expect(args['body'], [1, 2, 3]);
    expect(args['streamedBody'], isFalse);
    expect(args['followRedirects'], isTrue);
    expect(args['maxRedirects'], 5);
    expect(args.containsKey('instanceId'), isTrue);
  });

  test('read only while listened', () async {
    final exchange = await open();
    native.last.respond();
    await exchange.head;
    await settle();
    expect(native.last.readCalls, 0, reason: 'no read before a listener');

    final received = <int>[];
    final done = Completer<void>();
    exchange.body.listen(received.addAll, onDone: done.complete);
    await settle();
    expect(native.last.readCalls, 1);
    await settle();
    expect(native.last.readCalls, 1, reason: 'one read outstanding at a time');

    native.last.chunk([1, 2]);
    await settle();
    expect(native.last.readCalls, 2);
    native.last.chunk(null);
    await done.future;
    expect(received, [1, 2]);
    expect(native.last.readCalls, 2);
  });

  test('pause stops reads', () async {
    final exchange = await open();
    native.last.respond();
    await exchange.head;

    late StreamSubscription<Uint8List> sub;
    sub = exchange.body.listen((_) => sub.pause());
    await settle();
    native.last.chunk([1]);
    await settle();
    final whilePaused = native.last.readCalls;
    await settle();
    expect(native.last.readCalls, whilePaused, reason: 'no read while paused');
    expect(whilePaused, lessThanOrEqualTo(2));

    sub.resume();
    await settle();
    expect(native.last.readCalls, greaterThan(whilePaused - 1));
    await sub.cancel();
    await settle();
    expect(native.methods, contains('cancel'));
  });

  test('write awaits ack', () async {
    native.holdWrites = true;
    final exchange = await open(streamed: true);
    final writes = exchange.sendBody(
      Stream.fromIterable([
        Uint8List(10),
        Uint8List(100 * 1024), // split into 64 KiB + 36 KiB
      ]),
    );
    await settle();
    expect(native.last.writes, hasLength(1));
    await settle();
    expect(native.last.writes, hasLength(1), reason: 'next write waits');

    native.last.ackWrite();
    await settle();
    expect(native.last.writes, hasLength(2));
    expect(native.last.writes[1].length, 64 * 1024);
    native.last.ackWrite();
    await settle();
    expect(native.last.writes[2].length, 36 * 1024);
    expect(native.last.finished, isFalse);
    native.last.ackWrite();
    await writes;
    expect(native.last.finished, isTrue);
  });

  test('cancel fails a pending head and never yields it', () async {
    final exchange = await open();
    final head = exchange.head;
    exchange.cancel();
    exchange.cancel();
    await expectLater(
      head,
      throwsA(
          isA<TransportFailure>().having((f) => f.code, 'code', 'CANCELLED')),
    );
    expect(native.methods.where((m) => m == 'cancel'), hasLength(1));
  });

  test('a native head arriving after cancel is dropped', () async {
    final exchange = await open();
    final head = exchange.head;
    // The reply is already on its way when Dart cancels.
    native.last.respond();
    exchange.cancel();
    await expectLater(head, throwsA(isA<TransportFailure>()));
  });

  test('channel failure is a failure, not a response', () async {
    native.dispose();
    await expectLater(open(), throwsA(isA<TransportFailure>()));
  });

  test('a malformed head is a failure and cancels native', () async {
    final exchange = await open();
    native.last.head.complete({'status': 'two hundred'});
    await expectLater(exchange.head, throwsA(isA<TransportFailure>()));
    await settle();
    expect(native.methods, contains('cancel'));
  });

  test('body error ends the stream with a failure', () async {
    final exchange = await open();
    native.last.respond();
    await exchange.head;
    final errors = <Object>[];
    final done = Completer<void>();
    exchange.body.listen(null, onError: errors.add, onDone: done.complete);
    await settle();
    native.last.reads.last.completeError(
      PlatformException(code: 'CONNECTION_FAILED', message: 'reset'),
    );
    await done.future;
    expect(
        errors.single,
        isA<TransportFailure>()
            .having((f) => f.code, 'code', 'CONNECTION_FAILED'));
  });

  test('cancel before the body is listened to ends it with the failure',
      () async {
    final exchange = await open();
    native.last.respond();
    await exchange.head;
    exchange.cancel();
    await settle();
    await expectLater(
      exchange.body.toList(),
      throwsA(
          isA<TransportFailure>().having((f) => f.code, 'code', 'CANCELLED')),
    );
    expect(native.last.readCalls, 0);
  });

  test('a malformed Content-Length is a failure', () async {
    for (final value in ['-1', 'ten', '1, 2']) {
      final exchange = await open();
      native.last.respond(headers: ['Content-Length', value]);
      await expectLater(exchange.head, throwsA(isA<TransportFailure>()),
          reason: value);
      await settle();
      expect(native.last.cancelled, isTrue, reason: value);
    }
    final exchange = await open();
    native.last.respond(headers: ['Content-Length', '12']);
    expect((await exchange.head).headers, ['Content-Length', '12']);
  });

  test('CR, LF and NUL in header values become spaces', () async {
    final exchange = await open();
    native.last.respond(headers: ['X-Bad', '1\x002\r3\n4']);
    expect((await exchange.head).headers, ['X-Bad', '1 2 3 4']);
  });
}
