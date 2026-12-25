import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import '../main.dart' show ImagePreview, cloud, fileIcon, shareLocalFile;
import 'common.dart';

// Read-only view of TeleDrive's channel. Nothing here sends, edits or deletes messages.
//
// Caption: "td1:" + JSON. n name, p folder path, fid folder id, m mime, s size, mt modified,
// hd hidden, ar archived, fv favorite, tr trashed, e encrypted, pc/pi split parts.
// Folders: the newest "#teledrive-folders" document; its "co" list replaces old captions.

class _Item {
  final String id, name, folder, mime;
  final int size, modified, parts;
  final bool favorite;
  int? thumbId;
  final fileIds = <int, int>{}; // part index -> TDLib file id
  _Item(this.id, this.name, this.folder, this.mime, this.size, this.modified, this.parts, this.favorite);
  bool get complete => fileIds.length >= parts;
}

class _Drive {
  final items = <_Item>[];
  final byId = <String, _Item>{};
  final waitingParts = <String, Map<int, int>>{}; // parts seen before part 0
  final folders = <String, Map<String, dynamic>>{};
  final overrides = <int, String>{};
  final privatePaths = <String>{};
  int? chatId;
  int fromId = 0, locked = 0;
  bool finished = false;
}

_Drive _drive = _Drive(); // kept while the app runs; the refresh button reads again

bool _marked(Map<String, dynamic> m) => m['hd'] == true || m['ar'] == true || m['tr'] != null;

/// True if the folder or any parent is hidden, archived or trashed.
bool _private(String? id) {
  for (var depth = 0; id != null && depth < 64; depth++) {
    final f = _drive.folders[id];
    if (f == null) return false;
    if (_marked(f)) return true;
    id = f['p'] as String?;
  }
  return false;
}

String _pathOf(String? id) {
  final names = <String>[];
  for (var depth = 0; id != null && depth < 64; depth++) {
    final f = _drive.folders[id];
    if (f == null) break;
    names.insert(0, f['n'] as String);
    id = f['p'] as String?;
  }
  return names.join('/');
}

String _trim(String path) => path.split('/').where((s) => s.isNotEmpty).join('/');

Future<String> _download(int fileId) async {
  final r = await cloud.td.call(
      {'@type': 'downloadFile', 'file_id': fileId, 'priority': 16, 'offset': 0, 'limit': 0, 'synchronous': true});
  final path = r['local']?['path'] as String?;
  if (path == null || path.isEmpty) throw StateError('Download failed');
  return path;
}

class TeleDriveScreen extends StatefulWidget {
  const TeleDriveScreen({super.key});
  @override
  State<TeleDriveScreen> createState() => _TeleDriveScreenState();
}

class _TeleDriveScreenState extends State<TeleDriveScreen> {
  final thumbs = <int, Future<String>>{};
  String folder = '';
  bool favoritesOnly = false, loading = false;
  String? error;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _findChannel() async {
    await cloud.ensureOpen();
    for (final method in ['searchChats', 'searchChatsOnServer']) {
      final found = await cloud.td.call({'@type': method, 'query': 'TeleDrive', 'limit': 20});
      for (final id in (found['chat_ids'] as List? ?? const [])) {
        final c = await cloud.td.call({'@type': 'getChat', 'chat_id': id});
        if (c['title'] == 'TeleDrive' && c['type']?['is_channel'] == true) {
          _drive.chatId = id as int;
          return;
        }
      }
    }
    throw StateError('No channel named "TeleDrive" was found.');
  }

  /// Must succeed before any file is listed, or hidden folders could show.
  Future<void> _loadFolders() async {
    final r = await cloud.td.call({
      '@type': 'searchChatMessages',
      'chat_id': _drive.chatId,
      'query': '#teledrive-folders',
      'from_message_id': 0,
      'offset': 0,
      'limit': 20,
      'filter': {'@type': 'searchMessagesFilterEmpty'},
    });
    Map<String, dynamic>? newest;
    for (final m in (r['messages'] as List? ?? const [])) {
      if (m['content']?['document'] == null) continue;
      if (newest == null || (m['id'] as int) > (newest['id'] as int)) newest = m as Map<String, dynamic>;
    }
    if (newest == null) throw StateError('TeleDrive folder information was not found, so nothing is shown.');
    final path = await _download(newest['content']['document']['document']['id'] as int);
    final state = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    for (final f in (state['f'] as List? ?? const [])) {
      _drive.folders[f['id'] as String] = f as Map<String, dynamic>;
    }
    for (final o in (state['co'] as List? ?? const [])) {
      _drive.overrides[o['m'] as int] = o['c'] as String;
    }
    for (final id in _drive.folders.keys) {
      if (_private(id)) _drive.privatePaths.add(_pathOf(id));
    }
  }

  Future<void> _scan() async {
    if (loading || _drive.finished) return;
    setState(() {
      loading = true;
      error = null;
    });
    final drive = _drive;
    try {
      if (drive.chatId == null) await _findChannel();
      if (drive.folders.isEmpty) await _loadFolders();
      while (!drive.finished && mounted) {
        final r = await cloud.td.call({
          '@type': 'getChatHistory',
          'chat_id': drive.chatId,
          'from_message_id': drive.fromId,
          'offset': 0,
          'limit': 100,
          'only_local': false,
        });
        final messages = r['messages'] as List? ?? const [];
        if (messages.isEmpty) drive.finished = true;
        for (final m in messages) {
          drive.fromId = m['id'] as int;
          _add(m as Map<String, dynamic>);
        }
        if (mounted) setState(() {});
      }
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  void _add(Map<String, dynamic> message) {
    final content = message['content'];
    final caption = _drive.overrides[message['id']] ?? content?['caption']?['text'] as String?;
    if (caption == null) return;
    if (caption.startsWith('tde1:') || caption.startsWith('tdk1:')) {
      _drive.locked++;
      return;
    }
    if (!caption.startsWith('td1:')) return;
    Map<String, dynamic>? media;
    var kind = '';
    for (final k in ['document', 'video', 'audio', 'animation']) {
      if (content[k] != null) {
        media = content[k] as Map<String, dynamic>;
        kind = k;
      }
    }
    if (media == null) return;
    try {
      final meta = jsonDecode(caption.substring(4)) as Map<String, dynamic>;
      if (meta['e'] == true) {
        _drive.locked++;
        return;
      }
      final id = meta['id'] as String;
      final count = meta['pc'] as int? ?? 0;
      final parts = count > 1 ? count : 1;
      final index = parts > 1 ? meta['pi'] as int? ?? 0 : 0;
      final fileId = media[kind]['id'] as int;
      final known = _drive.byId[id];
      if (index > 0) {
        if (known != null) {
          known.fileIds[index] = fileId;
        } else {
          (_drive.waitingParts[id] ??= {})[index] = fileId;
        }
        return;
      }
      if (known != null || _marked(meta)) return;
      final folderId = meta['fid'] as String?;
      final path = _drive.folders.containsKey(folderId) ? _pathOf(folderId) : _trim(meta['p'] as String? ?? '');
      if (_private(folderId) || _drive.privatePaths.any((p) => path == p || path.startsWith('$p/'))) return;
      final item = _Item(id, meta['n'] as String, path, meta['m'] as String? ?? '', meta['s'] as int? ?? 0,
          meta['mt'] as int? ?? 0, parts, meta['fv'] == true)
        ..thumbId = media['thumbnail']?['file']?['id'] as int?
        ..fileIds[0] = fileId
        ..fileIds.addAll(_drive.waitingParts.remove(id) ?? {});
      _drive.byId[id] = item;
      _drive.items.add(item);
    } catch (_) {} // not a caption this app understands
  }

  Future<File> _fetch(_Item item) async {
    if (!item.complete) throw StateError('Not all parts have been found yet');
    if (item.parts == 1) return File(await _download(item.fileIds[0]!));
    final out = File('${(await getTemporaryDirectory()).path}/td_${item.id}_${item.name.replaceAll('/', '_')}');
    final sink = out.openWrite();
    try {
      for (var i = 0; i < item.parts; i++) {
        await sink.addStream(File(await _download(item.fileIds[i]!)).openRead());
      }
    } finally {
      await sink.close();
    }
    return out;
  }

  Future<void> _open(_Item item, {bool share = false}) async {
    toast('Downloading ${item.name}…');
    try {
      final file = await _fetch(item);
      if (share) {
        await shareLocalFile(file, item.name);
      } else if (item.mime.startsWith('image/')) {
        if (!mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImagePreview(file, item.name)));
      } else {
        final r = await OpenFilex.open(file.path, type: item.mime.isEmpty ? null : item.mime);
        if (r.type != ResultType.done) toast('Cannot open: ${r.message}');
      }
    } catch (e) {
      toast('Could not open: $e');
    }
  }

  Widget _leading(_Item item) {
    final thumb = item.thumbId;
    if (thumb == null) return Icon(fileIcon(item.name));
    return SizedBox.square(
      dimension: 52,
      child: FutureBuilder<String>(
        future: thumbs[thumb] ??= _download(thumb),
        builder: (_, s) => s.hasData ? Image.file(File(s.data!), fit: BoxFit.cover, cacheWidth: 120) : Icon(fileIcon(item.name)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final subfolders = <String, int>{};
    final files = <_Item>[];
    final prefix = folder.isEmpty ? '' : '$folder/';
    for (final item in _drive.items) {
      if (favoritesOnly) {
        if (item.favorite) files.add(item);
      } else if (item.folder == folder) {
        files.add(item);
      } else if (item.folder.startsWith(prefix)) {
        final next = item.folder.substring(prefix.length).split('/').first;
        subfolders[next] = (subfolders[next] ?? 0) + 1;
      }
    }
    final names = subfolders.keys.toList()..sort();
    return PopScope(
      canPop: folder.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => folder = folder.contains('/') ? folder.substring(0, folder.lastIndexOf('/')) : '');
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(favoritesOnly ? 'Favorites' : folder.isEmpty ? 'TeleDrive' : folder.split('/').last),
          actions: [
            IconButton(
              icon: Icon(favoritesOnly ? Icons.star : Icons.star_border),
              tooltip: 'Favorites',
              onPressed: () => setState(() => favoritesOnly = !favoritesOnly),
            ),
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Read again',
              onPressed: loading
                  ? null
                  : () {
                      _drive = _Drive();
                      _scan();
                    },
            ),
          ],
        ),
        body: Column(children: [
          if (loading) const LinearProgressIndicator(),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(error ??
                '${_drive.items.length} files${loading ? ' · still reading…' : ''}'
                    '${_drive.locked == 0 ? '' : ' · ${_drive.locked} encrypted, not shown'}'),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: names.length + files.length,
              itemBuilder: (_, i) {
                if (i < names.length) {
                  return ListTile(
                    leading: const Icon(Icons.folder),
                    title: Text(names[i]),
                    trailing: Text('${subfolders[names[i]]}'),
                    onTap: () => setState(() => folder = '$prefix${names[i]}'),
                  );
                }
                final item = files[i - names.length];
                return ListTile(
                  leading: _leading(item),
                  title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(mb(item.size)),
                  trailing: IconButton(icon: const Icon(Icons.share), onPressed: () => _open(item, share: true)),
                  onTap: () => _open(item),
                );
              },
            ),
          ),
        ]),
      ),
    );
  }
}
