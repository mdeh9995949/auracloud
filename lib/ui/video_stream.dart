import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import '../main.dart' show cloud;

/// Serves a Telegram file to the video player while it is still downloading. Only this phone can
/// reach it (127.0.0.1), and only with the random address. The player may ask for any position.
class VideoStream {
  final int fileId, size;
  final HttpServer _server;
  final String _token;
  bool _closed = false;

  VideoStream._(this.fileId, this.size, this._server, this._token) {
    _server.listen(_serve);
  }

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}/$_token');

  static Future<VideoStream> start(int fileId, int size) async {
    final random = Random.secure();
    final token = List.generate(24, (_) => random.nextInt(16).toRadixString(16)).join();
    return VideoStream._(fileId, size, await HttpServer.bind(InternetAddress.loopbackIPv4, 0), token);
  }

  Future<void> close() async {
    _closed = true;
    await _server.close(force: true);
    try {
      // stop using data once the player is closed
      await cloud.td.call({'@type': 'cancelDownloadFile', 'file_id': fileId, 'only_if_pending': false});
    } catch (_) {}
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    var gone = false;
    response.done.then((_) => gone = true, onError: (_) => gone = true);
    try {
      if (request.uri.path != '/$_token') {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final range = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
      var at = range == null ? 0 : int.parse(range[1]!);
      final end = range == null || range[2]!.isEmpty ? size - 1 : min(int.parse(range[2]!), size - 1);
      if (at > end) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        return;
      }
      response.statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent;
      response.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..set(HttpHeaders.contentTypeHeader, 'video/mp4');
      if (range != null) response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $at-$end/$size');
      response.contentLength = end - at + 1;
      if (request.method == 'HEAD') return;

      var waited = 0;
      while (at <= end && !_closed && !gone) {
        final r = await cloud.td.call({'@type': 'getFileDownloadedPrefixSize', 'file_id': fileId, 'offset': at});
        final ready = (r['size'] ?? r['count'] ?? 0) as int;
        if (ready <= 0) {
          // ask Telegram to download from here (again every few seconds while nothing arrives)
          if (waited % 20 == 0) {
            await cloud.td.call(
                {'@type': 'downloadFile', 'file_id': fileId, 'priority': 32, 'offset': at, 'limit': 0, 'synchronous': false});
          }
          if (++waited > 400) break; // about a minute without data
          await Future<void>.delayed(const Duration(milliseconds: 150));
          continue;
        }
        waited = 0;
        final count = min(min(ready, 512 * 1024), end - at + 1);
        final part = await cloud.td.call({'@type': 'readFilePart', 'file_id': fileId, 'offset': at, 'count': count});
        final bytes = base64Decode(part['data'] as String);
        if (bytes.isEmpty) break;
        response.add(bytes);
        await response.flush();
        at += bytes.length;
      }
    } catch (_) {
      // the player dropped the connection, usually because it jumped to another position
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }
}
