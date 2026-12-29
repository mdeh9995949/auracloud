import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'telegram_cloud.dart';

// Adds new files to the storage channel. It never edits or deletes anything there.

const _maxBytes = 2000 * 1024 * 1024; // larger files would need splitting

const _mimes = {
  'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png', 'gif': 'image/gif', 'webp': 'image/webp',
  'heic': 'image/heic', 'bmp': 'image/bmp', 'mp4': 'video/mp4', 'mkv': 'video/x-matroska', 'mov': 'video/quicktime',
  '3gp': 'video/3gpp', 'webm': 'video/webm', 'mp3': 'audio/mpeg', 'm4a': 'audio/mp4', 'wav': 'audio/wav',
  'ogg': 'audio/ogg', 'opus': 'audio/ogg', 'aac': 'audio/aac', 'amr': 'audio/amr',
  'doc': 'application/msword', 'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'pdf': 'application/pdf', 'zip': 'application/zip',
  'apk': 'application/vnd.android.package-archive', 'txt': 'text/plain',
};

/// What is already in the channel, taken from the list the main page saves.
class DriveIndex {
  final int chatId;
  final Map<String, String> _folderIds; // path -> folder id
  final Map<String, List<({int size, int modified})>> _files; // name -> copies

  DriveIndex._(this.chatId, this._folderIds, this._files);

  /// Null until the main page has read the whole channel once.
  static Future<DriveIndex?> load() async {
    try {
      final file = File('${(await getApplicationDocumentsDirectory()).path}/drive_index.json');
      final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (j['ver'] != 2 || j['finished'] != true || j['chat'] == null) return null;

      final folders = {for (final f in j['folders'] as List) f['id'] as String: f as Map<String, dynamic>};
      final ids = <String, String>{};
      for (final entry in folders.entries) {
        final names = <String>[];
        String? id = entry.key;
        for (var depth = 0; id != null && depth < 64; depth++) {
          final f = folders[id];
          if (f == null) break;
          names.insert(0, f['n'] as String);
          id = f['p'] as String?;
        }
        if (entry.value['tr'] == null) ids[names.join('/')] = entry.key;
      }

      final index = DriveIndex._(j['chat'] as int, ids, {});
      for (final i in j['items'] as List) {
        index.add(i['n'] as String, i['s'] as int, i['t'] as int);
      }
      for (final s in j['skipped'] as List) {
        index.add(s[0] as String, s[1] as int, s[2] as int);
      }
      return index;
    } catch (_) {
      return null;
    }
  }

  void add(String name, int size, int modified) => (_files[name] ??= []).add((size: size, modified: modified));

  String? folderId(String path) => _folderIds[path];

  /// Same name and either the same size or the same modification time.
  bool has(String name, {int? size, int? modified}) => (_files[name] ?? const []).any((f) =>
      (size != null && f.size == size) || (modified != null && (f.modified - modified).abs() < 2000));
}

/// A small JPEG of a photo, made off the UI thread. Null if the format cannot be read.
Future<Uint8List?> _shrink(String path) => Isolate.run(() {
      final decoded = img.decodeImage(File(path).readAsBytesSync());
      if (decoded == null) return null;
      final upright = img.bakeOrientation(decoded);
      final small = upright.width >= upright.height
          ? img.copyResize(upright, width: 320)
          : img.copyResize(upright, height: 320);
      return img.encodeJpg(small, quality: 70);
    });

/// The preview to send with a file. A missing preview never stops an upload.
Future<File?> _thumbnailFile(File file, String name, Uint8List? given) async {
  try {
    var bytes = given;
    if (bytes == null && (_mimes[name.split('.').last.toLowerCase()] ?? '').startsWith('image/')) {
      bytes = await _shrink(file.path);
    }
    if (bytes == null || bytes.length > 190 * 1024) return null;
    final temp = File('${(await getTemporaryDirectory()).path}/thumb_${const Uuid().v4()}.jpg');
    return await temp.writeAsBytes(bytes);
  } catch (_) {
    return null;
  }
}

Future<void> uploadToDrive(
  TelegramCloud cloud,
  DriveIndex index,
  File file, {
  required String name,
  required String folderPath,
  DateTime? created,
  DateTime? modified,
  int? width,
  int? height,
  int? durationMs,
  Uint8List? thumbnail,
}) async {
  try {
    final size = await file.length();
    if (size > _maxBytes) throw StateError('Files over 2 GB cannot be uploaded yet');
    final changed = (modified ?? await file.lastModified()).millisecondsSinceEpoch;
    final folderId = index.folderId(folderPath);
    final caption = 'td1:${jsonEncode({
      'id': const Uuid().v4(),
      'n': name,
      'p': folderPath,
      if (folderId != null) 'fid': folderId,
      'm': _mimes[name.split('.').last.toLowerCase()] ?? 'application/octet-stream',
      's': size,
      'h': (await sha256.bind(file.openRead()).first).toString(),
      'ct': created?.millisecondsSinceEpoch ?? changed,
      'mt': changed,
      if (width != null && width > 0) 'w': width,
      if (height != null && height > 0) 'ht': height,
      if (durationMs != null && durationMs > 0) 'd': durationMs,
    })}';
    final preview = await _thumbnailFile(file, name, thumbnail);
    await cloud.sendDocument(index.chatId, file, caption, thumbnail: preview);
    try {
      await preview?.delete();
    } catch (_) {}
    index.add(name, size, changed);
    await logTransfer('upload', name, folderPath.isEmpty ? 'AuraCloud' : folderPath);
  } catch (e) {
    await logTransfer('upload', name, folderPath, error: '$e');
    rethrow;
  }
}
