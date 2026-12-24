// Album-filtered auto-backup + the WorkManager entry point.
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'memory_service.dart';
import 'telegram_cloud.dart';

const kTask = 'auracloud.daily';
const _kAlbums = 'backup_albums';
const _kDone = 'backed_up_ids';

/// Registers the periodic job (Wi-Fi/unmetered + battery not low). Safe to call repeatedly.
Future<void> schedule() async {
  await Workmanager().initialize(callbackDispatcher);
  await Workmanager().registerPeriodicTask(
    kTask,
    kTask,
    frequency: const Duration(hours: 12),
    existingWorkPolicy: ExistingWorkPolicy.keep,
    constraints: Constraints(networkType: NetworkType.unmetered, requiresBatteryNotLow: true),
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
      await runBackgroundBackup();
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

      // Each album gets a folder of its own name. "Recent" (all photos) is handled last, so
      // only items that are in no other enabled album end up in "Backups".
      final chosen = [for (final a in await albums()) if (on.contains(a.id)) a];
      final ordered = [...chosen.where((a) => !a.isAll), ...chosen.where((a) => a.isAll)];
      final todo = <String, AssetEntity>{};
      final folderName = <String, String>{}; // asset id -> cloud folder
      outer:
      for (final a in ordered) {
        final target = a.isAll || a.name.trim().isEmpty ? kBackupsFolder : a.name.trim();
        for (var page = 0;; page++) {
          if (_cancel) break outer;
          final batch = await a.getAssetListPaged(page: page, size: 200);
          if (batch.isEmpty) break;
          for (final e in batch) {
            if (!done.contains(e.id) && !todo.containsKey(e.id)) {
              todo[e.id] = e;
              folderName[e.id] = target;
            }
            if (limit != null && todo.length >= limit) break outer;
          }
        }
      }

      final folders = <String, CloudFolder>{};
      final list = todo.values.toList();
      total = list.length;
      for (final a in list) {
        while (_pause && !_cancel) {
          report();
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        if (_cancel) break;
        current = a.title ?? 'file';
        report();
        try {
          final f = await a.originFile;
          if (f == null) throw StateError('The file could not be read from the phone');
          final target = folderName[a.id]!;
          final folder = folders[target] ??= await cloud.ensureFolder(target, colorIdx: folders.length);
          await cloud.upload(f, folder, name: a.title ?? f.uri.pathSegments.last);
          done.add(a.id);
          await p.setStringList(_kDone, done.toList());
          uploaded++;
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
      report(running: false);
    }
  }
}
