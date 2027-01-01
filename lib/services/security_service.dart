// App lock (salted PIN + biometrics) and cache cleanup.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'telegram_cloud.dart';

const _store = FlutterSecureStorage();
enum PinResult { ok, wrong, locked }

String _hash(String salt, String pin) {
  List<int> d = utf8.encode('$salt:$pin');
  for (var i = 0; i < 20000; i++) {
    d = sha256.convert([...d, ...utf8.encode(salt)]).bytes;
  }
  return base64.encode(d);
}

const _iterations = 60000;

/// PBKDF2-HMAC-SHA256, one 32-byte block, stored as "v2:iterations:hash".
Future<String> _derive(String salt, String pin, int rounds) => Isolate.run(() {
      final mac = Hmac(sha256, utf8.encode(pin));
      var u = mac.convert([...base64.decode(salt), 0, 0, 0, 1]).bytes;
      final out = List<int>.of(u);
      for (var i = 1; i < rounds; i++) {
        u = mac.convert(u).bytes;
        for (var j = 0; j < out.length; j++) {
          out[j] ^= u[j];
        }
      }
      return 'v2:$rounds:${base64.encode(out)}';
    });

Future<bool> hasPin() async => await _store.read(key: 'pin_hash') != null;

Future<void> setPin(String pin) async {
  final r = Random.secure();
  final salt = base64.encode(List<int>.generate(16, (_) => r.nextInt(256)));
  await _store.write(key: 'pin_salt', value: salt);
  await _store.write(key: 'pin_hash', value: await _derive(salt, pin, _iterations));
  await _store.write(key: 'pin_fails', value: '0');
  await _store.write(key: 'pin_lock_until', value: '0');
}

Future<void> removePin() async {
  for (final k in ['pin_salt', 'pin_hash', 'pin_fails', 'pin_lock_until']) {
    await _store.delete(key: k);
  }
}

Future<int> lockRemainingSeconds() async {
  final until = int.tryParse(await _store.read(key: 'pin_lock_until') ?? '') ?? 0;
  final left = until - DateTime.now().millisecondsSinceEpoch;
  return left > 0 ? (left / 1000).ceil() : 0;
}

/// Checks the PIN; 5+ wrong attempts trigger growing lock-outs (30 s, 60 s, ...).
Future<PinResult> verifyPin(String pin) async {
  if (await lockRemainingSeconds() > 0) return PinResult.locked;
  final salt = await _store.read(key: 'pin_salt');
  final stored = await _store.read(key: 'pin_hash');
  if (salt == null || stored == null) return PinResult.ok;
  // PINs saved by earlier versions are still accepted once, then upgraded
  final old = !stored.startsWith('v2:');
  final h = old ? _hash(salt, pin) : await _derive(salt, pin, int.parse(stored.split(':')[1]));
  var diff = h.length ^ stored.length; // constant-time compare
  for (var i = 0; i < min(h.length, stored.length); i++) {
    diff |= h.codeUnitAt(i) ^ stored.codeUnitAt(i);
  }
  if (diff == 0) {
    if (old) await _store.write(key: 'pin_hash', value: await _derive(salt, pin, _iterations));
    await _store.write(key: 'pin_fails', value: '0');
    return PinResult.ok;
  }
  final fails = (int.tryParse(await _store.read(key: 'pin_fails') ?? '') ?? 0) + 1;
  await _store.write(key: 'pin_fails', value: '$fails');
  if (fails >= 5) {
    final until = DateTime.now().millisecondsSinceEpoch + 30000 * (fails - 4);
    await _store.write(key: 'pin_lock_until', value: '$until');
    return PinResult.locked;
  }
  return PinResult.wrong;
}

Future<bool> biometricAvailable() async {
  try {
    final a = LocalAuthentication();
    return await a.isDeviceSupported() && await a.canCheckBiometrics;
  } on PlatformException {
    return false;
  }
}

Future<bool> biometricUnlock() async {
  try {
    return await LocalAuthentication().authenticate(
      localizedReason: 'Unlock AuraCloud',
      options: const AuthenticationOptions(biometricOnly: true, stickyAuth: true),
    );
  } on PlatformException {
    return false;
  }
}

Future<int> _sizeOf(FileSystemEntity e) async {
  var n = 0;
  try {
    if (e is File) return await e.length();
    if (e is Directory) {
      await for (final f in e.list(recursive: true, followLinks: false)) {
        if (f is File) n += await f.length();
      }
    }
  } on FileSystemException {
    // ignore unreadable entries
  }
  return n;
}

/// Clears temp files (split parts, joined downloads, previews), the gallery copy cache and
/// TDLib's file cache. Returns freed bytes. Refuses while a transfer is running.
Future<int> clearCache(TelegramCloud cloud) async {
  if (cloud.busy) throw StateError('A transfer is in progress. Try again when it finishes.');
  var freed = 0;
  final tmp = await getTemporaryDirectory();
  if (await tmp.exists()) {
    await for (final e in tmp.list(followLinks: false)) {
      freed += await _sizeOf(e);
      try {
        await e.delete(recursive: true);
      } on FileSystemException {
        // in use; skip
      }
    }
  }
  await PhotoManager.clearFileCache();
  freed += await cloud.clearTdCache();
  return freed;
}
