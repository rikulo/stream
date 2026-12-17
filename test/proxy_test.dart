//Copyright (C) 2026 Potix Corporation. All Rights Reserved.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' show ClientException;
import 'package:test/test.dart';
import 'package:stream/stream.dart';
import 'package:stream/proxy.dart';

void main() {
  group('proxyRequest', () {
    late HttpServer upstream;
    late StreamServer proxy;
    late int port;
    late void Function(HttpRequest request) onUpstream;
    late Completer<Object> serverError; //what reaches [StreamServer.onError]
    late Completer<String> handled; //how proxyRequest ended for /tracked
    final client = HttpClient();

    //Proxies [target], or sends a 404 if [check] throws [_Rejected]
    Future checked(HttpConnect c, String target,
        FutureOr<void> check(int code, Map<String, String> headers)) async {
      try {
        await proxyRequest(c, target, onUpstreamResponse: check);
      } on _Rejected catch (ex) {
        c.response
          ..statusCode = 404
          ..write('{"code":${ex.code}}');
      }
    }

    setUp(() async {
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((request) => onUpstream(request));
      final target = 'http://127.0.0.1:${upstream.port}/file';

      serverError = Completer();
      handled = Completer();
      proxy = StreamServer(homeDir: Directory.systemTemp.path)
        ..onError((connect, error, st) {
          if (!serverError.isCompleted) serverError.complete(error);
        })
        ..map('/plain', (HttpConnect c) => proxyRequest(c, target))
        ..map('/tracked', (HttpConnect c) async {
          try {
            await proxyRequest(c, target);
            handled.complete('ok');
          } catch (ex) {
            handled.complete('threw $ex');
            rethrow;
          }
        })
        ..map('/filtered', (HttpConnect c) => proxyRequest(c, target,
            forwardHeader: (name) => name == 'range'))
        ..map('/retry', (HttpConnect c) => proxyRequest(c, target,
            shallRetry: (ex, st) => true))
        ..map('/checked', (HttpConnect c) => checked(c, target, (code, _) {
          if (code != 200) throw _Rejected(code);
        }))
        ..map('/checked-async', (HttpConnect c) => checked(c, target,
            (code, _) async {
          await Future<void>.delayed(Duration.zero);
          if (code != 200) throw _Rejected(code);
        }))
        ..map('/idle', (HttpConnect c) async {
          try {
            await proxyRequest(c, target,
                idleTimeout: const Duration(seconds: 1));
          } on TimeoutException {
            c.response.statusCode = 504;
          }
        });
      port = (await proxy.start(
          address: InternetAddress.loopbackIPv4, port: 0)).port;
    });

    tearDown(() async {
      await proxy.stop();
      await upstream.close(force: true);
    });

    tearDownAll(() => client.close(force: true));

    //with Content-Length (see the chunked test for one without)
    void respond(HttpResponse response, String body, [int status = 200]) {
      response
        ..statusCode = status
        ..contentLength = body.length
        ..write(body)
        ..close();
    }

    Future<HttpClientResponse> get(String path,
        [Map<String, String> headers = const {}]) async {
      final request = await client.get('127.0.0.1', port, path);
      headers.forEach(request.headers.set);
      return request.close();
    }

    const credentials = {
      'authorization': 'Bearer secret',
      'cookie': 'sid=secret',
      'range': 'bytes=0-1',
    };

    void recordHeaders(Map<String, String?> seen) {
      onUpstream = (request) {
        for (final name in credentials.keys)
          seen[name] = request.headers.value(name);
        respond(request.response, 'ok');
      };
    }

    test('forwards all request headers by default', () async {
      final seen = <String, String?>{};
      recordHeaders(seen);

      final resp = await get('/plain', credentials);
      expect(await utf8.decodeStream(resp), 'ok');
      expect(seen, credentials);
    });

    test('forwardHeader drops the headers it rejects', () async {
      final seen = <String, String?>{};
      recordHeaders(seen);

      final resp = await get('/filtered', credentials);
      expect(await utf8.decodeStream(resp), 'ok');
      expect(seen, {'authorization': null, 'cookie': null,
          'range': 'bytes=0-1'});
    });

    test('never forwards hop-by-hop request headers', () async {
      final seen = <String, String?>{};
      onUpstream = (request) {
        for (final name in const ['te', 'trailer', 'proxy-connection',
            'x-hop', 'x-end'])
          seen[name] = request.headers.value(name);
        respond(request.response, 'ok');
      };

      final resp = await get('/plain', {'te': 'trailers',
          'trailer': 'x-sum', 'proxy-connection': 'keep-alive',
          'connection': 'X-Hop', 'x-hop': '1', 'x-end': '1'});
      expect(await utf8.decodeStream(resp), 'ok');
      expect(seen, {'te': null, 'trailer': null, 'proxy-connection': null,
          'x-hop': null, 'x-end': '1'});
    });

    test('never copies hop-by-hop response headers', () async {
      onUpstream = (request) {
        request.response.headers
          ..set('keep-alive', 'timeout=5')
          ..set('connection', 'x-hop')
          ..set('x-hop', '1')
          ..set('x-end', '1');
        respond(request.response, 'ok');
      };

      final resp = await get('/plain');
      expect(await utf8.decodeStream(resp), 'ok');
      expect([for (final name in const ['keep-alive', 'x-hop', 'x-end'])
          resp.headers.value(name)], [null, null, '1']);
    });

    test('a chunked upstream response is re-framed', () async {
      onUpstream = (request) {
        request.response
          ..write('ok') //no Content-Length => chunked
          ..close();
      };

      final resp = await get('/plain');
      expect(await utf8.decodeStream(resp), 'ok');
    });

    test('a gzipped upstream response is sent decoded', () async {
      final text = 'hello ' * 100,
        zipped = gzip.encode(utf8.encode(text));
      expect(zipped.length, lessThan(text.length)); //else the old bug hides
      onUpstream = (request) {
        request.response
          ..headers.set('content-encoding', 'gzip')
          ..contentLength = zipped.length
          ..add(zipped)
          ..close();
      };

      final resp = await get('/plain');
      expect(resp.headers.value('content-encoding'), isNull);
      expect(resp.headers.value('warning'), contains('GZIP decoded'));
      expect(await utf8.decodeStream(resp), text);
    });

    test('shallRetry: a retry is sent', () async {
      var attempts = 0;
      onUpstream = (request) async {
        if (++attempts == 1) { //drop the first connection
          final socket = await request.response.detachSocket(writeHeaders: false);
          socket.destroy();
        } else {
          respond(request.response, 'ok');
        }
      };

      final resp = await get('/retry');
      expect(await utf8.decodeStream(resp), 'ok');
      expect(attempts, 2);
    });

    for (final path in const ['/checked', '/checked-async']) {
      test('onUpstreamResponse can replace the upstream response: $path', () async {
        onUpstream = (request) {
          request.response.headers.set('x-upstream', 'leaked');
          respond(request.response, '<Error>NoSuchKey</Error>', 404);
        };

        final resp = await get(path);
        expect(resp.statusCode, 404);
        expect(resp.headers.value('x-upstream'), isNull);
        expect(await utf8.decodeStream(resp), '{"code":404}');
      });

      test('onUpstreamResponse lets a success through: $path', () async {
        onUpstream = (request) => respond(request.response, 'ok');

        final resp = await get(path);
        expect(resp.statusCode, 200);
        expect(await utf8.decodeStream(resp), 'ok');
      });
    }

    test('reads the upstream no faster than the client takes it', () async {
      const chunk = 64 * 1024, nChunks = 1024; //64 MB
      var pulled = 0;
      onUpstream = (request) {
        final response = request.response..contentLength = chunk * nChunks;
        response.addStream(() async* {
          for (var i = 0; i < nChunks; ++i) {
            pulled += chunk;
            yield List<int>.filled(chunk, 0x61);
          }
        }()).then((_) => response.close());
      };

      final resp = await get('/plain');
      expect(resp.statusCode, 200);
      var received = 0;
      final sub = resp.listen((data) => received += data.length)..pause(),
        done = sub.asFuture<void>();
      await Future<void>.delayed(const Duration(seconds: 2)); //the client takes nothing
      expect(pulled, lessThan(chunk * nChunks ~/ 2), reason: 'pulled $pulled');

      sub.resume();
      await done;
      expect(received, chunk * nChunks);
    });

    test('stops reading the upstream once the client goes away', () async {
      const chunk = 64 * 1024, nChunks = 1024; //64 MB
      var pulled = 0;
      final upstreamDone = Completer<void>();
      onUpstream = (request) {
        final response = request.response..contentLength = chunk * nChunks;
        response.addStream(() async* {
          for (var i = 0; i < nChunks; ++i) {
            pulled += chunk;
            yield List<int>.filled(chunk, 0x61);
          }
        }()).catchError((_) => response).whenComplete(upstreamDone.complete);
      };

      final resp = await get('/plain');
      expect(resp.statusCode, 200);
      final sub = resp.listen(null)..pause();
      await Future<void>.delayed(const Duration(seconds: 1));
      await sub.cancel(); //the client goes away
      await upstreamDone.future.timeout(const Duration(seconds: 5));
      expect(pulled, lessThan(chunk * nChunks), reason: 'pulled $pulled');
    });

    test('idleTimeout: the upstream never responds', () async {
      onUpstream = (_) {}; //never respond

      final resp = await get('/idle');
      expect(resp.statusCode, 504);
      await resp.drain<void>();
    });

    test('idleTimeout: the upstream stalls within the body', () async {
      onUpstream = (request) async {
        request.response.add(List.filled(100000, 0x61)); //chunked
        await request.response.flush(); //then stall
      };

      final resp = await get('/idle');
      expect(resp.statusCode, 200);
      await expectLater(resp.drain<void>(), throwsA(isA<HttpException>()));
      expect(await serverError.future.timeout(const Duration(seconds: 5)),
          isA<HttpException>());
    });

    const chunk = 64 * 1024, nChunks = 1024; //64 MB

    //64 MB; or, if [dropAt], its first [dropAt] chunks, then the connection drops
    void serveBig({bool chunked = false, int? dropAt}) {
      Stream<List<int>> body(int n) async* {
        for (var i = 0; i < n; ++i)
          yield List<int>.filled(chunk, 0x61);
      }

      onUpstream = (request) async {
        try {
          if (dropAt == null) {
            final response = request.response;
            if (!chunked) response.contentLength = chunk * nChunks;
            await response.addStream(body(nChunks));
            await response.close();
            return;
          }

          final socket = await request.response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 200 OK\r\n');
          if (chunked) {
            socket.write('Transfer-Encoding: chunked\r\n\r\n');
            await socket.addStream(body(dropAt).map((data) => [
                ...'${data.length.toRadixString(16)}\r\n'.codeUnits, ...data, 13, 10]));
          } else {
            socket.write('Content-Length: ${chunk * nChunks}\r\n\r\n');
            await socket.addStream(body(dropAt));
          }
          await socket.flush();
          socket.destroy();
        } catch (_) { //the proxy went away
        }
      };
    }

    test('idleTimeout: not while the client takes nothing', () async {
      serveBig();

      final resp = await get('/idle');
      var received = 0;
      final sub = resp.listen((data) => received += data.length)..pause(),
        done = sub.asFuture<void>();
      await Future<void>.delayed(const Duration(seconds: 3)); //3x idleTimeout
      sub.resume();
      await done;
      expect(received, chunk * nChunks);
      expect(serverError.isCompleted, isFalse);
    });

    for (final chunked in const [false, true])
      test('the upstream drops within the body: an error, never a short response'
          '${chunked ? ' (chunked)': ''}', () async {
        serveBig(chunked: chunked, dropAt: 8);

        final resp = await get('/tracked');
        expect(resp.statusCode, 200);
        await expectLater(resp.drain<void>(), throwsA(isA<HttpException>()));
        expect(await handled.future.timeout(const Duration(seconds: 5)), 'ok');
        expect(await serverError.future.timeout(const Duration(seconds: 5)),
            isA<ClientException>());
      });

    test('the upstream drops within the body while the client takes nothing', () async {
      serveBig(dropAt: nChunks ~/ 2); //more than the buffers hold

      final resp = await get('/tracked');
      final sub = resp.listen(null)..pause(),
        done = sub.asFuture<void>();
      await Future<void>.delayed(const Duration(seconds: 2));
      sub.resume();
      await expectLater(done, throwsA(isA<HttpException>()));
      expect(await handled.future.timeout(const Duration(seconds: 5)), 'ok');
    });

    test('the client goes away before the upstream responds', () async {
      var pulled = 0;
      final respond = Completer<void>();
      onUpstream = (request) async {
        await respond.future;
        final response = request.response..contentLength = chunk * nChunks;
        try {
          await response.addStream(() async* {
            for (var i = 0; i < nChunks; ++i) {
              ++pulled;
              yield List<int>.filled(chunk, 0x61);
            }
          }());
          await response.close();
        } catch (_) { //the proxy went away
        }
      };

      final socket = await Socket.connect('127.0.0.1', port);
      socket.write('GET /tracked HTTP/1.1\r\nHost: x\r\n\r\n');
      await socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      socket.destroy(); //gone before any response
      await Future<void>.delayed(const Duration(milliseconds: 300));
      respond.complete();

      expect(await handled.future.timeout(const Duration(seconds: 10)), 'ok');
      expect(pulled, lessThan(nChunks));
    });
  });

  //The upstream answers raw bytes: an [HttpServer] adds `content-length: 0`
  //to an empty reply, which would hide the framing
  group('proxyRequest: a reply that has no body', () {
    late ServerSocket upstream;
    late StreamServer proxy;
    late int port;
    late String reply;

    setUp(() async {
      upstream = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((socket) {
        socket.listen((_) => socket //one request per connection: a new client each
          ..write(reply)
          ..close(), onError: (_) {});
      });
      final target = 'http://127.0.0.1:${upstream.port}/file';
      proxy = StreamServer(homeDir: Directory.systemTemp.path)
        ..map('/plain', (HttpConnect c) => proxyRequest(c, target));
      port = (await proxy.start(
          address: InternetAddress.loopbackIPv4, port: 0)).port;
    });

    tearDown(() async {
      await proxy.stop();
      await upstream.close();
    });

    for (final (status, text) in const [
        (304, 'HTTP/1.1 304 Not Modified\r\nETag: "a"\r\n\r\n'), //as S3's: no Content-Length
        (204, 'HTTP/1.1 204 No Content\r\n\r\n')])
      test('$status: no chunked framing, nothing after the headers', () async {
        reply = text;

        //two requests on one connection: a stray byte would start the second reply
        final socket = await Socket.connect('127.0.0.1', port);
        final received = StringBuffer();
        final sub = socket.listen((data) => received.write(latin1.decode(data)));
        for (var i = 1; i <= 2; ++i) {
          socket.write('GET /plain HTTP/1.1\r\nHost: x\r\n\r\n');
          await socket.flush();
          for (var j = 0; j < 50 && '\r\n\r\n'.allMatches('$received').length < i; ++j)
            await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await Future<void>.delayed(const Duration(milliseconds: 300)); //any stray byte
        await sub.cancel();
        socket.destroy();

        final replies = '$received'.split('\r\n\r\n');
        expect(replies, hasLength(3), reason: '$received');
        expect(replies.last, '');
        for (final head in replies.take(2)) {
          expect(head, startsWith('HTTP/1.1 $status '));
          expect(head.toLowerCase(), isNot(contains('transfer-encoding')));
        }
      });
  });

  group('copyToSink', () {
    test('copies all events from stream to sink', () async {
      final src = Stream.fromIterable([1, 2, 3]);
      final sink = _RecordingSink<int>();

      await copyToSink(src, sink);

      expect(sink.events, [1, 2, 3]);
      expect(sink.closed, isTrue);
    });

    test('completes immediately for an empty stream', () async {
      final src = Stream<int>.empty();
      final sink = _RecordingSink<int>();

      await copyToSink(src, sink);

      expect(sink.events, isEmpty);
      expect(sink.closed, isTrue);
    });

    test('closeSink: false leaves sink open', () async {
      final src = Stream.fromIterable([1, 2]);
      final sink = _RecordingSink<int>();

      await copyToSink(src, sink, closeSink: false);

      expect(sink.events, [1, 2]);
      expect(sink.closed, isFalse);
    });

    test('forwards errors to sink and completes successfully', () async {
      final ctrl = StreamController<int>();
      final sink = _RecordingSink<int>();

      final done = copyToSink(ctrl.stream, sink);

      ctrl.add(1);
      ctrl.addError('boom', StackTrace.current);
      // cancelOnError=true (default) → subscription cancels after error,
      // so the stream is effectively done at this point.

      await done; // must not throw
      expect(sink.events, [1]);
      expect(sink.errors.length, 1);
      expect(sink.errors.first, 'boom');
      expect(sink.closed, isTrue);

      await ctrl.close();
    });

    test('cancelOnError: false keeps reading after an error', () async {
      final ctrl = StreamController<int>();
      final sink = _RecordingSink<int>();

      final done = copyToSink(ctrl.stream, sink, cancelOnError: false);

      ctrl.add(1);
      ctrl.addError('boom1');
      ctrl.add(2);
      ctrl.addError('boom2');
      ctrl.add(3);
      await ctrl.close();

      await done;
      expect(sink.events, [1, 2, 3]);
      expect(sink.errors, ['boom1', 'boom2']);
      expect(sink.closed, isTrue);
    });

    test('copyTo intercepts events instead of forwarding to sink', () async {
      final src = Stream.fromIterable([1, 2, 3]);
      final sink = _RecordingSink<int>();
      final intercepted = <int>[];

      await copyToSink<int>(src, sink, copyTo: (event, _) {
        intercepted.add(event);
      });

      expect(intercepted, [1, 2, 3]);
      // copyTo replaces sink.add — the recording sink never sees data events.
      expect(sink.events, isEmpty);
      expect(sink.closed, isTrue);
    });

    test('copyTo can request early close via its callback', () async {
      final ctrl = StreamController<int>();
      final sink = _RecordingSink<int>();
      final intercepted = <int>[];

      final done = copyToSink<int>(ctrl.stream, sink, copyTo: (event, close) {
        intercepted.add(event);
        if (event == 2) close();
      });

      ctrl.add(1);
      ctrl.add(2);
      // Once close() runs, the completer completes and sink is closed.
      await done;
      expect(intercepted, contains(1));
      expect(intercepted, contains(2));
      expect(sink.closed, isTrue);

      // Cleanup any remaining items.
      await ctrl.close();
    });
  });
}

class _Rejected implements Exception {
  final int code;
  _Rejected(this.code);
}

class _RecordingSink<T> implements EventSink<T> {
  final List<T> events = [];
  final List<Object> errors = [];
  bool closed = false;

  @override
  void add(T event) {
    events.add(event);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    errors.add(error);
  }

  @override
  void close() {
    closed = true;
  }
}
