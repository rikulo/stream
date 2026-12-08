//Copyright (C) 2018 Potix Corporation. All Rights Reserved.
//History: Thu Mar  8 12:52:15 CST 2018
// Author: tomyeh
library stream_proxy;

import "dart:async";
import "dart:io";
import "dart:convert";

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import "package:logging/logging.dart" show Logger;
import 'package:rikulo_commons/util.dart';

import "stream.dart";

final _logger = Logger('stream.proxy');

/// Proxies the request of [url] to [connect].
///
/// Example:
///
///     Future proxyFoo(HttpConnect connect)
///     => proxy(connect, getTargetUrl(connect));
///
/// * [url] must be a [String] or [Uri].
/// * [proxyName] is used in headers to identify this proxy. It should be a valid
/// HTTP token or a hostname. It defaults to null -- no `via` header will be added.
/// * [shallRetry] a callback to decide whether to retry when
/// [proxyRequest] receives an exception.
/// Ignored if omitted.
/// * [forwardHeader] if specified, a request header is forwarded to the
/// upstream only if it returns true for the header's [name] (in lower case).
/// If omitted, all request headers are forwarded, including credentials
/// such as `authorization` and `cookie`.
/// Hop-by-hop headers, such as `connection` and `transfer-encoding`, are
/// never forwarded, in either direction (RFC 9110 §7.6.1).
/// * [onUpstreamResponse] if specified, it'll be called as soon as the
/// upstream responds, before anything is copied to [connect]'s response.
/// It can throw to send its own response instead (e.g., an error): then
/// nothing of the upstream's response is copied, and [proxyRequest] rethrows
/// it after closing the upstream connection.
/// * [onResponseHeaders] if specified, it'll be called after the upstream
/// response headers have been merged into [connect]'s response and before the
/// body is sent. The given [HttpHeaders] is the (still mutable) response
/// headers, so the caller can inspect what the upstream returned and adjust it
/// -- e.g., apply a default header only when the upstream didn't provide one.
/// * [idleTimeout] if specified, the longest the upstream may stay silent:
/// before it responds, and between two chunks of its body.
/// Before it responds, a [TimeoutException] is thrown (or passed to
/// [shallRetry]). Within the body, the copying stops, so the client gets
/// a truncated response.
/// * [log] If specified, it'll be called if there is an ignorable error,
/// e.g., header's value containing invalid characters
Future proxyRequest(HttpConnect connect, Object url, {String? proxyName,
      FutureOr<bool> shallRetry(Object ex, StackTrace st)?,
      bool forwardHeader(String name)?,
      void onUpstreamResponse(int statusCode, Map<String, String> headers)?,
      void onResponseHeaders(int statusCode, HttpHeaders headers)?,
      Duration? idleTimeout,
      void log(String errmsg)?}) async {
  //COPRYRIGHT NOTICE:
  //The code is ported from [shelf_proxy](https://github.com/dart-lang/shelf_proxy)

  Uri uri;
  if (url is String) {
    uri = Uri.parse(url);
  } else if (url is Uri) {
    uri = url;
  } else {
    throw ArgumentError.value(url, 'url', 'url must be a String or Uri.');
  }

  final client = http.Client(),
    serverRequest = connect.request,
    serverResponse = connect.response;
  try {
    http.StreamedResponse clientResponse;

    for (List<int>? requestBody;;) {
      try {
        final clientRequest = http.StreamedRequest(serverRequest.method, uri);
        clientRequest.followRedirects = false;
        serverRequest.headers.forEach((name, values) {
          if (_hopByHopHeaders.contains(name)
          || (forwardHeader != null && !forwardHeader(name))) return;

          for (final value in values)
            if (Rsp.isHeaderValueValid(value))
              _addHeader(clientRequest.headers, name, value);
            else
              (log ?? _logger.warning)('Ignored: invalid request header value: $name=${json.encode(value)}');
        });
        clientRequest.headers['Host'] = uri.authority;

        // Add a Via header. See
        // http://www.w3.org/Protocols/rfc2616/rfc2616-sec14.html#sec14.45
        _addHeader(clientRequest.headers, 'via',
            '${serverRequest.protocolVersion} ${proxyName??"Stream"}');

        if (requestBody == null) { //first time
          _CopyTo<List<int>>? copyTo;
          if (shallRetry != null) {
            final body = requestBody = <int>[];
            copyTo = (List<int> event, void close()) {
              body.addAll(event);
              clientRequest.sink.add(event);
            };
          }

          await copyToSink(serverRequest, clientRequest.sink,
              copyTo: copyTo, closeSink: true);
        } else { //retries
          clientRequest.sink.add(requestBody);
          unawaited(clientRequest.sink.close()); //done only after [client.send] reads it
        }

        final sending = client.send(clientRequest);
        clientResponse = await (idleTimeout == null ? sending:
            sending.timeout(idleTimeout)); //[client.close] closes the socket
        break; //done

      } catch (ex, st) {
        if (shallRetry == null || (await shallRetry(ex, st)) != true)
          rethrow;
        //retry
      }
    }

    onUpstreamResponse?.call(clientResponse.statusCode, clientResponse.headers);

    final code = serverResponse.statusCode = clientResponse.statusCode;

    // If the original response was gzipped, it will be decoded by [client]
    // and we'll have no way of knowing its actual content-length.
    final gzipped = clientResponse.headers['content-encoding'] == 'gzip';

    // Skip, rather than add then removeAll: removeAll drops only the entry,
    // while dart:io still frames the body by the chunked flag and length
    // that adding them set.
    clientResponse.headers.forEach((name, value) {
      final lname = name.toLowerCase();
      if (_hopByHopHeaders.contains(lname)
      || (gzipped && (lname == HttpHeaders.contentEncodingHeader
          || lname == HttpHeaders.contentLengthHeader)))
        return; //skip

      if (!Rsp.isHeaderValueValid(value)) {
        var fixed = false;
        if (name.toLowerCase() == 'content-disposition') {
          value = value.replaceAllMapped(
              RegExp(r'name="([^"]+)"'),
              (m) => 'name="${Uri.encodeComponent(m[1]!)}"');
          fixed = Rsp.isHeaderValueValid(value);
        }

        if (!fixed) {
          (log ?? _logger.warning)('Ignored: invalid response header value: $name=${json.encode(value)}');
          return; //skip
        }
      }

      serverResponse.headers.add(name, value, preserveHeaderCase: true);
    });

    // Add a Via header. See
    // http://www.w3.org/Protocols/rfc2616/rfc2616-sec14.html#sec14.45
    if (proxyName != null)
      serverResponse.headers.add('via', '1.1 $proxyName');

    if (gzipped) {
      // Add a Warning header. See
      // http://www.w3.org/Protocols/rfc2616/rfc2616-sec13.html#sec13.5.2
      serverResponse.headers.add('warning', '214 ${proxyName??'Stream'} "GZIP decoded"');
    }

    // Make sure the Location header is pointing to the proxy server rather
    // than the destination server, if possible.
    if (clientResponse.isRedirect) {
      final rawLocation = clientResponse.headers['location'];
      if (rawLocation != null) {
        var location = uri.resolve(rawLocation).toString();
        if (p.url.isWithin(uri.toString(), location)) {
          serverResponse.headers.set('location',
              '/' + p.url.relative(location, from: uri.toString()));
        } else {
          serverResponse.headers.set('location', location);
        }
      }
    }

    // Let the caller inspect/adjust the response headers (already merged from
    // the upstream response) before the body is sent.
    onResponseHeaders?.call(code, serverResponse.headers);

    final body = clientResponse.stream;
    await copyToSink(idleTimeout == null ? body: body.timeout(idleTimeout),
        serverResponse, closeSink: true);
      //a timeout is an error event: [copyToSink] stops and cancels [body]
  } finally {
    client.close();
  }
}

/// Headers meaningful only for a single connection, so a proxy must not
/// forward them (RFC 9110 §7.6.1).
const _hopByHopHeaders = {'connection', 'keep-alive', 'proxy-authenticate',
    'proxy-authorization', 'te', 'trailer', 'transfer-encoding', 'upgrade'};

void _addHeader(Map<String, String> headers, String name, String value) {
  if (headers.containsKey(name)) {
    headers[name] = '${headers[name]}, $value';
  } else {
    headers[name] = value;
  }
}

/// Copies [stream] into [sink].
///
/// - [copyTo] if specified, it is called instead of [sink.add].
/// The implementation can call `close()` if it'd like to stop
/// the reading.
///
/// Note: stream errors are forwarded to [sink] via `sink.addError` but
/// the returned [Future] still completes successfully — callers cannot
/// observe stream errors via `await`. If you need to react to errors,
/// listen for them on [sink] or catch them upstream.
Future copyToSink<T>(Stream<T> stream, EventSink<T> sink,
    {bool cancelOnError = true, bool closeSink = true,
     void copyTo(T event, void close())?}) {
  final c = Completer();

  late final StreamSubscription<T> sub;

  var done = false;
  void setDone() {
    if (!done) {
      done = true;
      if (!c.isCompleted) c.complete();
      if (closeSink) InvokeUtil.invokeSafely(sink.close);
      //Required for the copyTo-`close()` path; redundant but idempotent elsewhere.
      InvokeUtil.invokeSafely(sub.cancel);
    }
  }

  sub = stream.listen(
    copyTo == null ? sink.add: (data) => copyTo(data, setDone),
    onError: (Object e, StackTrace st) {
      if (!done) {
        sink.addError(e, st);
        if (cancelOnError)
          setDone();
      }
    },
    onDone: setDone,
    cancelOnError: cancelOnError);

  return c.future;
}
typedef void _CopyTo<T>(T event, void close());
