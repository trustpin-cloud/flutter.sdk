import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:trustpin_sdk/trustpin_sdk.dart';

import 'fake_transport.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeTransport native;

  setUp(() => native = FakeTransport());
  tearDown(() => native.dispose());

  final url = Uri.parse('https://example.com/data?q=1');

  test('sends inline and returns the native response', () async {
    final client = TrustPinHttpClient();
    final request = http.Request('POST', url)
      ..headers['Content-Type'] = 'text/plain'
      ..body = 'hello';
    final pending = client.send(request);
    await settle();
    final start = (native.last.args);
    expect(start['method'], 'POST');
    expect(start['url'], url.toString());
    expect(start['body'], utf8.encode('hello'));
    expect(start['streamedBody'], isFalse);
    expect(start['instanceId'], isNull);

    native.last.respond(
      status: 201,
      headers: ['Set-Cookie', 'a=1', 'set-cookie', 'b=2', 'X-One', 'v'],
      url: 'https://example.com/final',
      contentLength: 2,
    );
    final response = await pending;
    expect(response.statusCode, 201);
    expect(response.headers['set-cookie'], 'a=1,b=2');
    expect(response.headers['x-one'], 'v');
    expect(response.url, Uri.parse('https://example.com/final'));
    expect(response.contentLength, 2);
    expect(response.request, same(request));

    final body = response.stream.toBytes();
    await settle();
    native.last.chunk([104, 105]);
    await settle();
    native.last.chunk(null);
    expect(utf8.decode(await body), 'hi');
  });

  test('named instance routes to its own native client', () async {
    final client = TrustPinHttpClient(instance: TrustPin.instance('payments'));
    unawaited(client.send(http.Request('GET', url)));
    await settle();
    expect(native.last.args['instanceId'], 'payments');
  });

  test('a client sent to another isolate does not carry its session',
      () async {
    // Isolate.run(() => client.get(url)) copies the client. A copy that kept
    // the session would send with the other isolate's token and request-id
    // counter: two isolates on one session, colliding request ids.
    final client = TrustPinHttpClient();
    final copy = await Isolate.run(() => client);
    unawaited(client.send(http.Request('GET', url)));
    unawaited(copy.send(http.Request('GET', url)));
    unawaited(client.send(http.Request('GET', url)));
    await settle();
    final starts = native.calls.where((c) => c.method == 'start').toList();
    expect(starts, hasLength(3));
    final keys = {
      for (final c in starts)
        '${(c.arguments as Map)['sessionToken']}/${(c.arguments as Map)['requestId']}'
    };
    expect(keys, hasLength(3), reason: 'no (token, id) is started twice');
    expect(native.requests, hasLength(3));
  });

  test('"default" is never a named instance, so it cannot reach native',
      () async {
    // Both native SDKs refuse instance("default") (Kotlin: IllegalArgument,
    // Swift: invalidProjectConfig); Dart refuses it in every build mode, not
    // only under asserts.
    expect(() => TrustPin.instance('default'), throwsArgumentError);
    expect(() => TrustPin.instance(' default '), throwsArgumentError);
    expect(() => TrustPin.instance('  '), throwsArgumentError);

    unawaited(TrustPinHttpClient().send(http.Request('GET', url)));
    await settle();
    expect(native.last.args['instanceId'], isNull,
        reason: 'the shared instance is sent as no id');
  });

  test('streamed request is written with backpressure', () async {
    final client = TrustPinHttpClient.create();
    final request = http.StreamedRequest('PUT', url);
    final pending = client.send(request);
    request.sink.add([1, 2, 3]);
    unawaited(request.sink.close());
    await settle();
    expect(native.last.args['streamedBody'], isTrue);
    expect(native.last.args['body'], isNull);
    expect(native.last.writes.single, [1, 2, 3]);
    expect(native.last.finished, isTrue);
    native.last.respond();
    expect((await pending).statusCode, 200);
  });

  test('abortable cancels', () async {
    final client = TrustPinHttpClient();
    // Before the head.
    final trigger = Completer<void>();
    final pending = client.send(
      http.AbortableRequest('GET', url, abortTrigger: trigger.future),
    );
    await settle();
    trigger.complete();
    await expectLater(pending, throwsA(isA<http.RequestAbortedException>()));
    await settle();
    expect(native.methods, contains('cancel'));
    expect(native.last.cancelled, isTrue);

    // While the body streams.
    final trigger2 = Completer<void>();
    final pending2 = client.send(
      http.AbortableRequest('GET', url, abortTrigger: trigger2.future),
    );
    await settle();
    native.last.respond();
    final response = await pending2;
    final errors = <Object>[];
    final done = Completer<void>();
    response.stream.listen(null, onError: errors.add, onDone: done.complete);
    await settle();
    native.last.chunk([1]);
    await settle();
    trigger2.complete();
    await done.future;
    expect(errors.single, isA<http.RequestAbortedException>());
    expect(native.last.cancelled, isTrue);
  });

  test('cancelling the response subscription cancels native', () async {
    final client = TrustPinHttpClient();
    final pending = client.send(http.Request('GET', url));
    await settle();
    native.last.respond();
    final sub = (await pending).stream.listen(null);
    await settle();
    await sub.cancel();
    await settle();
    expect(native.last.cancelled, isTrue);
  });

  test('close cancels own requests only', () async {
    final mine = TrustPinHttpClient();
    final other = TrustPinHttpClient();
    final minePending = mine.send(http.Request('GET', url));
    await settle();
    final mineRequest = native.last;
    final otherPending = other.send(http.Request('GET', url));
    await settle();
    final otherRequest = native.last;

    mine.close();
    await expectLater(
        minePending, throwsA(isA<http.RequestAbortedException>()));
    await settle();
    expect(mineRequest.cancelled, isTrue);
    expect(otherRequest.cancelled, isFalse);

    otherRequest.respond();
    expect((await otherPending).statusCode, 200);
    await expectLater(
      mine.send(http.Request('GET', url)),
      throwsA(isA<http.ClientException>()),
    );
  });

  test('error mapping table', () async {
    const trustPinCodes = [
      'PINS_MISMATCH',
      'ALL_PINS_EXPIRED',
      'DOMAIN_NOT_REGISTERED',
      'PLATFORM_TRUST_FAILED',
      'HANDSHAKE_REJECTED',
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
      'INSECURE_REDIRECT',
    ];
    final client = TrustPinHttpClient();
    Future<Object> failure(String code) async {
      final pending = client.send(http.Request('GET', url));
      await settle();
      native.last.fail(code);
      try {
        await pending;
      } catch (e) {
        return e;
      }
      fail('$code yielded a response');
    }

    for (final code in trustPinCodes) {
      expect(
        await failure(code),
        isA<TrustPinException>().having((e) => e.code, 'code', code),
        reason: code,
      );
    }
    expect(
      await failure('REDIRECT_LIMIT'),
      isA<http.ClientException>()
          .having((e) => e.message, 'message', 'Redirect limit exceeded')
          .having((e) => e.uri, 'uri', url),
    );
    for (final code in [
      'BODY_NOT_REPLAYABLE',
      'CONNECTION_FAILED',
      'SOMETHING_NEW'
    ]) {
      final error = await failure(code);
      expect(error, isA<http.ClientException>(), reason: code);
      expect(error, isNot(isA<http.RequestAbortedException>()), reason: code);
    }
    expect(await failure('CANCELLED'), isA<http.RequestAbortedException>());

    // Refused at start (client creation).
    native.startError = 'UNSUPPORTED_DEVICE';
    await expectLater(
      client.send(http.Request('GET', url)),
      throwsA(isA<TrustPinException>()
          .having((e) => e.code, 'code', 'UNSUPPORTED_DEVICE')),
    );
  });

  test('isRedirect follows dart:io for a 3xx that was not followed', () async {
    final client = TrustPinHttpClient();
    final request = http.Request('GET', url)..followRedirects = false;
    final pending = client.send(request);
    await settle();
    expect(native.last.args['followRedirects'], isFalse);
    native.last.respond(status: 302, headers: ['Location', '/next']);
    final response = await pending;
    expect(response.statusCode, 302);
    expect(response.isRedirect, isTrue);
  });

  test('a streamed body of known length declares it', () async {
    final client = TrustPinHttpClient();
    final request = http.MultipartRequest('POST', url)
      ..files.add(http.MultipartFile.fromString('file1', 'Hello World'));
    final pending = client.send(request);
    await settle();
    final headers = (native.last.args['headers']! as List).cast<String>();
    final index =
        headers.indexWhere((h) => h.toLowerCase() == 'content-length');
    expect(index, isNonNegative);
    expect(headers[index + 1], '${request.contentLength}');
    expect(native.last.args['streamedBody'], isTrue);
    native.last.respond();
    await pending;

    // Unknown length: no header, the native client sends it chunked.
    final streamed = http.StreamedRequest('POST', url);
    unawaited(client.send(streamed));
    unawaited(streamed.sink.close());
    await settle();
    expect(
      (native.last.args['headers']! as List)
          .cast<String>()
          .map((h) => h.toLowerCase()),
      isNot(contains('content-length')),
    );
  });

  test('a response dropped unread is cancelled once collected, client open',
      () async {
    final client = TrustPinHttpClient();
    Future<WeakReference<Object>> sendAndDrop() async {
      final pending = client.send(http.Request('GET', url));
      await settle();
      native.last.respond();
      return WeakReference(await pending);
    }

    final dropped = await sendAndDrop();
    final request = native.last;
    await collectGarbageUntil(() => request.cancelled);
    expect(dropped.target, isNull, reason: 'the response was collected');
    expect(request.cancelled, isTrue,
        reason: 'the live client does not keep the exchange alive');
    client.close();
  });

  test('a response being read is never cancelled by collection', () async {
    final client = TrustPinHttpClient();
    final pending = client.send(http.Request('GET', url));
    await settle();
    native.last.respond();
    final request = native.last;
    final chunks = <List<int>>[];
    final done = Completer<void>();
    // Only the subscription holds the response from here on.
    final sub = (await pending)
        .stream
        .listen(chunks.add, onDone: done.complete);
    await settle();
    request.chunk([1]);
    await settle();
    sub.pause();
    var rounds = 0;
    await collectGarbageUntil(() => ++rounds > 20);
    expect(request.cancelled, isFalse, reason: 'paused, still held');
    sub.resume();
    await settle();
    request.chunk([2]);
    await settle();
    await collectGarbageUntil(() => ++rounds > 40);
    expect(request.cancelled, isFalse, reason: 'a read in flight');
    request.chunk(null);
    await done.future;
    expect(chunks, [
      [1],
      [2]
    ]);
    expect(request.cancelled, isFalse);
    client.close();
  });
}
