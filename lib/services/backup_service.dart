// Album-filtered auto-backup + the WorkManager entry point.
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'drive_upload.dart';
import 'memory_service.dart';
import 'telegram_cloud.dart';

const kTask = 'auracloud.daily';
const _kAlbums = 'backup_albums';
const _kDone = 'backed_up_ids';

/// Registers the periodic job (by default Wi-Fi only, battery not low). Safe to call repeatedly;
/// [replace] applies changed settings to the job that is already registered.
Future<void> schedule({bool replace = false}) async {
  await Workmanager().initialize(callbackDispatcher);
  final p = await SharedPreferences.getInstance();
  await Workmanager().registerPeriodicTask(
    kTask,
    kTask,
    frequency: const Duration(hours: 12),
    existingWorkPolicy: replace ? ExistingWorkPolicy.replace : ExistingWorkPolicy.keep,
    constraints: Constraints(
      networkType: (p.getBool('backup_mobile') ?? false) ? NetworkType.connected : NetworkType.unmetered,
      requiresCharging: p.getBool('backup_charging') ?? false,
      requiresBatteryNotLow: true,
    ),
  );
}

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    try {
      await checkOnThisDay();
    } catch (e) {
      debugPrint('AuraCloud memories failed: $e');
    }
    try {
      final started = DateTime.now().millisecondsSinceEpoch;
      await runBackgroundBackup();
      await _notifyBackup(started);
    } catch (e) {
      debugPrint('AuraCloud backup failed: $e');
    }
    return true; // never ask WorkManager to retry-storm; the next period runs again
  });
}

/// Background flow: credentials -> TDLib -> storage ready -> upload new items from enabled albums.
Future<void> runBackgroundBackup() async {
  const secure = FlutterSecureStorage();
  final id = int.tryParse(await secure.read(key: 'api_id') ?? '');
  final hash = await secure.read(key: 'api_hash');
  if (id == null || hash == null || hash.isEmpty) return; // not logged in yet

  final p = await SharedPreferences.getInstance();
  await p.reload();
  if ((p.getStringList(_kAlbums) ?? const []).isEmpty) return; // nothing enabled
  if (!(await PhotoManager.requestPermissionExtend()).hasAccess) return;

  final cloud = TelegramCloud();
  try {
    await cloud.init(apiId: id, apiHash: hash, background: true);
    await cloud.waitReady();
    await cloud.ensureStorage(); // also creates the "Backups" folder
    await BackupService(cloud).run(limit: 40);
  } on LoginRequiredException {
    return;
  } on TdBusyException {
    return; // the app is using Telegram right now
  } finally {
    await cloud.close();
  }
}

/// What the running (or last finished) backup is doing.
class BackupStatus {
  final int done, total, uploaded, failed;
  final bool running, paused, cancelled;
  final String current;
  final String? error; // the latest reason a file failed
  const BackupStatus({this.done = 0, this.total = 0, this.uploaded = 0, this.failed = 0,
      this.running = false, this.paused = false, this.cancelled = false, this.current = '', this.error});
}

class BackupService {
  final TelegramCloud cloud;
  BackupService(this.cloud);
  static bool _running = false, _pause = false, _cancel = false;

  /// Kept here, not in a screen, so progress survives leaving Settings.
  static final status = ValueNotifier<BackupStatus>(const BackupStatus());

  static void togglePause() => _pause = !_pause;
  static void cancel() => _cancel = true;

  Future<List<AssetPathEntity>> albums() => PhotoManager.getAssetPathList(type: RequestType.common);

  Future<Set<String>> enabled() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    return (p.getStringList(_kAlbums) ?? const []).toSet();
  }

  Future<void> setEnabled(String albumId, bool on) async {
    final p = await SharedPreferences.getInstance();
    final s = await enabled();
    on ? s.add(albumId) : s.remove(albumId);
    await p.setStringList(_kAlbums, s.toList());
  }

  /// Uploads items from enabled albums that were not backed up yet. Returns the upload count.
  Future<int> run({int? limit}) async {
    if (_running) return 0;
    _running = true;
    _pause = false;
    _cancel = false;
    var i = 0, total = 0, uploaded = 0, failed = 0, inRow = 0;
    var current = '';
    String? error;
    void report({bool running = true}) => status.value = BackupStatus(
        done: i, total: total, uploaded: uploaded, failed: failed, running: running,
        paused: running && _pause, cancelled: _cancel, current: current, error: error);
    report();
    try {
      final p = await SharedPreferences.getInstance();
      await p.reload();
      final on = (p.getStringList(_kAlbums) ?? const []).toSet();
      if (on.isEmpty) return 0;
      final done = (p.getStringList(_kDone) ?? const []).toSet();

      // Only what is not in the channel yet. The folder is the phone folder, e.g. DCIM/Screenshots.
      final index = await DriveIndex.load();
      if (index == null) {
        throw StateError('Open the AuraCloud main page and wait until it has finished reading, then try again.');
      }
      final todo = <String, AssetEntity>{};
      outer:
      for (final a in await albums()) {
        if (!on.contains(a.id)) continue;
        for (var page = 0;; page++) {
          if (_cancel) break outer;
          final batch = await a.getAssetListPaged(page: page, size: 200);
          if (batch.isEmpty) break;
          for (final e in batch) {
            if (!done.contains(e.id)) todo[e.id] = e;
            if (limit != null && todo.length >= limit) break outer;
          }
        }
      }

      final list = todo.values.toList();
      total = list.length;
      for (final a in list) {
        while (_pause && !_cancel) {
          report();
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        if (_cancel) break;
        try {
          final title = await a.titleAsync;
          current = title.isEmpty ? 'file' : title;
          report();
          final changed = a.modifiedDateTime.millisecondsSinceEpoch;
          if (index.has(title, modified: changed)) {
            done.add(a.id); // already in the channel
          } else {
            final f = await a.originFile;
            if (f == null) throw StateError('The file could not be read from the phone');
            final name = title.isEmpty ? f.uri.pathSegments.last : title;
            if (index.has(name, size: await f.length())) {
              done.add(a.id);
            } else {
              final path = (a.relativePath ?? '')
                  .replaceFirst('/storage/emulated/0/', '')
                  .split('/')
                  .where((s) => s.isNotEmpty)
                  .join('/');
              final thumbnail = await a.thumbnailDataWithSize(const ThumbnailSize(320, 320), quality: 70);
              // a short network drop should not fail the file: try up to three times
              for (var attempt = 1;; attempt++) {
                try {
                  await uploadToDrive(cloud, index, f,
                      name: name,
                      thumbnail: thumbnail,
                      folderPath: path.isEmpty ? kBackupsFolder : path,
                      created: a.createDateTime,
                      modified: a.modifiedDateTime,
                      width: a.width,
                      height: a.height,
                      durationMs: a.duration * 1000);
                  break;
                } on StateError {
                  rethrow; // e.g. too large: trying again cannot help
                } catch (_) {
                  if (attempt >= 3 || _cancel) rethrow;
                  await Future<void>.delayed(Duration(seconds: 5 * attempt));
                }
              }
              done.add(a.id);
              uploaded++;
            }
          }
          await p.setStringList(_kDone, done.toList());
          inRow = 0;
        } catch (e) {
          debugPrint('Backup skipped ${a.id}: $e');
          failed++;
          inRow++;
          error = '$current: $e';
        }
        i++;
        report();
        if (inRow >= 5) break; // something is wrong for every file, so stop
      }
      await PhotoManager.clearFileCache();
      return uploaded;
    } finally {
      _running = false;
      current = '';
      // remembered for the Settings page
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('backup_last', '${DateTime.now().millisecondsSinceEpoch}|$uploaded|$failed');
      await prefs.setString('backup_last_error', error ?? '');
      report(running: false);
    }
  }
}

/// Tells what the background backup did, if it did anything since [since].
Future<void> _notifyBackup(int since) async {
  final p = await SharedPreferences.getInstance();
  await p.reload();
  final parts = p.getString('backup_last')?.split('|');
  if (parts == null || parts.length != 3 || int.parse(parts[0]) < since) return;
  final uploaded = int.parse(parts[1]), failed = int.parse(parts[2]);
  if (uploaded == 0 && failed == 0) return;
  final bn = p.getBool('lang_bn') ?? false;
  final notifications = FlutterLocalNotificationsPlugin();
  await notifications.initialize(
      const InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher')));
  await notifications.show(
    2,
    'AuraCloud',
    bn
        ? '$uploaded টি ফাইল ব্যাকআপ হয়েছে${failed == 0 ? '' : ', $failed টি ব্যর্থ'}'
        : 'Backed up $uploaded file${uploaded == 1 ? '' : 's'}${failed == 0 ? '' : ', $failed failed'}',
    const NotificationDetails(android: AndroidNotificationDetails('backup', 'Backup')),
  );
}
