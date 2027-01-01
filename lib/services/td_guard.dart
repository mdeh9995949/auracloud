import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

/// Lets only one isolate (screen or background job) use TDLib at a time. A file lock cannot do
/// this: both run in one process. An owner that no longer answers a ping is treated as dead.
class TdGuard {
  static const _name = 'auracloud.tdlib';
  ReceivePort? _port;

  Future<bool> acquire({required Duration wait}) async {
    if (_port != null) return true;
    final end = DateTime.now().add(wait);
    while (true) {
      final port = ReceivePort();
      if (IsolateNameServer.registerPortWithName(port.sendPort, _name)) {
        port.listen((reply) {
          if (reply is SendPort) reply.send(true);
        });
        _port = port;
        return true;
      }
      port.close();
      final owner = IsolateNameServer.lookupPortByName(_name);
      if (owner != null && !await _alive(owner)) {
        if (IsolateNameServer.lookupPortByName(_name) == owner) IsolateNameServer.removePortNameMapping(_name);
        continue;
      }
      if (DateTime.now().isAfter(end)) return false;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  Future<bool> _alive(SendPort owner) async {
    final reply = ReceivePort();
    owner.send(reply.sendPort);
    try {
      await reply.first.timeout(const Duration(seconds: 5));
      return true;
    } on TimeoutException {
      return false;
    } finally {
      reply.close();
    }
  }

  void release() {
    if (_port == null) return;
    IsolateNameServer.removePortNameMapping(_name);
    _port!.close();
    _port = null;
  }
}
