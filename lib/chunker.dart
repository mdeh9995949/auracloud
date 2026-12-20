// Splits files above Telegram's per-file limit into parts, and joins them back.
import 'dart:io';
import 'package:uuid/uuid.dart';

/// Free accounts: 2000 MiB per file. Premium: 4000 MiB. Parts stay a little below.
const kPartBytesFree = 1900 * 1024 * 1024;
const kPartBytesPremium = 3900 * 1024 * 1024;

class SplitResult {
  final List<File> parts;
  final Directory? tempDir; // non-null only when the file was actually split
  SplitResult(this.parts, this.tempDir);
}

Future<SplitResult> splitFile(File src, Directory tmpRoot, {required int partSize, required String name}) async {
  final len = await src.length();
  if (len <= partSize) return SplitResult([src], null);
  final dir = Directory('${tmpRoot.path}/aura_parts/${const Uuid().v4()}');
  await dir.create(recursive: true);
  final parts = <File>[];
  final raf = await src.open();
  try {
    var offset = 0, index = 1;
    while (offset < len) {
      final size = (len - offset) < partSize ? len - offset : partSize;
      final out = File('${dir.path}/$name.part${index.toString().padLeft(3, '0')}');
      final sink = out.openWrite();
      var left = size;
      while (left > 0) { // stream in 8 MiB blocks to keep RAM low
        final block = await raf.read(left < (8 << 20) ? left : (8 << 20));
        if (block.isEmpty) break;
        sink.add(block);
        left -= block.length;
      }
      await sink.flush();
      await sink.close();
      parts.add(out);
      offset += size;
      index++;
    }
  } catch (_) {
    await dir.delete(recursive: true);
    rethrow;
  } finally {
    await raf.close();
  }
  return SplitResult(parts, dir);
}

/// Concatenates [parts] (already in order) into [dest]; verifies the size if known.
Future<File> joinParts(List<File> parts, File dest, {int? expectedSize}) async {
  await dest.parent.create(recursive: true);
  if (await dest.exists()) await dest.delete();
  final sink = dest.openWrite();
  try {
    for (final p in parts) {
      await sink.addStream(p.openRead());
    }
  } finally {
    await sink.close();
  }
  if (expectedSize != null && await dest.length() != expectedSize) {
    await dest.delete();
    throw StateError('Joined file size mismatch; a part may be missing or corrupted');
  }
  return dest;
}
