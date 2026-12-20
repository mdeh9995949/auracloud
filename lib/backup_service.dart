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

class BackupService {
  final TelegramCloud cloud;
  BackupService(this.cloud);
  static bool _running = false;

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
  Future<int> run({int? limit, void Function(int done, int total)? onProgress}) async {
    if (_running) return 0;
    _running = true;
    try {
      final p = await SharedPreferences.getInstance();
      await p.reload();
      final on = (p.getStringList(_kAlbums) ?? const []).toSet();
      if (on.isEmpty) return 0;
      final folder = await cloud.ensureFolder(kBackupsFolder, colorIdx: 3);
      final done = (p.getStringList(_kDone) ?? const []).toSet();

      final todo = <String, AssetEntity>{};
      outer:
      for (final a in await albums()) {
        if (!on.contains(a.id)) continue;
        for (var page = 0;; page++) {
          final batch = await a.getAssetListPaged(page: page, size: 200);
          if (batch.isEmpty) break;
          for (final e in batch) {
            if (!done.contains(e.id)) todo[e.id] = e;
            if (limit != null && todo.length >= limit) break outer;
          }
        }
      }

      final list = todo.values.toList();
      var uploaded = 0;
      for (var i = 0; i < list.length; i++) {
        final a = list[i];
        try {
          final f = await a.originFile;
          if (f != null) {
            await cloud.upload(f, folder, name: a.title ?? f.uri.pathSegments.last);
            done.add(a.id);
            await p.setStringList(_kDone, done.toList());
            uploaded++;
          }
        } on TdException catch (e) {
          debugPrint('Backup skipped ${a.id}: $e');
        }
        onProgress?.call(i + 1, list.length);
      }
      await PhotoManager.clearFileCache();
      return uploaded;
    } finally {
      _running = false;
    }
  }
}
