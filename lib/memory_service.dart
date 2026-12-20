// "On this day": EXIF DateTimeOriginal (fallback: asset creation date) + local notification.
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';
import 'package:exif/exif.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// false: EXIF is read for photos whose MediaStore date already matches today's month/day
/// (fast, confirms or corrects the date). true: read EXIF of every photo (slow on big libraries).
const kDeepExifScan = false;

final _notif = FlutterLocalNotificationsPlugin();

class Memory {
  final AssetEntity asset;
  final DateTime taken;
  const Memory(this.asset, this.taken);
}

Future<DateTime?> _exifDate(AssetEntity a) async {
  final file = await a.originFile;
  if (file == null) return null;
  final raf = await file.open();
  Uint8List head;
  try {
    head = await raf.read(131072); // EXIF lives in the first bytes of a JPEG
  } finally {
    await raf.close();
  }
  final tags = await readExifFromBytes(head, details: false);
  final raw = tags['EXIF DateTimeOriginal']?.printable; // "2024:12:19 10:22:01"
  if (raw == null) return null;
  final m = RegExp(r'(\d{4}):(\d{2}):(\d{2}) (\d{2}):(\d{2}):(\d{2})').firstMatch(raw);
  if (m == null) return null;
  final v = [for (var i = 1; i <= 6; i++) int.parse(m.group(i)!)];
  if (v[0] < 1970 || v[1] < 1 || v[2] < 1) return null;
  return DateTime(v[0], v[1], v[2], v[3], v[4], v[5]);
}

/// Photos taken on today's month/day in earlier years, newest year first.
Future<List<Memory>> findMemories({DateTime? today}) async {
  final now = today ?? DateTime.now();
  if (!(await PhotoManager.requestPermissionExtend()).hasAccess) return [];
  final albums = await PhotoManager.getAssetPathList(onlyAll: true, type: RequestType.image);
  if (albums.isEmpty) return [];
  final out = <Memory>[];
  for (var page = 0;; page++) {
    final batch = await albums.first.getAssetListPaged(page: page, size: 300);
    if (batch.isEmpty) break;
    for (final a in batch) {
      var d = a.createDateTime;
      final candidate = d.month == now.month && d.day == now.day;
      if (candidate || kDeepExifScan) {
        try {
          d = await _exifDate(a) ?? d;
        } on FileSystemException {
          // keep the creation date
        }
      }
      if (d.year < now.year && d.month == now.month && d.day == now.day) out.add(Memory(a, d));
    }
  }
  out.sort((a, b) => b.taken.compareTo(a.taken));
  return out;
}

Future<void> initNotifications() => _notif.initialize(
    const InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher')));

Future<void> requestNotificationPermission() async {
  await initNotifications();
  await _notif.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
}

/// Sends at most one notification per day. Returns the number of matching photos.
Future<int> checkOnThisDay() async {
  final now = DateTime.now();
  final key = '${now.year}-${now.month}-${now.day}';
  final p = await SharedPreferences.getInstance();
  await p.reload();
  if (p.getString('memories_notified') == key) return 0;
  final mem = await findMemories(today: now);
  if (mem.isEmpty) return 0;
  final oldest = mem.map((m) => now.year - m.taken.year).fold<int>(0, max);
  await initNotifications();
  await _notif.show(
    1,
    'On this day',
    '${mem.length} photo${mem.length == 1 ? '' : 's'} from past years, the oldest $oldest year${oldest == 1 ? '' : 's'} ago',
    const NotificationDetails(
      android: AndroidNotificationDetails('memories', 'Memories', channelDescription: 'On this day reminders'),
    ),
  );
  await p.setString('memories_notified', key);
  return mem.length;
}
