// Thin TDLib JSON client over dart:ffi (needs libtdjson.so >= TDLib 1.8.6 in jniLibs).
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'package:ffi/ffi.dart';

typedef _CreateC = Int32 Function();
typedef _CreateD = int Function();
typedef _SendC = Void Function(Int32, Pointer<Utf8>);
typedef _SendD = void Function(int, Pointer<Utf8>);
typedef _RecvC = Pointer<Utf8> Function(Double);
typedef _RecvD = Pointer<Utf8> Function(double);
typedef _ExecC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _ExecD = Pointer<Utf8> Function(Pointer<Utf8>);

class TdException implements Exception {
  final int code;
  final String message;
  TdException(this.code, this.message);
  @override
  String toString() => message;
}

class TdClient {
  final _updates = StreamController<Map<String, dynamic>>.broadcast();
  final _pending = <String, Completer<Map<String, dynamic>>>{};
  late final _SendD _send;
  Isolate? _isolate;
  ReceivePort? _port;
  int _id = 0, _extra = 0;
  bool _disposed = false;

  /// Everything that is not a direct response (updateAuthorizationState, ...).
  Stream<Map<String, dynamic>> get updates => _updates.stream;

  Future<void> start() async {
    final lib = DynamicLibrary.open('libtdjson.so');
    final exec = lib.lookupFunction<_ExecC, _ExecD>('td_execute');
    final q = jsonEncode({'@type': 'setLogVerbosityLevel', 'new_verbosity_level': 1}).toNativeUtf8();
    exec(q);
    malloc.free(q);
    _id = lib.lookupFunction<_CreateC, _CreateD>('td_create_client_id')();
    _send = lib.lookupFunction<_SendC, _SendD>('td_send');
    final port = _port = ReceivePort();
    _isolate = await Isolate.spawn(_receiveLoop, port.sendPort);
    port.listen(_onMessage);
  }

  void _onMessage(dynamic raw) {
    final Object? j;
    try {
      j = jsonDecode(raw as String);
    } on FormatException {
      return;
    }
    if (j is! Map<String, dynamic>) return;
    final cid = j['@client_id'];
    if (cid != null && cid != _id) return;
    final extra = j['@extra']?.toString();
    final waiter = extra == null ? null : _pending.remove(extra);
    if (waiter != null) {
      if (j['@type'] == 'error') {
        final code = j['code'];
        waiter.completeError(TdException(code is int ? code : 0, '${j['message'] ?? 'Unknown error'}'));
      } else {
        waiter.complete(j);
      }
    } else if (!_updates.isClosed) {
      _updates.add(j);
    }
  }

  // Runs in a background isolate: td_receive blocks (up to 1 s). The await lets the
  // isolate process the kill signal from dispose().
  static Future<void> _receiveLoop(SendPort out) async {
    final recv = DynamicLibrary.open('libtdjson.so').lookupFunction<_RecvC, _RecvD>('td_receive');
    while (true) {
      final p = recv(1.0);
      if (p.address != 0) out.send(p.toDartString());
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// How long Telegram asked us to wait, if [e] is a flood-wait error. [Assumption] TDLib reports
  /// it as code 429 "Too Many Requests: retry after N" (or FLOOD_WAIT_N).
  static Duration? floodDelay(TdException e) {
    final m = RegExp(r'(?:retry after |FLOOD_WAIT_)(\d+)').firstMatch(e.message);
    final seconds = m == null ? (e.code == 429 ? 5 : null) : int.parse(m[1]!);
    return seconds == null ? null : Duration(seconds: seconds + 1);
  }

  /// Sends a request. Flood waits are always retried (the request was refused, so repeating it is
  /// safe); server errors only for reads. A timeout is never retried.
  Future<Map<String, dynamic>> call(Map<String, dynamic> req, {Duration? timeout}) async {
    final type = '${req['@type']}';
    final read = type.startsWith('get') || type.startsWith('search') || type == 'downloadFile';
    final limit = timeout ?? (req['synchronous'] == true ? const Duration(hours: 1) : const Duration(seconds: 90));
    for (var attempt = 1;; attempt++) {
      try {
        return await _once(req, limit);
      } on TdException catch (e) {
        final flood = floodDelay(e);
        final wait = flood ?? (read && e.code >= 500 ? Duration(seconds: 1 << attempt) : null);
        if (wait == null || attempt >= 4 || wait > const Duration(minutes: 5) || _disposed) rethrow;
        await Future<void>.delayed(wait);
      }
    }
  }

  Future<Map<String, dynamic>> _once(Map<String, dynamic> req, Duration limit) {
    if (_disposed) return Future.error(TdException(0, 'Telegram client is closed'));
    final key = '${_extra++}';
    final c = Completer<Map<String, dynamic>>();
    _pending[key] = c;
    final s = jsonEncode({...req, '@extra': key}).toNativeUtf8();
    _send(_id, s);
    malloc.free(s);
    return c.future.timeout(limit, onTimeout: () {
      _pending.remove(key);
      throw TdException(408, 'Telegram did not answer in time');
    });
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _port?.close();
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final c in waiting) {
      if (!c.isCompleted) c.completeError(TdException(0, 'Telegram client is closed'));
    }
    _updates.close();
  }
}
