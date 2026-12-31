import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'nas_api.dart';

/// Lets the native decoder issue Range requests without exposing NAS cookies
/// or taking over the app's HTTPS certificate validation.
class VideoStream {
  VideoStream._(this._server, this.uri);

  final HttpServer _server;
  final Uri uri;
  final _errors = StreamController<NasException>.broadcast();
  Stream<NasException> get errors => _errors.stream;
  bool _closed = false;

  static Future<VideoStream> start(
    NasApi api,
    NasEntry item, {
    bool proxy = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final rng = Random.secure();
    final token = base64Url.encode(
      List<int>.generate(24, (_) => rng.nextInt(256)),
    );
    final stream = VideoStream._(
      server,
      Uri(
        scheme: 'http',
        host: server.address.address,
        port: server.port,
        pathSegments: [token, proxy ? 'preview.mp4' : item.name],
      ),
    );
    server.listen(
      (request) => unawaited(stream._serve(request, api, item, proxy)),
    );
    return stream;
  }

  Future<void> _serve(
    HttpRequest request,
    NasApi api,
    NasEntry item,
    bool proxy,
  ) async {
    final output = request.response;
    try {
      if (_closed ||
          request.uri.path != uri.path ||
          request.uri.hasQuery ||
          request.headers.value(HttpHeaders.hostHeader) != uri.authority) {
        output.statusCode = HttpStatus.notFound;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        output.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      final probeProxy = proxy && request.method == 'HEAD';
      final source = await api.mediaResponse(
        item,
        proxy: proxy,
        method: probeProxy ? 'GET' : request.method,
        range: probeProxy
            ? 'bytes=0-0'
            : request.headers.value(HttpHeaders.rangeHeader),
      );
      if (_closed) {
        await source.listen(null).cancel();
        return;
      }
      output.statusCode = probeProxy ? HttpStatus.ok : source.statusCode;
      for (final header in [
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentTypeHeader,
        HttpHeaders.etagHeader,
      ]) {
        if (probeProxy &&
            (header == HttpHeaders.contentRangeHeader ||
                header == HttpHeaders.contentLengthHeader)) {
          continue;
        }
        if (source.headers.value(header) case final value?) {
          output.headers.set(header, value);
        }
      }
      if (request.method == 'HEAD') {
        if (probeProxy) {
          final length = source.statusCode == HttpStatus.partialContent
              ? int.tryParse(
                  source.headers
                          .value(HttpHeaders.contentRangeHeader)
                          ?.split('/')
                          .last ??
                      '',
                )
              : source.contentLength;
          if (length != null && length >= 0) output.contentLength = length;
        }
        await source.listen(null).cancel();
        return;
      }
      // Cancel the NAS read when playback stops or the decoder seeks away.
      final upstream = StreamController<List<int>>(sync: true);
      final subscription = source
          .timeout(const Duration(seconds: 20))
          .listen(
            upstream.add,
            onError: upstream.addError,
            onDone: upstream.close,
            cancelOnError: true,
          );
      upstream
        ..onPause = subscription.pause
        ..onResume = subscription.resume
        ..onCancel = subscription.cancel;
      try {
        await output.addStream(upstream.stream);
      } finally {
        await subscription.cancel();
      }
    } on NasException catch (error) {
      if (!_closed) _errors.add(error);
      output.statusCode = error.status ?? HttpStatus.badGateway;
    } on IOException catch (error) {
      if (!_closed) _errors.add(NasException(showError(error)));
      // addStream may already have sent the response headers.
      _badGateway(output);
    } on TimeoutException catch (error) {
      if (!_closed) _errors.add(NasException(showError(error)));
      _badGateway(output);
    } finally {
      try {
        await output.close();
      } on IOException {
        // The decoder closed this request.
      }
    }
  }

  void _badGateway(HttpResponse output) {
    try {
      output.statusCode = HttpStatus.badGateway;
    } on StateError {
      // The response is already streaming.
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close(force: true);
    await _errors.close();
  }
}
