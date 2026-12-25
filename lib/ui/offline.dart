import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart' show ImagePreview, cloud, fileIcon;
import '../services/telegram_cloud.dart';
import 'common.dart';
import 'video_screen.dart';

const _kOffline = 'offline_files'; // JSON: message id -> {name, size, path}

Future<Map<String, dynamic>> _index() async {
  final raw = (await SharedPreferences.getInstance()).getString(_kOffline);
  return raw == null ? {} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
}

Future<void> _save(Map<String, dynamic> index) async =>
    (await SharedPreferences.getInstance()).setString(_kOffline, jsonEncode(index));

/// The saved copy kept under [key], or null.
Future<File?> offlineCopy(String key) async {
  final entry = (await _index())[key];
  if (entry == null) return null;
  final file = File(entry['path'] as String);
  return await file.exists() ? file : null;
}

/// Copies [source] into app storage, which "Clear cache" does not touch.
Future<void> saveOffline(String key, String name, int size, File source) async {
  final base = (await getApplicationDocumentsDirectory()).path;
  final dir = await Directory('$base/offline/$key').create(recursive: true);
  final copy = await source.copy('${dir.path}/${name.replaceAll('/', '_')}');
  final index = await _index();
  index[key] = {'name': name, 'size': size, 'path': copy.path};
  await _save(index);
}

Future<File?> offlineFile(CloudFile f) => offlineCopy('${f.messageIds.first}');

Future<void> makeOffline(CloudFile f) async {
  try {
    toast('Saving ${f.name}…');
    await saveOffline('${f.messageIds.first}', f.name, f.size, await cloud.download(f));
    toast('Available offline: ${f.name}');
  } catch (e) {
    toast('Could not save: $e');
  }
}

class OfflineScreen extends StatefulWidget {
  const OfflineScreen({super.key});
  @override
  State<OfflineScreen> createState() => _OfflineScreenState();
}

class _OfflineScreenState extends State<OfflineScreen> {
  Map<String, dynamic>? index;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final i = await _index();
    if (mounted) setState(() => index = i);
  }

  Future<void> _open(String path, String name) async {
    if (!await File(path).exists()) return toast('The saved copy is missing.');
    final ext = name.split('.').last.toLowerCase();
    if (const {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'}.contains(ext)) {
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImagePreview(File(path), name)));
    } else if (const {'mp4', 'mkv', 'mov', 'webm', '3gp'}.contains(ext)) {
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => VideoScreen(File(path), name)));
    } else {
      final r = await OpenFilex.open(path);
      if (r.type != ResultType.done) toast('Cannot open $name: ${r.message}');
    }
  }

  /// Removes only the copy on this phone; the file stays in Telegram.
  Future<void> _remove(String id) async {
    final i = await _index();
    final entry = i.remove(id);
    if (entry != null) {
      final file = File(entry['path'] as String);
      if (await file.exists()) await file.delete();
    }
    await _save(i);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final entries = index?.entries.toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Offline files')),
      body: entries == null
          ? const Center(child: CircularProgressIndicator())
          : entries.isEmpty
              ? const Center(child: Padding(padding: EdgeInsets.all(32), child: Text('Nothing saved yet. Long-press a file, then choose Save for offline.')))
              : ListView(children: [
                  for (final e in entries)
                    ListTile(
                      leading: Icon(fileIcon(e.value['name'] as String)),
                      title: Text(e.value['name'] as String, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(mb(e.value['size'] as int)),
                      trailing: IconButton(icon: const Icon(Icons.close), tooltip: 'Remove from this phone', onPressed: () => _remove(e.key)),
                      onTap: () => _open(e.value['path'] as String, e.value['name'] as String),
                    ),
                ]),
    );
  }
}
