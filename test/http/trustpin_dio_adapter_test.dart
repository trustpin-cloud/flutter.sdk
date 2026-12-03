import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

import 'fake_transport.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeTransport native;
  late TrustPinDioAdapter adapter;

  setUp(() {
    native = FakeTransport();
    adapter = TrustPinDioAdapter();
  });
  tearDown(() {
    adapter.close(force: true);
    native.dispose();
  });

  RequestOptions options({
    String method = 'GET',
    Duration? connectTimeout,
    Duration? sendTimeout,
    Duration? receiveTimeout,
    Map<String, dynamic>? headers,
  }) =>
      RequestOptions(
        path: 'https://example.com/api?x=1',
        method: method,
        connectTimeout: connectTimeout,
        sendTimeout: sendTimeout,
        receiveTimeout: receiveTimeout,
        headers: headers,
      );

  TypeMatcher<DioException> dioError(DioExceptionType type) =>
      isA<DioException>().having((e) => e.type, 'type', type);

  test('fetch returns the native response', () async {
    final pending = adapter.fetch(
      options(headers: {
        'X-List': ['a', 'b'],
        'X-One': 1
      }),
      null,
      null,
    );
    await settle();
    expect(native.last.args['headers'],
        containsAllInOrder(['X-List', 'a', 'X-List', 'b']));
    expect(native.last.args['headers'], containsAllInOrder(['X-One', '1']));
    native.last.respond(headers: ['Set-Cookie', 'a=1', 'Set-Cookie', 'b=2']);
    final body = await pending;
    expect(body.statusCode, 200);
    expect(body.headers['set-cookie'], ['a=1', 'b=2']);
    final bytes = body.stream.expand((c) => c).toList();
    await settle();
    native.last.chunk([7]);
    await settle();
    native.last.chunk(null);
    expect(await bytes, [7]);
  });

  test('an adapter sent to another isolate does not carry its session',
      () async {
    final sent = await Isolate.run(() => adapter);
    adapter.fetch(options(), null, null).ignore();
    sent.fetch(options(), null, null).ignore();
    await settle();
    final keys = {
      for (final c in native.calls.where((c) => c.method == 'start'))
        '${(c.arguments as Map)['sessionToken']}/${(c.arguments as Map)['requestId']}'
    };
    expect(keys, hasLength(2), reason: 'no (token, id) is started twice');
    sent.close(force: true);
  });

  test('connectTimeout', () async {
    final pending = adapter.fetch(
      options(connectTimeout: const Duration(milliseconds: 50)),
      null,
      null,
    );
    await expectLater(
        pending, throwsA(dioError(DioExceptionType.connectionTimeout)));
    await settle();
    expect(native.last.cancelled, isTrue);
  });

  test('receiveTimeout', () async {
    final pending = adapter.fetch(
      options(receiveTimeout: const Duration(milliseconds: 80)),
      null,
      null,
    );
    await settle();
    native.last.respond();
    final body = await pending;
    final errors = <Object>[];
    final done = Completer<void>();
    body.stream.listen(null, onError: errors.add, onDone: done.complete);
    await settle();
    native.last.chunk([1]); // in time
    await done.future; // the next chunk never comes
    expect(errors.single, dioError(DioExceptionType.receiveTimeout));
    expect(native.last.cancelled, isTrue);
  });

  test('sendTimeout', () async {
    native.holdWrites = true;
    final pending = adapter.fetch(
      options(method: 'POST', sendTimeout: const Duration(milliseconds: 50)),
      Stream.fromIterable([Uint8List(4 * 1024 * 1024), Uint8List(1)]),
      null,
    );
    await expectLater(pending, throwsA(dioError(DioExceptionType.sendTimeout)));
    await settle();
    expect(native.last.args['streamedBody'], isTrue);
    expect(native.last.cancelled, isTrue);
  });

  test('cancelFuture', () async {
    final cancel = Completer<void>();
    final pending = adapter.fetch(options(), null, cancel.future);
    await settle();
    cancel.complete();
    await expectLater(pending, throwsA(dioError(DioExceptionType.cancel)));
    await settle();
    expect(native.last.cancelled, isTrue);
  });

  test('redirect records', () async {
    final pending = adapter.fetch(options(), null, null);
    await settle();
    expect(native.last.args['followRedirects'], isTrue);
    expect(native.last.args['maxRedirects'], 5);
    native.last.respond(
      url: 'https://other.example.com/final',
      redirects: [
        {'status': 301, 'method': 'GET', 'url': 'https://example.com/moved'},
        {
          'status': 303,
          'method': 'GET',
          'url': 'https://other.example.com/final'
        },
      ],
    );
    final body = await pending;
    expect(body.isRedirect, isTrue);
    expect(
        body.redirects!
            .map((r) => [r.statusCode, r.method, r.location.toString()]),
        [
          [301, 'GET', 'https://example.com/moved'],
          [303, 'GET', 'https://other.example.com/final'],
        ]);
  });

  test('badCertificate for verdict codes', () async {
    for (final code in [
      'PINS_MISMATCH',
      'ALL_PINS_EXPIRED',
      'DOMAIN_NOT_REGISTERED',
      'PLATFORM_TRUST_FAILED',
      'HANDSHAKE_REJECTED',
    ]) {
      final pending = adapter.fetch(options(), null, null);
      await settle();
      native.last.fail(code);
      await expectLater(
        pending,
        throwsA(dioError(DioExceptionType.badCertificate).having(
            (e) => e.error,
            'error',
            isA<TrustPinException>().having((t) => t.code, 'code', code))),
        reason: code,
      );
    }
    final other = <String, Matcher>{
      'INSECURE_REDIRECT': dioError(DioExceptionType.connectionError)
          .having((e) => e.error, 'error', isA<TrustPinException>()),
      'FETCH_CERTIFICATE_TIMEOUT': dioError(DioExceptionType.connectionError)
          .having((e) => e.error, 'error', isA<TrustPinException>()),
      'REDIRECT_LIMIT': dioError(DioExceptionType.badResponse),
      'BODY_NOT_REPLAYABLE': dioError(DioExceptionType.connectionError),
      'CONNECTION_FAILED': dioError(DioExceptionType.connectionError),
      'CANCELLED': dioError(DioExceptionType.cancel),
    };
    for (final entry in other.entries) {
      final pending = adapter.fetch(options(), null, null);
      await settle();
      native.last.fail(entry.key);
      await expectLater(pending, throwsA(entry.value), reason: entry.key);
    }
  });

  test('inline under 4 MiB', () async {
    final exactly = adapter.fetch(
      options(method: 'POST'),
      Stream.fromIterable([Uint8List(3 * 1024 * 1024), Uint8List(1024 * 1024)]),
      null,
    );
    await settle();
    expect(native.last.args['streamedBody'], isFalse);
    expect((native.last.args['body']! as Uint8List).length, 4 * 1024 * 1024);
    expect(native.last.writes, isEmpty);
    native.last.respond();
    await exactly;

    final over = adapter.fetch(
      options(method: 'POST'),
      Stream.fromIterable([Uint8List(4 * 1024 * 1024), Uint8List(10)]),
      null,
    );
    await settle();
    expect(native.last.args['streamedBody'], isTrue);
    expect(native.last.args['body'], isNull);
    await settle();
    final written = native.last.writes.fold<int>(0, (n, w) => n + w.length);
    expect(written, 4 * 1024 * 1024 + 10);
    expect(native.last.writes.every((w) => w.length <= 64 * 1024), isTrue);
    expect(native.last.finished, isTrue);
    native.last.respond();
    await over;
  });

  test('close(force) cancels in-flight requests', () async {
    final pending = adapter.fetch(options(), null, null);
    await settle();
    adapter.close(force: true);
    await expectLater(pending, throwsA(dioError(DioExceptionType.cancel)));
    expect(native.last.cancelled, isTrue);
  });

  test('a response dropped unread is cancelled once collected, adapter open',
      () async {
    Future<WeakReference<Object>> fetchAndDrop() async {
      final pending = adapter.fetch(options(), null, null);
      await settle();
      native.last.respond();
      return WeakReference(await pending);
    }

    final dropped = await fetchAndDrop();
    final request = native.last;
    await collectGarbageUntil(() => request.cancelled);
    expect(dropped.target, isNull, reason: 'the response was collected');
    expect(request.cancelled, isTrue,
        reason: 'the live adapter does not keep the exchange alive');
  });
}
