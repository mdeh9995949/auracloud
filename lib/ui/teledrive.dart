import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import '../main.dart' show ImagePreview, cloud, fileIcon, shareLocalFile;
import 'common.dart';

// Read-only view of the files TeleDrive keeps in its channel. Nothing here edits or deletes.

/// Keys of an ordinary TeleDrive file. Captions with any other key carry extra marks
/// (possibly hidden, trashed or split files), so those are left out.
const _plainKeys = {'id', 'n', 'p', 'fid', 'm', 's', 'h', 'ct', 'mt', 'w', 'ht', 'd'};

class _Item {
  final String name, folder, mime;
  final int size, date, fileId;
  final int? thumbId;
  _Item(this.name, this.folder, this.mime, this.size, this.date, this.fileId, this.thumbId);
}

class TeleDriveScreen extends StatefulWidget {
  const TeleDriveScreen({super.key});
  @override
  State<TeleDriveScreen> createState() => _TeleDriveScreenState();
}

class _TeleDriveScreenState extends State<TeleDriveScreen> {
  final items = <_Item>[];
  final thumbs = <int, Future<String>>{}; // one download per thumbnail
  int? chatId;
  int fromId = 0, leftOut = 0;
  bool loading = false, finished = false;
  String? error;

  @override
  void initState() {
    super.initState();
    _more();
  }

  Future<int> _findChannel() async {
    await cloud.ensureOpen();
    for (final method in ['searchChats', 'searchChatsOnServer']) {
      final found = await cloud.td.call({'@type': method, 'query': 'TeleDrive', 'limit': 20});
      for (final id in (found['chat_ids'] as List? ?? const [])) {
        final c = await cloud.td.call({'@type': 'getChat', 'chat_id': id});
        if (c['title'] == 'TeleDrive' && c['type']?['is_channel'] == true) return id as int;
      }
    }
    throw StateError('No channel named "TeleDrive" was found.');
  }

  /// Reads older messages until there are about 60 more files.
  Future<void> _more() async {
    if (loading || finished) return;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      chatId ??= await _findChannel();
      final target = items.length + 60;
      while (items.length < target && !finished && mounted) {
        final r = await cloud.td.call({
          '@type': 'getChatHistory',
          'chat_id': chatId,
          'from_message_id': fromId,
          'offset': 0,
          'limit': 100,
          'only_local': false,
        });
        final messages = r['messages'] as List? ?? const [];
        if (messages.isEmpty) {
          finished = true;
          break;
        }
        for (final m in messages) {
          fromId = m['id'] as int;
          _add(m['content']);
        }
      }
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  void _add(dynamic content) {
    final caption = content?['caption']?['text'] as String?;
    if (caption == null || !caption.startsWith('td1:')) return;
    try {
      final meta = jsonDecode(caption.substring(4)) as Map<String, dynamic>;
      if (meta.keys.any((k) => !_plainKeys.contains(k))) {
        leftOut++;
        return;
      }
      for (final kind in ['document', 'video', 'audio', 'animation']) {
        final media = content[kind];
        if (media == null) continue;
        items.add(_Item(
          meta['n'] as String,
          meta['p'] as String? ?? '',
          meta['m'] as String? ?? '',
          meta['s'] as int? ?? 0,
          meta['mt'] as int? ?? 0,
          media[kind]['id'] as int,
          media['thumbnail']?['file']?['id'] as int?,
        ));
        return;
      }
    } catch (_) {
      leftOut++; // a caption this app cannot read
    }
  }

  Future<String> _download(int fileId) async {
    final r = await cloud.td.call(
        {'@type': 'downloadFile', 'file_id': fileId, 'priority': 16, 'offset': 0, 'limit': 0, 'synchronous': true});
    final path = r['local']?['path'] as String?;
    if (path == null || path.isEmpty) throw StateError('Download failed');
    return path;
  }

  Future<void> _open(_Item item, {bool share = false}) async {
    toast('Downloading ${item.name}…');
    try {
      final file = File(await _download(item.fileId));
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

  String _day(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.day}/${t.month}/${t.year}';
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
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text('TeleDrive · ${items.length}')),
        body: ListView.builder(
          itemCount: items.length + 1,
          itemBuilder: (_, i) {
            if (i < items.length) {
              final item = items[i];
              return ListTile(
                leading: _leading(item),
                title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('${mb(item.size)} · ${_day(item.date)} · ${item.folder}', maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: IconButton(icon: const Icon(Icons.share), onPressed: () => _open(item, share: true)),
                onTap: () => _open(item),
              );
            }
            return Padding(
              padding: const EdgeInsets.all(20),
              child: Column(children: [
                if (error != null) Text(error!, textAlign: TextAlign.center),
                if (leftOut > 0) Text('$leftOut files with extra marks are not shown.'),
                const SizedBox(height: 8),
                if (loading)
                  const CircularProgressIndicator()
                else if (finished)
                  const Text('No more files.')
                else
                  FilledButton(onPressed: _more, child: const Text('Load more')),
              ]),
            );
          },
        ),
      );
}
