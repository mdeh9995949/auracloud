import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart' show cloud;
import 'common.dart';
import 'teledrive.dart' show bangla;
import 'video_screen.dart';
import 'video_stream.dart';

// Read-only browsing of the groups and channels the user picks. Nothing is sent, changed or left.

String _t(String en, String bn) => bangla.value ? bn : en;

Future<String> _get(int fileId) async {
  final r = await cloud.td.call(
      {'@type': 'downloadFile', 'file_id': fileId, 'priority': 16, 'offset': 0, 'limit': 0, 'synchronous': true});
  if (r['local']?['is_downloading_completed'] != true) throw StateError('Download not finished');
  return r['local']['path'] as String;
}

class ChatsScreen extends StatefulWidget {
  const ChatsScreen({super.key});
  @override
  State<ChatsScreen> createState() => _ChatsScreenState();
}

class _ChatsScreenState extends State<ChatsScreen> {
  List<Map<String, dynamic>> added = []; // {id, title}
  bool loading = false;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (mounted) {
        setState(() => added = [for (final s in p.getStringList('added_chats') ?? const <String>[]) jsonDecode(s) as Map<String, dynamic>]);
      }
    });
  }

  Future<void> _save() async =>
      (await SharedPreferences.getInstance()).setStringList('added_chats', [for (final c in added) jsonEncode(c)]);

  Future<void> _add() async {
    setState(() => loading = true);
    final found = <Map<String, dynamic>>[];
    try {
      await cloud.ensureOpen();
      try {
        for (var i = 0; i < 50; i++) {
          await cloud.td.call({'@type': 'loadChats', 'chat_list': {'@type': 'chatListMain'}, 'limit': 100});
        }
      } catch (_) {} // an error means everything is loaded
      final all = await cloud.td.call({'@type': 'getChats', 'chat_list': {'@type': 'chatListMain'}, 'limit': 1000});
      for (final id in (all['chat_ids'] as List? ?? const [])) {
        final c = await cloud.td.call({'@type': 'getChat', 'chat_id': id});
        final type = c['type']?['@type'];
        if (type == 'chatTypeSupergroup' || type == 'chatTypeBasicGroup') found.add({'id': id, 'title': c['title']});
      }
    } catch (e) {
      toast('$e');
    }
    if (!mounted) return;
    setState(() => loading = false);
    var query = '';
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, redraw) {
        final list = found.where((c) => '${c['title']}'.toLowerCase().contains(query)).toList();
        return AlertDialog(
          title: TextField(
            decoration: InputDecoration(hintText: _t('Search groups and channels', 'গ্রুপ বা চ্যানেল খুঁজুন')),
            onChanged: (v) => redraw(() => query = v.toLowerCase()),
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView.builder(
              itemCount: list.length,
              itemBuilder: (_, i) => ListTile(title: Text('${list[i]['title']}'), onTap: () => Navigator.pop(ctx, list[i])),
            ),
          ),
        );
      }),
    );
    if (picked == null || !mounted || added.any((c) => c['id'] == picked['id'])) return;
    setState(() => added.add(picked));
    await _save();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(_t('Groups & channels', 'গ্রুপ ও চ্যানেল'))),
        floatingActionButton: FloatingActionButton(onPressed: loading ? null : _add, child: const Icon(Icons.add)),
        body: Column(children: [
          if (loading) const LinearProgressIndicator(),
          if (added.isEmpty)
            Padding(padding: const EdgeInsets.all(32), child: Text(_t('Tap + to add a group or channel.', '+ চেপে গ্রুপ বা চ্যানেল যোগ করুন।'))),
          Expanded(
            child: ListView(children: [
              for (final c in added)
                ListTile(
                  leading: CircleAvatar(child: Text('${c['title']}'.characters.take(1).toString())),
                  title: Text('${c['title']}'),
                  onTap: () => Navigator.of(context)
                      .push(MaterialPageRoute(builder: (_) => ChatMediaScreen(c['id'] as int, '${c['title']}'))),
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: _t('Remove from the app only', 'শুধু অ্যাপ থেকে সরান'),
                    onPressed: () {
                      setState(() => added.remove(c));
                      _save();
                    },
                  ),
                ),
            ]),
          ),
        ]),
      );
}

class _Media {
  final int id, fileId;
  final int? thumbId;
  final bool video;
  _Media(this.id, this.fileId, this.thumbId, this.video);
}

class ChatMediaScreen extends StatefulWidget {
  final int chatId;
  final String title;
  const ChatMediaScreen(this.chatId, this.title, {super.key});
  @override
  State<ChatMediaScreen> createState() => _ChatMediaScreenState();
}

class _ChatMediaScreenState extends State<ChatMediaScreen> {
  final items = <_Media>[];
  final selected = <_Media>{};
  final thumbs = <int, Future<String>>{};
  String kind = 'PhotoAndVideo';
  int from = 0, round = 0;
  bool loading = false, finished = false, protected = false;
  String? busy, error;

  @override
  void initState() {
    super.initState();
    _more();
  }

  void _show(String k) {
    setState(() {
      kind = k;
      round++; // an answer still on its way for the old filter is ignored
      items.clear();
      selected.clear();
      from = 0;
      loading = finished = false;
    });
    _more();
  }

  Future<void> _more() async {
    if (loading || finished) return;
    final mine = round;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      await cloud.ensureOpen();
      final chat = await cloud.td.call({'@type': 'getChat', 'chat_id': widget.chatId});
      protected = chat['has_protected_content'] == true;
      final r = await cloud.td.call({
        '@type': 'searchChatMessages',
        'chat_id': widget.chatId,
        'query': '',
        'from_message_id': from,
        'offset': 0,
        'limit': 60,
        'filter': {'@type': 'searchMessagesFilter$kind'},
      });
      if (mine != round || !mounted) return;
      for (final m in (r['messages'] as List? ?? const [])) {
        final c = m['content'];
        final sizes = c['photo']?['sizes'] as List?;
        if (sizes != null && sizes.isNotEmpty) {
          items.add(_Media(m['id'], sizes.last['photo']['id'], sizes.first['photo']['id'], false));
        } else if (c['video'] != null) {
          final v = c['video'];
          items.add(_Media(m['id'], v['video']['id'], v['thumbnail']?['file']?['id'], true));
        }
      }
      from = r['next_from_message_id'] as int? ?? 0;
      finished = from == 0;
    } catch (e) {
      if (mine == round) error = '$e';
    }
    if (mine == round && mounted) setState(() => loading = false);
  }

  Future<void> _open(_Media m) async {
    try {
      if (!m.video) {
        await Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => _PhotoPages(items.where((i) => !i.video).toList(), m)));
        return;
      }
      final f = await cloud.td.call({'@type': 'getFile', 'file_id': m.fileId});
      final server = await VideoStream.start(m.fileId, f['size'] as int);
      try {
        if (mounted) {
          await Navigator.of(context)
              .push(MaterialPageRoute(builder: (_) => VideoScreen(null, widget.title, stream: server.url)));
        }
      } finally {
        await server.close();
      }
    } catch (e) {
      toast('$e');
    }
  }

  /// Shares the selection, or saves it to the phone gallery.
  Future<void> _export(bool share) async {
    if (share && selected.length > 100) return toast(_t('Share up to 100 at a time', 'একবারে ১০০টি পর্যন্ত Share করুন'));
    if (!share && !(await PhotoManager.requestPermissionExtend()).hasAccess) return;
    final list = selected.toList();
    final files = <XFile>[];
    var done = 0;
    try {
      for (final m in list) {
        if (!mounted) return;
        setState(() => busy = '${done + 1} / ${list.length}');
        final path = await _get(m.fileId);
        if (share) {
          files.add(XFile(path));
        } else {
          final name = 'chat_${widget.chatId.abs()}_${m.id}.${m.video ? 'mp4' : 'jpg'}';
          final AssetEntity? asset = m.video
              ? await PhotoManager.editor.saveVideo(File(path), title: name, relativePath: 'Movies/AuraCloud')
              : await PhotoManager.editor.saveImageWithPath(path, title: name, relativePath: 'Pictures/AuraCloud');
          if (asset != null) {
            // other people's media must not go into the user's own auto-backup
            final p = await SharedPreferences.getInstance();
            await p.reload();
            await p.setStringList('backed_up_ids', {...?p.getStringList('backed_up_ids'), asset.id}.toList());
          }
        }
        done++;
      }
      if (share) {
        await Share.shareXFiles(files);
      } else {
        toast(_t('Saved $done to Gallery', '$done টি গ্যালারিতে সেভ হলো'));
      }
    } catch (e) {
      toast('$e');
    }
    if (mounted) {
      setState(() {
        busy = null;
        selected.clear();
      });
    }
  }

  void _toggle(_Media m) {
    if (protected) {
      toast(_t('This chat does not allow saving or sharing', 'এই চ্যাটে সেভ বা শেয়ার বন্ধ রাখা আছে'));
      return;
    }
    if (busy == null) setState(() => selected.remove(m) || selected.add(m));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: selected.isEmpty
            ? AppBar(title: Text(widget.title))
            : AppBar(
                leading: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(selected.clear)),
                title: Text(busy ?? '${selected.length}'),
                actions: [
                  IconButton(icon: const Icon(Icons.download), onPressed: busy == null ? () => _export(false) : null),
                  IconButton(icon: const Icon(Icons.share), onPressed: busy == null ? () => _export(true) : null),
                ],
              ),
        body: Column(children: [
          Wrap(spacing: 8, children: [
            for (final f in const ['PhotoAndVideo', 'Photo', 'Video'])
              ChoiceChip(
                label: Text(f == 'Photo' ? _t('Photos', 'ছবি') : f == 'Video' ? _t('Videos', 'ভিডিও') : _t('All', 'সব')),
                selected: kind == f,
                onSelected: (_) => _show(f),
              ),
          ]),
          if (loading || busy != null) const LinearProgressIndicator(),
          if (error != null) Padding(padding: const EdgeInsets.all(16), child: Text(error!)),
          Expanded(
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n.metrics.extentAfter < 800 && error == null) _more();
                return false;
              },
              child: GridView.builder(
                padding: const EdgeInsets.all(2),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 3, mainAxisSpacing: 2, crossAxisSpacing: 2),
                itemCount: items.length,
                itemBuilder: (_, i) {
                  final m = items[i];
                  final thumb = m.thumbId;
                  return GestureDetector(
                    onTap: () => selected.isEmpty ? _open(m) : _toggle(m),
                    onLongPress: () => _toggle(m),
                    child: Stack(fit: StackFit.expand, children: [
                      const ColoredBox(color: Colors.white10),
                      if (thumb != null)
                        FutureBuilder<String>(
                          future: thumbs[thumb] ??= _get(thumb),
                          builder: (_, s) => s.hasData ? Image.file(File(s.data!), fit: BoxFit.cover, cacheWidth: 360) : const SizedBox(),
                        ),
                      if (m.video) const Center(child: Icon(Icons.play_circle_outline, size: 36, color: Colors.white)),
                      if (selected.contains(m))
                        const ColoredBox(color: Colors.black45, child: Icon(Icons.check_circle, color: Colors.white)),
                    ]),
                  );
                },
              ),
            ),
          ),
        ]),
      );
}

/// Full-screen photos of a chat: swipe and pinch to zoom.
class _PhotoPages extends StatelessWidget {
  final List<_Media> photos;
  final _Media start;
  _PhotoPages(this.photos, this.start);
  final loads = <int, Future<String>>{};

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(),
        body: PageView.builder(
          controller: PageController(initialPage: photos.indexOf(start)),
          itemCount: photos.length,
          itemBuilder: (_, i) => FutureBuilder<String>(
            future: loads[photos[i].id] ??= _get(photos[i].fileId),
            builder: (_, s) => s.hasData
                ? InteractiveViewer(maxScale: 5, child: Center(child: Image.file(File(s.data!), cacheWidth: 2160)))
                : Center(child: s.hasError ? Text('${s.error}') : const CircularProgressIndicator()),
          ),
        ),
      );
}
