import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import '../main.dart' show cloud, makeAllOffline, openCloudFile, saveToPhone, shareCloudFiles;
import '../services/telegram_cloud.dart';
import 'common.dart';

const _photoExt = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'};
const _maxFullDownload = 10 * 1024 * 1024; // bigger photos without a thumbnail show an icon

/// The date in the file name (camera, screenshot, WhatsApp...), else the upload date.
DateTime _takenAt(CloudFile f) {
  final m = RegExp(r'(20\d{2})[-_]?(0[1-9]|1[0-2])[-_]?(0[1-9]|[12]\d|3[01])').firstMatch(f.name);
  if (m != null) return DateTime(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  final ms = RegExp(r'(?<!\d)1[5-9]\d{11}(?!\d)').firstMatch(f.name);
  if (ms != null) return DateTime.fromMillisecondsSinceEpoch(int.parse(ms[0]!));
  return DateTime.fromMillisecondsSinceEpoch(f.date * 1000);
}

/// All photos from every folder, newest first, grouped by day.
class GalleryScreen extends StatefulWidget {
  const GalleryScreen({super.key});
  @override
  State<GalleryScreen> createState() => _GalleryScreenState();
}

class _GalleryScreenState extends State<GalleryScreen> {
  Map<DateTime, List<CloudFile>> days = {};
  bool loading = true;
  String? error;
  final selected = <int, CloudFile>{}; // by message id
  String? busy; // progress text while sharing or deleting

  void _toggle(CloudFile f) {
    if (busy != null) return;
    final id = f.messageIds.first;
    setState(() => selected.containsKey(id) ? selected.remove(id) : selected[id] = f);
  }

  void _progress(String text) {
    if (mounted) setState(() => busy = text);
  }

  Future<void> _shareSelected() async {
    _progress('Preparing…');
    final ok = await shareCloudFiles(selected.values.toList(), _progress, keep: _paths.values);
    if (mounted) {
      setState(() {
        busy = null;
        if (ok) selected.clear();
      });
    }
  }

  Future<void> _offlineSelected() async {
    _progress('Saving…');
    try {
      await makeAllOffline(selected.values.toList(), _progress);
    } catch (e) {
      toast('Could not save: $e');
    }
    if (mounted) {
      setState(() {
        busy = null;
        selected.clear();
      });
    }
  }

  Future<void> _moveSelected(String box) async {
    if (box == 'phone') {
      _progress('Downloading…');
      try {
        await saveToPhone(selected.values.toList(), _progress);
      } catch (e) {
        toast('Download failed: $e');
      }
      if (mounted) {
        setState(() {
          busy = null;
          selected.clear();
        });
      }
      return;
    }
    try {
      for (final f in selected.values.toList()) {
        await cloud.moveTo(f, box);
      }
      toast(box == 'archive' ? 'Archived' : 'Hidden');
    } catch (e) {
      toast('$e');
    }
    selected.clear();
    await _load();
  }

  Future<void> _deleteSelected() async {
    final files = selected.values.toList();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Move ${files.length} photo${files.length == 1 ? '' : 's'} to Trash?'),
        content: const Text('You can restore them from Settings → Trash.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Move to Trash')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      for (var i = 0; i < files.length; i++) {
        if (mounted) setState(() => busy = 'Deleting ${i + 1} of ${files.length}…');
        await cloud.deleteFile(files[i]);
      }
    } catch (e) {
      toast('Delete failed: $e');
    }
    selected.clear();
    await _load();
    if (mounted) setState(() => busy = null);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final photos = (await cloud.listFiles())
          .where((f) => _photoExt.contains(f.name.split('.').last.toLowerCase()))
          .toList()
        ..sort((a, b) => _takenAt(b).compareTo(_takenAt(a)));
      final grouped = <DateTime, List<CloudFile>>{};
      for (final f in photos) {
        final t = _takenAt(f);
        grouped.putIfAbsent(DateTime(t.year, t.month, t.day), () => []).add(f);
      }
      days = grouped;
      error = null;
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: selected.isEmpty && busy == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && busy == null) setState(selected.clear);
        },
        child: Scaffold(
        appBar: selected.isEmpty
            ? AppBar(title: const Text('Gallery'))
            : AppBar(
                leading: IconButton(icon: const Icon(Icons.close), onPressed: busy == null ? () => setState(selected.clear) : null),
                title: Text(busy ?? '${selected.length} selected'),
                actions: [
                  IconButton(icon: const Icon(Icons.download_for_offline), tooltip: 'Save for offline', onPressed: busy == null ? _offlineSelected : null),
                  IconButton(icon: const Icon(Icons.share), tooltip: 'Share', onPressed: busy == null ? _shareSelected : null),
                  IconButton(icon: const Icon(Icons.delete), tooltip: 'Delete', onPressed: busy == null ? _deleteSelected : null),
                  PopupMenuButton<String>(
                    enabled: busy == null,
                    onSelected: _moveSelected,
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'phone', child: Text('Download to phone')),
                      PopupMenuItem(value: 'archive', child: Text('Archive')),
                      PopupMenuItem(value: 'hidden', child: Text('Hide')),
                    ],
                  ),
                ],
              ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: CustomScrollView(physics: const AlwaysScrollableScrollPhysics(), slivers: [
                  if (error != null || days.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(error == null ? 'No photos yet.' : 'Could not load photos:\n$error'),
                      ),
                    ),
                  for (final day in days.entries) ...[
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
                        child: Text('${day.key.day}/${day.key.month}/${day.key.year}',
                            style: Theme.of(context).textTheme.titleMedium),
                      ),
                    ),
                    SliverGrid(
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3, mainAxisSpacing: 2, crossAxisSpacing: 2),
                      delegate: SliverChildBuilderDelegate(
                        (_, i) {
                          final f = day.value[i];
                          return _Tile(
                            f,
                            key: ValueKey(f.messageIds.first),
                            selected: selected.containsKey(f.messageIds.first),
                            onTap: () => selected.isEmpty ? openCloudFile(context, f) : _toggle(f),
                            onLongPress: () => _toggle(f),
                          );
                        },
                        childCount: day.value.length,
                      ),
                    ),
                  ],
                ]),
              ),
      ),
      );
}

final _paths = <int, String>{}; // message id -> local picture, kept while the app runs
int _running = 0;
final _waiting = <Completer<void>>[];

/// The small Telegram thumbnail if there is one, else the photo itself.
Future<String?> _picture(CloudFile f) async {
  await cloud.ensureOpen();
  final m = await cloud.td.call({'@type': 'getMessage', 'chat_id': cloud.chatId, 'message_id': f.messageIds.first});
  final thumb = m['content']?['document']?['thumbnail']?['file']?['id'];
  if (thumb != null) {
    final r = await cloud.td.call(
        {'@type': 'downloadFile', 'file_id': thumb, 'priority': 8, 'offset': 0, 'limit': 0, 'synchronous': true});
    final path = r['local']?['path'] as String?;
    if (path != null && path.isNotEmpty) return path;
  }
  if (f.fileIds.length > 1 || f.size > _maxFullDownload) return null;
  return (await cloud.download(f)).path;
}

class _Tile extends StatefulWidget {
  final CloudFile file;
  final bool selected;
  final VoidCallback onTap, onLongPress;
  const _Tile(this.file, {super.key, required this.selected, required this.onTap, required this.onLongPress});
  @override
  State<_Tile> createState() => _TileState();
}

class _TileState extends State<_Tile> {
  String? path;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    path = _paths[widget.file.messageIds.first];
    if (path != null && !File(path!).existsSync()) path = null;
    if (path == null) _fetch();
  }

  Future<void> _fetch() async {
    // At most 3 downloads at a time.
    if (_running >= 3) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    } else {
      _running++;
    }
    try {
      if (!mounted) return; // scrolled away while waiting
      final p = await _picture(widget.file);
      if (p != null) _paths[widget.file.messageIds.first] = p;
      if (mounted) setState(() => p == null ? failed = true : path = p);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      // Hand the slot to the newest waiting tile (the one on screen now).
      if (_waiting.isNotEmpty) {
        _waiting.removeLast().complete();
      } else {
        _running--;
      }
    }
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        child: Stack(fit: StackFit.expand, children: [
          ColoredBox(
            color: Colors.white10,
            child: path != null
                ? Image.file(File(path!), fit: BoxFit.cover, cacheWidth: 360,
                    errorBuilder: (_, __, ___) => const Icon(Icons.broken_image))
                : Center(child: Icon(failed ? Icons.broken_image : Icons.image)),
          ),
          if (widget.selected)
            const ColoredBox(
              color: Colors.black45,
              child: Align(alignment: Alignment.topRight, child: Padding(padding: EdgeInsets.all(4), child: Icon(Icons.check_circle, color: Colors.white))),
            ),
        ]),
      );
}
