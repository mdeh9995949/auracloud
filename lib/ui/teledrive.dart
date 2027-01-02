import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart' show HistoryScreen, ImagePreview, SettingsScreen, cloud, fileIcon, shareLocalFile;
import '../services/backup_service.dart';
import '../services/drive_upload.dart';
import '../services/security_service.dart';
import '../services/telegram_cloud.dart';
import 'audio_screen.dart';
import 'chats_screen.dart';
import 'common.dart';
import 'mascot.dart';
import 'offline.dart';
import 'video_screen.dart';
import 'video_stream.dart';

// The main page: the storage channel (TeleDrive's format). It adds files and changes the marks in
// captions (favorite, archive, hidden, trash), which can all be undone. The only thing that deletes
// messages is "Delete forever" on files already in the Trash.
//
// Caption: "td1:" + JSON. n name, p folder path, fid folder id, m mime, s size, mt modified,
// hd hidden, ar archived, fv favorite, tr trashed, e encrypted, pc/pi split parts.
// Folders: the newest "#teledrive-folders" document; its "co" list replaces old captions.

class _Item {
  final String id, mime;
  String name, path;
  String? folderId;
  final int size, modified, parts;
  bool favorite, hidden, archived;
  String? hash; // of the content, when the caption has one
  int? trashed;
  final Map<int, int> messages; // part index -> message id
  _Item(this.id, this.name, this.path, this.folderId, this.mime, this.size, this.modified, this.parts,
      this.favorite, this.messages, {this.hidden = false, this.archived = false, this.trashed});
  /// The one place the file is listed: '' (normal), 'ar', 'hd' or 'tr'.
  String get box => trashed != null ? 'tr' : hidden ? 'hd' : archived ? 'ar' : '';
  bool get complete => messages.length >= parts;
  bool get isMedia => mime.startsWith('image/') || mime.startsWith('video/');
  /// The folder's current name if it is known, else the path stored with the file.
  String get folder => _drive.folders.containsKey(folderId) ? _pathOf(folderId) : path;

  Map<String, dynamic> toJson() => {
        'i': id, 'n': name, 'p': path, 'f': folderId, 'm': mime, 's': size, 't': modified, 'c': parts,
        'v': favorite, 'hd': hidden, 'ar': archived, 'tr': trashed, 'h': hash, 'x': {for (final e in messages.entries) '${e.key}': e.value},
      };
  static _Item fromJson(Map<String, dynamic> j) => _Item(j['i'], j['n'], j['p'], j['f'], j['m'], j['s'], j['t'], j['c'],
      j['v'], {for (final e in (j['x'] as Map).entries) int.parse(e.key as String): e.value as int},
      hidden: j['hd'] ?? false, archived: j['ar'] ?? false, trashed: j['tr'])
    ..hash = j['h'];
}

class _Drive {
  final byId = <String, _Item>{};
  final waitingParts = <String, Map<int, int>>{}; // parts seen before part 0
  final folders = <String, Map<String, dynamic>>{};
  final overrides = <int, String>{};
  final privatePaths = <String>{};
  final skipped = <List<Object>>[]; // [name, size, modified] of trashed or hidden files
  int? chatId;
  int oldest = 0, newest = 0, locked = 0;
  bool finished = false, restored = false;

  Future<File> get _file async => File('${(await getApplicationDocumentsDirectory()).path}/drive_index.json');

  Future<void> save() async {
    final data = jsonEncode({
      'ver': 2, 'marks': 2, 'skipped': skipped, 'chat': chatId, 'oldest': oldest, 'newest': newest, 'locked': locked, 'finished': finished,
      'folders': folders.values.toList(),
      'co': [for (final e in overrides.entries) {'m': e.key, 'c': e.value}],
      'items': [for (final i in byId.values) i.toJson()],
      'waiting': {for (final e in waitingParts.entries) e.key: {for (final p in e.value.entries) '${p.key}': p.value}},
    });
    final file = await _file;
    final temp = await File('${file.path}.tmp').writeAsString(data, flush: true);
    await temp.rename(file.path);
  }

  Future<void> restore() async {
    if (restored) return;
    restored = true;
    try {
      final j = jsonDecode(await (await _file).readAsString()) as Map<String, dynamic>;
      if (j['ver'] != 2 || j['marks'] != 2) return; // an older list: read the channel once more
      skipped.addAll([for (final s in j['skipped'] as List) (s as List).cast<Object>()]);
      setFolders(j['folders'] as List, j['co'] as List);
      for (final i in j['items'] as List) {
        final item = _Item.fromJson(i as Map<String, dynamic>);
        byId[item.id] = item;
      }
      for (final e in (j['waiting'] as Map).entries) {
        waitingParts[e.key as String] = {for (final p in (e.value as Map).entries) int.parse(p.key as String): p.value as int};
      }
      chatId = j['chat'];
      oldest = j['oldest'];
      newest = j['newest'];
      locked = j['locked'];
      finished = j['finished'];
    } catch (_) {} // no saved list yet, or an unreadable one: read the channel again
  }

  void setFolders(List list, List captions) {
    folders.clear();
    overrides.clear();
    privatePaths.clear();
    for (final f in list) {
      folders[f['id'] as String] = f as Map<String, dynamic>;
    }
    for (final o in captions) {
      overrides[o['m'] as int] = o['c'] as String;
    }
    for (final id in folders.keys) {
      if (_private(id)) privatePaths.add(_pathOf(id));
    }
  }

  Future<void> forget() async {
    final file = await _file;
    if (await file.exists()) await file.delete();
  }
}

_Drive _drive = _Drive();

bool _visible(_Item i) =>
    !_private(i.folderId) && !_drive.privatePaths.any((p) => i.folder == p || i.folder.startsWith('$p/'));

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
  if (path == null || path.isEmpty || r['local']?['is_downloading_completed'] != true) {
    throw StateError('Download not finished');
  }
  return path;
}

/// File and thumbnail ids of a message, looked up when needed.
final _media = <int, Future<({int file, int? thumb})>>{};

Map<String, dynamic>? _mediaOf(dynamic content) {
  for (final k in ['document', 'video', 'audio', 'animation']) {
    final m = content?[k];
    if (m != null) return {'file': m[k]['id'], 'thumb': m['thumbnail']?['file']?['id']};
  }
  return null;
}

Future<({int file, int? thumb})> _lookup(int messageId) => _media[messageId] ??= () async {
      await cloud.ensureOpen();
      final m = await cloud.td.call({'@type': 'getMessage', 'chat_id': _drive.chatId, 'message_id': messageId});
      final media = _mediaOf(m['content']);
      if (media == null) throw StateError('This file is no longer in the channel');
      return (file: media['file'] as int, thumb: media['thumb'] as int?);
    }();

final _thumbs = <int, Future<String?>>{};

Future<String?> _thumbnail(_Item item) => _thumbs[item.messages[0]!] ??= () async {
      final message = item.messages[0]!;
      try {
        final thumb = (await _lookup(message)).thumb;
        return thumb == null ? null : await _download(thumb);
      } catch (_) {
        _thumbs.remove(message);
        _media.remove(message);
        return null;
      }
    }();

/// Bangla or English, shared by the main page and Settings.
final bangla = ValueNotifier(false);

const _bn = {
  'Home': 'হোম', 'Files': 'ফাইল', 'Gallery': 'গ্যালারি', 'Settings': 'সেটিংস', 'Recent': 'সাম্প্রতিক',
  'Storage': 'স্টোরেজ', 'files': 'টি ফাইল', 'Updating…': 'আপডেট হচ্ছে…',
  'Photos': 'ছবি', 'Videos': 'ভিডিও', 'Audio': 'অডিও', 'Documents': 'ডকুমেন্ট', 'Apps': 'অ্যাপ',
  'Archives': 'আর্কাইভ ফাইল', 'Other files': 'অন্যান্য ফাইল',
  'Favorites': 'পছন্দের ফাইল', 'Files you starred': 'আপনার তারা দেওয়া ফাইল',
  'Offline files': 'অফলাইন ফাইল', 'Open without internet': 'ইন্টারনেট ছাড়াই খুলুন',
  'Archive': 'আর্কাইভ', 'Kept out of the main lists': 'মূল তালিকা থেকে সরিয়ে রাখা',
  'Hidden': 'লুকানো', 'Only visible here': 'শুধু এখানেই দেখা যায়',
  'Transfer history': 'আপলোড-ডাউনলোডের তালিকা', 'Uploads and downloads': 'আপলোড ও ডাউনলোড',
  'Trash': 'ট্র্যাশ', 'Restore or delete forever': 'ফেরত আনুন বা চিরতরে মুছুন',
  'Back up now': 'এখনই ব্যাকআপ', 'What is not backed up?': 'কী ব্যাকআপ হয়নি?',
  'Recently added': 'সম্প্রতি যোগ হওয়া', 'Large files': 'বড় ফাইল', 'Biggest folders': 'বড় ফোল্ডার',
  'By year': 'বছর অনুযায়ী', 'Shuffle slideshow': 'এলোমেলো স্লাইডশো',
  'Ask before big downloads': 'বড় ডাউনলোডের আগে জিজ্ঞেস করো', 'Filter by type': 'ধরন অনুযায়ী',
  'Go to month': 'মাসে যান', 'Find duplicates': 'ডুপ্লিকেট খুঁজুন', 'Sort by…': 'সাজান…',
  'Free up space': 'জায়গা খালি করুন', 'Read everything again': 'সব আবার পড়ুন',
  'Select all': 'সব সিলেক্ট', 'Select range': 'মাঝের সব সিলেক্ট',
  'Selection details': 'সিলেক্ট করার হিসাব', 'Download to phone': 'ফোনে ডাউনলোড',
  'Save for offline': 'অফলাইনে রাখুন', 'Rename': 'নাম বদলান', 'Move to folder': 'ফোল্ডারে সরান',
  'Hide': 'লুকান', 'All': 'সব', 'Albums': 'অ্যালবাম', 'items': 'টি', 'Most items': 'বেশি ফাইল আগে', 'Newest': 'নতুন আগে', 'Save a copy to…': 'ফোনের ফোল্ডারে কপি করুন…',
  'Cancel': 'বাতিল', 'Start': 'শুরু', 'Save': 'সেভ', 'Close': 'বন্ধ', 'Download': 'ডাউনলোড',
  'Move to Trash': 'ট্র্যাশে সরান', 'Delete forever': 'চিরতরে মুছুন', 'Rename folder': 'ফোল্ডারের নাম বদলান',
  'Rename file': 'ফাইলের নাম বদলান', 'New folder name': 'নতুন ফোল্ডারের নাম', '➕ New folder…': '➕ নতুন ফোল্ডার…',
  'Move to': 'কোথায় সরাবেন', 'Move folder into': 'ফোল্ডারটি কোথায় সরাবেন',
  'You can restore them from the Trash. Nothing is deleted from the channel.': 'ট্র্যাশ থেকে ফেরত আনা যাবে। চ্যানেল থেকে কিছু মুছবে না।',
  'Newest first': 'নতুন আগে', 'Oldest first': 'পুরোনো আগে', 'Name': 'নাম অনুযায়ী', 'Largest first': 'বড় আগে',
  'Pin to the top': 'উপরে পিন করুন', 'Unpin folder': 'পিন সরান', 'Folder details': 'ফোল্ডারের হিসাব',
  'Open and select its files': 'খুলে ফাইল সিলেক্ট করুন ', 'Move folder into…': 'ফোল্ডার সরান…',
  'On this day': 'আজকের এই দিনে', 'Pinned folders': 'পিন করা ফোল্ডার', 'Press back again to exit': 'বের হতে আবার ব্যাক চাপুন',
  'Today': 'আজ', 'Yesterday': 'গতকাল', 'Good morning': 'সুপ্রভাত', 'Good afternoon': 'শুভ অপরাহ্ন',
  'Good evening': 'শুভ সন্ধ্যা', 'Good night': 'শুভ রাত্রি', 'No backup yet': 'এখনো ব্যাকআপ হয়নি',
  'Last backup': 'শেষ ব্যাকআপ', 'Back up': 'ব্যাকআপ',
  'Auto-backup albums': 'অটো ব্যাকআপ অ্যালবাম',
  'Runs in the background on Wi-Fi. Each album goes into a folder of its own name.': 'Wi-Fi-তে পেছনে চলে। প্রতিটি অ্যালবাম নিজের নামের ফোল্ডারে যায়।',
  'Photo access is off': 'ছবি দেখার অনুমতি বন্ধ', 'Open settings': 'সেটিংস খুলুন',
  'Back up everything again': 'সব আবার ব্যাকআপ করুন', 'Use this if files were deleted from the cloud': 'ক্লাউড থেকে ফাইল মুছে গেলে ব্যবহার করুন',
  'Mascot': 'মাসকট', 'Colors, face and motion': 'রং, মুখ ও নড়াচড়া',
  'Change PIN': 'PIN বদলান', 'Set PIN': 'PIN সেট করুন', 'Remove PIN': 'PIN সরান',
  'Fingerprint unlock is offered once a PIN exists': 'PIN থাকলে আঙুলের ছাপ দিয়েও খোলা যায়',
  'Old group files': 'পুরোনো গ্রুপের ফাইল', 'Files saved before the channel': 'চ্যানেলের আগে রাখা ফাইল',
  'Clear cache': 'ক্যাশ পরিষ্কার', 'Temporary files and Telegram download cache': 'অস্থায়ী ফাইল ও ডাউনলোডের ক্যাশ',
  'Auto-backup on mobile data': 'মোবাইল ডেটাতেও অটো ব্যাকআপ', 'Off: Wi-Fi only': 'বন্ধ থাকলে শুধু Wi-Fi',
  'Auto-backup only while charging': 'শুধু চার্জের সময় অটো ব্যাকআপ',
  'Theme': 'থিম', 'Same as phone': 'ফোনের মতো', 'Light': 'আলো', 'Dark': 'অন্ধকার',
};

/// The text in the chosen language.
String tr(String english) => bangla.value ? _bn[english] ?? english : english;

class DriveHome extends StatefulWidget {
  const DriveHome({super.key});
  @override
  State<DriveHome> createState() => _DriveHomeState();
}

class _DriveHomeState extends State<DriveHome> with WidgetsBindingObserver {
  DateTime synced = DateTime.now();

  /// Coming back to the app picks up files added meanwhile (e.g. by the background backup).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // if the app is closed now, the backup still carries on
    if (state == AppLifecycleState.paused) continueInBackground().catchError((_) {});
    if (state == AppLifecycleState.resumed &&
        !loading &&
        uploading == null &&
        DateTime.now().difference(synced).inMinutes >= 2) {
      synced = DateTime.now();
      _sync();
    }
  }

  /// A copy of any file (PDF, APK, ZIP...) wherever the user chooses on the phone.
  Future<void> _saveCopy() async {
    if (selected.length != 1) return;
    final item = _chosen.first;
    if (item.size > 300 * 1024 * 1024) {
      toast('Files over 300 MB cannot be copied out this way yet');
      return;
    }
    try {
      final file = await _fetchShowingProgress(item);
      if (file == null) return;
      final saved = await FilePicker.platform.saveFile(fileName: item.name, bytes: await file.readAsBytes());
      if (saved != null) toast('Saved ${item.name}');
    } catch (e) {
      toast('Could not save: $e');
    }
    if (mounted) setState(selected.clear);
  }

  String folder = '';
  int tab = 0;
  bool favoritesOnly = false, loading = false;
  String? error;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (!mounted) return;
      setState(() {
        grid = p.getBool('drive_grid') ?? false;
        columns = p.getInt('drive_cols') ?? 3;
        pins = (p.getStringList('drive_pins') ?? const []).toSet();
        tab = p.getInt('drive_tab2') ?? 2; // 0 files, 1 photos, 2 home
        sortBy = p.getString('drive_sort') ?? 'new';
        byMonth = p.getBool('drive_by_month') ?? false;
        askLarge = p.getBool('drive_ask_large') ?? true;
        bangla.value = p.getBool('lang_bn') ?? false;
        albumSort = p.getString('album_sort') ?? 'count';
        limitCache = p.getBool('drive_limit_cache') ?? true;
        _trimCache();
        colors = {
          for (final line in p.getStringList('folder_colors') ?? const <String>[])
            line.split('\t').first: int.parse(line.split('\t').last),
        };
      });
    });
    backingUp = BackupService.status.value.running;
    BackupService.status.addListener(_backupChanged);
    bangla.addListener(_relabel);
    WidgetsBinding.instance.addObserver(this);
    _shareChannel.setMethodCallHandler((call) async {
      if (call.method == 'shared') await _takeShared();
    });
    _takeShared();
    _sync().then((_) => _offerResume());
  }

  @override
  void dispose() {
    BackupService.status.removeListener(_backupChanged);
    bangla.removeListener(_relabel);
    dragTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _shareChannel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<bool> _isStorage(int chatId, {required bool marker}) async {
    final c = await cloud.td.call({'@type': 'getChat', 'chat_id': chatId});
    final type = c['type'];
    if (type?['@type'] != 'chatTypeSupergroup' || type['is_channel'] != true) return false;
    if (!marker) return true;
    final group = await cloud.td.call({'@type': 'getSupergroup', 'supergroup_id': type['supergroup_id']});
    if (group['status']?['@type'] != 'chatMemberStatusCreator') return false;
    final full = await cloud.td.call({'@type': 'getSupergroupFullInfo', 'supergroup_id': type['supergroup_id']});
    return (full['description'] as String? ?? '').contains('#teledrive-storage');
  }

  /// Found by its description, so the channel can be renamed.
  Future<void> _findChannel() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = _drive.chatId ?? prefs.getInt('drive_chat_id');
    if (saved != null) {
      try {
        if (await _isStorage(saved, marker: false)) {
          _drive.chatId = saved;
          return;
        }
      } catch (_) {}
    }
    try {
      for (var i = 0; i < 50; i++) {
        await cloud.td.call({'@type': 'loadChats', 'chat_list': {'@type': 'chatListMain'}, 'limit': 100});
      }
    } catch (_) {} // an error means everything is loaded
    final all = await cloud.td.call({'@type': 'getChats', 'chat_list': {'@type': 'chatListMain'}, 'limit': 1000});
    for (final id in (all['chat_ids'] as List? ?? const [])) {
      if (await _isStorage(id as int, marker: true)) {
        _drive.chatId = id;
        await prefs.setInt('drive_chat_id', id);
        return;
      }
    }
    throw StateError('Your storage channel was not found.');
  }

  /// Must succeed once before any file is listed, or hidden folders could show.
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
    if (newest == null) throw StateError('Folder information was not found, so nothing is shown.');
    final path = await _download(newest['content']['document']['document']['id'] as int);
    final state = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    _drive.setFolders(state['f'] as List? ?? const [], state['co'] as List? ?? const []);
  }

  Future<List> _history(int fromId) async {
    final r = await cloud.td.call({
      '@type': 'getChatHistory',
      'chat_id': _drive.chatId,
      'from_message_id': fromId,
      'offset': 0,
      'limit': 100,
      'only_local': false,
    });
    return r['messages'] as List? ?? const [];
  }

  /// Shows the saved list at once, then reads only what is new (or still unread).
  Future<void> _sync() async {
    if (loading) return;
    setState(() {
      loading = true;
      error = null;
    });
    final drive = _drive;
    try {
      await drive.restore();
      if (mounted) setState(() {});
      await cloud.ensureOpen();
      await _findChannel();
      try {
        await _loadFolders();
      } catch (_) {
        if (drive.folders.isEmpty) rethrow; // without a saved copy, show nothing
      }

      // New messages since last time.
      if (drive.newest > 0) {
        var from = 0, top = drive.newest;
        var reached = false;
        while (!reached && mounted) {
          final messages = await _history(from);
          if (messages.isEmpty) break;
          for (final m in messages) {
            from = m['id'] as int;
            if (from <= drive.newest) {
              reached = true;
              break;
            }
            if (from > top) top = from;
            _add(m as Map<String, dynamic>);
          }
        }
        if (reached) drive.newest = top;
      }

      // The first read, or the rest of an interrupted one.
      var pages = 0;
      while (!drive.finished && mounted) {
        final messages = await _history(drive.oldest);
        if (messages.isEmpty) drive.finished = true;
        for (final m in messages) {
          final id = m['id'] as int;
          if (id > drive.newest) drive.newest = id;
          drive.oldest = id;
          _add(m as Map<String, dynamic>);
        }
        if (++pages % 20 == 0) await drive.save();
        if (mounted) setState(() {});
      }
    } catch (e) {
      error = '$e';
    }
    try {
      if (drive.byId.isNotEmpty) await drive.save();
    } catch (_) {}
    if (mounted) setState(() => loading = false);
  }

  void _add(Map<String, dynamic> message) {
    final content = message['content'];
    final messageId = message['id'] as int;
    final caption = _drive.overrides[messageId] ?? content?['caption']?['text'] as String?;
    if (caption == null) return;
    if (caption.startsWith('tde1:') || caption.startsWith('tdk1:')) {
      _drive.locked++;
      return;
    }
    if (!caption.startsWith('td1:') || _mediaOf(content) == null) return;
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
      final known = _drive.byId[id];
      if (index > 0) {
        if (known != null) {
          known.messages[index] = messageId;
        } else {
          (_drive.waitingParts[id] ??= {})[index] = messageId;
        }
        return;
      }
      // Keep the newest copy of a file.
      if (known != null && known.messages[0]! >= messageId) return;
      _drive.byId[id] = _Item(id, meta['n'] as String, _trim(meta['p'] as String? ?? ''), meta['fid'] as String?,
          meta['m'] as String? ?? '', meta['s'] as int? ?? 0, meta['mt'] as int? ?? 0, parts, meta['fv'] == true,
          {...?known?.messages, ...?_drive.waitingParts.remove(id), 0: messageId},
          hidden: meta['hd'] == true, archived: meta['ar'] == true, trashed: meta['tr'] as int?)
        ..hash = meta['h'] as String?;
    } catch (_) {} // not a caption this app understands
  }

  Future<void> _readAgain() async {
    await _drive.forget();
    final chat = _drive.chatId;
    _drive = _Drive()
      ..chatId = chat
      ..restored = true;
    _media.clear();
    _thumbs.clear();
    await _sync();
  }

  String? uploading; // progress text
  String view = ''; // '', 'ar', 'hd' or 'tr'
  final selected = <String>{}; // item ids
  String? query; // null while the search box is closed
  String sortBy = 'new';
  String? kind, month; // filters: 'Videos', '12/2026'
  bool recent = false, duplicates = false, large = false, cancelUpload = false, backingUp = false;
  Set<String> pins = {};
  int columns = 3;

  bool get filtered => recent || kind != null || month != null || duplicates || large;

  Future<void> _nextColumns() async {
    setState(() => columns = columns >= 5 ? 2 : columns + 1);
    await (await SharedPreferences.getInstance()).setInt('drive_cols', columns);
  }

  Future<void> _folderMenu(String path) async {
    final choice = await _choose({
      'pin': pins.contains(path) ? 'Unpin folder' : 'Pin to the top',
      'details': 'Folder details',
      'select': 'Open and select its files',
      'color': bangla.value ? 'ফোল্ডারের রং বদলান' : 'Change folder color',
      if (view.isEmpty) 'hd': bangla.value ? 'ফোল্ডার লুকান' : 'Hide folder',
      if (view.isEmpty) 'ar': bangla.value ? 'ফোল্ডার আর্কাইভ করুন' : 'Archive folder',
      if (view.isEmpty) 'rename': 'Rename folder',
      if (view.isEmpty) 'move': 'Move folder into…',
    });
    if (choice == null || !mounted) return;
    final inside = _drive.byId.values
        .where((i) => i.box == view && _visible(i) && (i.folder == path || i.folder.startsWith('$path/')))
        .toList();
    if (choice == 'hd' || choice == 'ar') {
      await _moveFolderTo(inside, choice);
    } else if (choice == 'color') {
      await _pickColor(path);
    } else if (choice == 'rename') {
      await _renameFolder(path);
    } else if (choice == 'move') {
      await _moveFolder(path);
    } else if (choice == 'pin') {
      await _togglePin(path);
    } else if (choice == 'details') {
      _showStorage(inside);
    } else {
      final direct = inside.where((i) => i.folder == path).toList()..sort((a, b) => b.modified.compareTo(a.modified));
      if (direct.isEmpty) toast('This folder only has sub-folders');
      setState(() {
        folder = path;
        selected
          ..clear()
          ..addAll(direct.map((i) => i.id));
      });
    }
  }

  Future<void> _togglePin(String path) async {
    final added = !pins.contains(path);
    setState(() => added ? pins.add(path) : pins.remove(path));
    toast(added ? 'Folder pinned to the top' : 'Folder unpinned');
    await (await SharedPreferences.getInstance()).setStringList('drive_pins', pins.toList());
  }

  /// Re-reads the channel once a backup finishes, so the new files show up.
  void _backupChanged() {
    final running = BackupService.status.value.running;
    if (backingUp && !running && mounted) _sync();
    backingUp = running;
  }

  Future<void> _backupNow() async {
    try {
      await BackupService(cloud).run();
      final b = BackupService.status.value;
      if (!b.running) {
        toast(b.total == 0
            ? 'Nothing new to back up (check the albums in Settings)'
            : 'Backup: ${b.uploaded} uploaded${b.failed == 0 ? '' : ', ${b.failed} failed'}');
      }
    } catch (e) {
      toast('Backup failed: $e');
    }
  }

  Widget _backupCard() => ValueListenableBuilder(
        valueListenable: BackupService.status,
        builder: (_, b, __) => !b.running
            ? const SizedBox.shrink()
            : Card(
                margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Text(b.paused
                        ? 'Backup paused'
                        : b.total == 0
                            ? 'Looking for new files…'
                            : 'Backing up ${b.done} of ${b.total}'),
                    if (b.current.isNotEmpty) Text(b.current, maxLines: 1, overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: b.total == 0 ? null : b.done / b.total),
                    Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                      TextButton(onPressed: BackupService.togglePause, child: Text(b.paused ? 'Resume' : 'Pause')),
                      TextButton(onPressed: BackupService.cancel, child: Text(tr('Cancel'))),
                    ]),
                  ]),
                ),
              ),
      );

  void _clearFilters() => setState(() {
        kind = null;
        month = null;
        duplicates = false;
        large = false;
        recent = false;
        selected.clear();
      });

  static String _kindOf(_Item i) {
    if (i.mime.startsWith('image/')) return 'Photos';
    if (i.mime.startsWith('video/')) return 'Videos';
    if (i.mime.startsWith('audio/')) return 'Audio';
    final ext = i.name.split('.').last.toLowerCase();
    if (const {'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt'}.contains(ext)) return 'Documents';
    if (ext == 'apk') return 'Apps';
    if (const {'zip', 'rar', '7z', 'tar', 'gz'}.contains(ext)) return 'Archives';
    return 'Other files';
  }

  static String _monthOf(_Item i) {
    final t = DateTime.fromMillisecondsSinceEpoch(i.modified);
    return '${t.month}/${t.year}';
  }

  /// Applies the type, month and duplicate filters. For duplicates, the newest copy of each
  /// (same name and size) is left out, so what is listed are the extra copies.
  List<_Item> _filter(List<_Item> list) {
    var out = list;
    if (recent) {
      // the latest 100 added to the channel, whatever the date of the file
      out = (out.toList()..sort((a, b) => b.messages[0]!.compareTo(a.messages[0]!))).take(100).toList();
    }
    if (duplicates) {
      final seen = <String>{};
      // Same content, judged by the fingerprint in the caption; files without one are never listed.
      out = [for (final i in out) if (i.hash != null && !seen.add('${i.hash}|${i.size}')) i];
    }
    if (kind != null) out = out.where((i) => _kindOf(i) == kind).toList();
    if (month != null) out = out.where((i) => _monthOf(i) == month || _monthOf(i).endsWith('/$month')).toList();
    if (large) out = out.where((i) => i.size >= 50 * 1024 * 1024).toList()..sort((a, b) => b.size.compareTo(a.size));
    return out;
  }

  Future<String?> _choose(Map<String, String> options) => showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        builder: (ctx) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
            child: ListView(shrinkWrap: true, children: [
              for (final e in options.entries) ListTile(title: Text(tr(e.value)), onTap: () => Navigator.pop(ctx, e.key)),
            ]),
          ),
        ),
      );

  /// [all] is newest first, so the months come out in order.
  Future<void> _pickFilter(String which, List<_Item> all) async {
    final count = <String, int>{};
    for (final i in all) {
      final k = which == 'type' ? _kindOf(i) : _monthOf(i);
      count[k] = (count[k] ?? 0) + 1;
    }
    final picked = await _choose({for (final e in count.entries) e.key: '${e.key}  (${e.value})'});
    if (picked == null || !mounted) return;
    setState(() {
      if (which == 'type') {
        kind = picked;
      } else {
        month = picked;
      }
      selected.clear();
    });
  }
  bool grid = false;
  bool byMonth = false;

  Future<void> _toggleByMonth() async {
    setState(() => byMonth = !byMonth);
    await (await SharedPreferences.getInstance()).setBool('drive_by_month', byMonth);
  }

  /// Runs a selection action on just [item], for the photo viewer.
  Future<void> _onOne(_Item item, Future<void> Function() action) async {
    selected
      ..clear()
      ..add(item.id);
    await action();
    if (mounted) setState(selected.clear);
  }

  /// "AuraCloud › DCIM › Screenshots": tap a part to jump there.
  Widget _breadcrumb() {
    final parts = folder.split('/');
    var count = 0, size = 0;
    for (final i in _drive.byId.values) {
      if (i.box == view && _visible(i) && (i.folder == folder || i.folder.startsWith('$folder/'))) {
        count++;
        size += i.size;
      }
    }
    final path = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(children: [
        TextButton(onPressed: () => setState(() => folder = ''), child: const Text('AuraCloud')),
        for (var i = 0; i < parts.length; i++) ...[
          const Text('›'),
          TextButton(onPressed: () => setState(() => folder = parts.take(i + 1).join('/')), child: Text(parts[i])),
        ],
      ]),
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      path,
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: Text('$count ${tr('files')}, ${mb(size)}', style: Theme.of(context).textTheme.bodySmall),
      ),
    ]);
  }

  /// Selects these files (up to 50), e.g. everything under one date.
  void _selectAll(List<_Item> list) => setState(() {
        selected
          ..clear()
          ..addAll(list.map((i) => i.id));
      });

  /// Fills the gap between the first and last selected file, in the order shown.
  void _selectBetween() {
    final marked = [for (var i = 0; i < listed.length; i++) if (selected.contains(listed[i].id)) i];
    if (marked.length < 2) {
      toast('First select the two ends of the range');
      return;
    }
    _selectAll(listed.sublist(marked.first, marked.last + 1));
  }

  /// Counts photos in the backup albums that are not in the cloud yet. Changes nothing.
  Future<void> _checkPending() async {
    final progress = ValueNotifier<String>('Checking…');
    final nav = Navigator.of(context, rootNavigator: true);
    var stop = false, open = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: ValueListenableBuilder(valueListenable: progress, builder: (_, text, __) => Text(text)),
          actions: [
            TextButton(
              onPressed: () {
                stop = true;
                open = false;
                nav.pop();
              },
              child: Text(tr('Cancel')),
            ),
          ],
        ),
      ),
    );
    final lines = <String>[];
    var total = 0;
    String? problem;
    try {
      final index = await DriveIndex.load();
      if (index == null) throw StateError('Wait until the list has finished loading, then try again.');
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final on = (prefs.getStringList('backup_albums') ?? const []).toSet();
      final done = (prefs.getStringList('backed_up_ids') ?? const []).toSet();
      if (on.isEmpty) throw StateError('No album is switched on in Settings.');
      for (final album in await BackupService(cloud).albums()) {
        if (!on.contains(album.id)) continue;
        var waiting = 0;
        for (var page = 0; !stop; page++) {
          progress.value = 'Checking ${album.name}…';
          final batch = await album.getAssetListPaged(page: page, size: 200);
          if (batch.isEmpty) break;
          for (final asset in batch) {
            if (done.contains(asset.id)) continue;
            final title = await asset.titleAsync;
            if (!index.has(title, modified: asset.modifiedDateTime.millisecondsSinceEpoch)) waiting++;
          }
        }
        lines.add('${album.name}: $waiting');
        total += waiting;
      }
    } catch (e) {
      problem = '$e';
    }
    if (open) nav.pop();
    if (stop || !mounted) return;
    final start = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(problem != null ? 'Could not check' : total == 0 ? 'Everything is backed up' : '$total not backed up yet'),
        content: SingleChildScrollView(child: Text(problem ?? lines.join('\n'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Close'))),
          if (total > 0 && problem == null) FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Back up now'))),
        ],
      ),
    );
    if (start == true) await _backupNow();
  }

  bool askLarge = true;

  Future<void> _toggleAskLarge() async {
    setState(() => askLarge = !askLarge);
    toast(askLarge ? 'Will ask before files over 50 MB' : 'Will no longer ask');
    await (await SharedPreferences.getInstance()).setBool('drive_ask_large', askLarge);
  }

  /// False if the user does not want a big download. Files already on the phone never ask.
  Future<bool> _confirmLarge(_Item item) async {
    if (!askLarge || item.size < 50 * 1024 * 1024 || !item.complete) return true;
    if (item.parts == 1) {
      final id = (await _lookup(item.messages[0]!)).file;
      final f = await cloud.td.call({'@type': 'getFile', 'file_id': id});
      if (f['local']?['is_downloading_completed'] == true) return true;
    }
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Download ${mb(item.size)}?'),
        content: Text(item.name),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Download'))),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _biggestFolders(List<_Item> all) async {
    final size = <String, int>{};
    for (final i in all) {
      if (i.folder.isNotEmpty) size[i.folder] = (size[i.folder] ?? 0) + i.size;
    }
    final names = size.keys.toList()..sort((a, b) => size[b]!.compareTo(size[a]!));
    final picked = await _choose({for (final n in names.take(20)) n: '$n  (${mb(size[n]!)})'});
    if (picked != null) _goTo(picked);
  }

  Future<void> _byYear(List<_Item> all) async {
    final count = <int, int>{}, size = <int, int>{};
    for (final i in all) {
      final year = DateTime.fromMillisecondsSinceEpoch(i.modified).year;
      count[year] = (count[year] ?? 0) + 1;
      size[year] = (size[year] ?? 0) + i.size;
    }
    final years = count.keys.toList()..sort((a, b) => b.compareTo(a));
    final picked = await _choose({for (final y in years) '$y': '$y  ·  ${count[y]} files  ·  ${mb(size[y]!)}'});
    if (picked == null || !mounted) return;
    setState(() {
      month = picked;
      selected.clear();
    });
  }

  /// Shows a folder in the Files tab, leaving search and filters.
  void _goTo(String path) => setState(() {
        tab = 0;
        folder = path;
        query = null;
        kind = null;
        month = null;
        duplicates = false;
        large = false;
        recent = false;
        favoritesOnly = false;
        selected.clear();
      });

  Future<void> _shuffle(List<_Item> all) async {
    final photos = all.where((i) => i.mime.startsWith('image/')).toList()..shuffle();
    if (photos.isEmpty) {
      toast('No photos here');
      return;
    }
    await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => _Viewer(this, photos.take(200).toList(), 0, autoPlay: true)));
    if (mounted) setState(() {});
  }

  bool stopFolder = false;

  /// Gives a whole folder a new path by editing each file's caption, sub-folders included.
  /// At most 500 files per run; running it again on what is left finishes the job.
  Future<void> _repath(String from, String to) async {
    if (uploading != null || loading) {
      toast('Wait until the list has finished updating');
      return;
    }
    if (to == from || to.startsWith('$from/')) {
      toast('A folder cannot go inside itself');
      return;
    }
    if (_drive.privatePaths.any((p) => to == p || to.startsWith('$p/'))) {
      toast('That is a hidden or trashed folder');
      return;
    }
    // archived, hidden and trashed files of the folder move too, so none are left behind
    final all = _drive.byId.values.where((i) => _visible(i) && (i.folder == from || i.folder.startsWith('$from/'))).toList();
    final batch = all.take(500).toList();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Change ${batch.length} file${batch.length == 1 ? '' : 's'}?'),
        content: Text('From: $from\nTo: $to\n\nKeep the app open until it finishes.'
            '${all.length > batch.length ? '\n\n${all.length} files in total. Run this again for the rest.' : ''}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Start'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final ids = <String, String>{}; // new path -> existing folder id
    for (final id in _drive.folders.keys) {
      if (!_private(id)) ids[_pathOf(id)] = id;
    }
    stopFolder = false;
    var done = 0, skipped = 0;
    try {
      await cloud.ensureOpen();
      for (final item in batch) {
        if (stopFolder || !mounted) break;
        setState(() => uploading = 'Changing folder: ${done + skipped + 1} of ${batch.length}');
        final path = '$to${item.folder.substring(from.length)}';
        for (var attempt = 0;; attempt++) {
          try {
            await _setMark(item, {'p': path, 'fid': ids[path]});
            done++;
            break;
          } on StateError {
            skipped++;
            break;
          } catch (e) {
            // Telegram asks to slow down when many edits come at once
            final wait = RegExp(r'retry after (\d+)').firstMatch('$e');
            if (wait == null || attempt >= 3 || stopFolder) rethrow;
            await Future<void>.delayed(Duration(seconds: int.parse(wait[1]!) + 1));
          }
        }
        if (done % 50 == 0) await _drive.save();
      }
      toast('Changed $done of ${all.length} files${skipped == 0 ? '' : ' · $skipped could not be changed'}');
    } catch (e) {
      toast('Stopped after $done files: $e');
    }
    try {
      await _drive.save();
    } catch (_) {}
    if (mounted) setState(() => uploading = null);
  }

  Future<void> _renameFolder(String path) async {
    final slash = path.lastIndexOf('/');
    final old = path.substring(slash + 1);
    final name = await _ask(tr('Rename folder'), old);
    if (name == null || name.isEmpty || name == old || !mounted) return;
    if (name.contains('/')) {
      toast('A name cannot contain "/"');
      return;
    }
    await _repath(path, slash < 0 ? name : '${path.substring(0, slash)}/$name');
  }

  Future<void> _moveFolder(String path) async {
    final into = await _pickFolder(tr('Move folder into'));
    if (into == null || !mounted) return;
    await _repath(path, '$into/${path.split('/').last}');
  }

  static const _kindColors = {
    'Photos': Color(0xFF8B7CFF),
    'Videos': Color(0xFF2FC5A8),
    'Audio': Color(0xFFF2B44C),
  };
  static const _folderColors = [
    Color(0xFF8B7CFF), Color(0xFF2FC5A8), Color(0xFFF2B44C), Color(0xFFEF6F8E), Color(0xFF4DA8F0),
  ];

  /// Total size with a bar showing what takes the space. Tap for the figures.
  Widget _summary(List<_Item> all, int total) {
    final text = Theme.of(context).textTheme;
    final size = <String, int>{};
    for (final i in all) {
      size[_kindOf(i)] = (size[_kindOf(i)] ?? 0) + i.size;
    }
    final kinds = size.keys.toList()..sort((a, b) => size[b]!.compareTo(size[a]!));
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: InkWell(
        onTap: () => _showStorage(all),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
            Text(mb(total), style: text.headlineMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(width: 10),
            Expanded(child: Text('${all.length} ${tr('files')}${loading ? ', ${tr('Updating…')}' : ''}', style: text.bodyMedium)),
          ]),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              height: 10,
              child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                for (final k in kinds)
                  Expanded(
                    flex: total == 0 ? 1 : (size[k]! * 1000 ~/ total).clamp(8, 1000),
                    child: ColoredBox(color: _kindColors[k] ?? const Color(0xFF6E6A8F)),
                  ),
              ]),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(spacing: 14, children: [
            for (final k in kinds.take(3))
              Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.circle, size: 9, color: _kindColors[k] ?? const Color(0xFF6E6A8F)),
                const SizedBox(width: 4),
                Text(tr(k), style: text.bodySmall),
              ]),
          ]),
          if (error != null) Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_drive.locked > 0) Text('${_drive.locked} encrypted files are not shown', style: text.bodySmall),
        ]),
      ),
    );
  }

  Widget _folderCard(String name, String path, int count, int size) {
    final chosen = colors[path];
    final color = chosen != null
        ? Color(chosen)
        : _folderColors[name.codeUnits.fold<int>(0, (a, b) => a + b) % _folderColors.length];
    final text = Theme.of(context).textTheme;
    return Material(
      color: color.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => setState(() {
          tab = 0;
          folder = path;
        }),
        onLongPress: () => _folderMenu(path),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.folder_rounded, size: 38, color: color),
              const Spacer(),
              if (pins.contains(path)) Icon(Icons.push_pin, size: 18, color: color),
            ]),
            const Spacer(),
            Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            Text('$count ${tr('files')}, ${mb(size)}', maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall),
          ]),
        ),
      ),
    );
  }

  /// The header mascot follows what the app is doing. Tap to play, hold to customize.
  Widget _mascot() => ValueListenableBuilder(
        valueListenable: BackupService.status,
        builder: (_, b, __) => AuraCloudMascotIcon(
          size: 40,
          mood: b.running && b.paused
              ? MascotMood.sleepy
              : uploading != null || b.running
                  ? MascotMood.happy
                  : loading
                      ? MascotMood.syncing
                      : MascotMood.idle,
          onLongPress: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const MascotScreen())),
        ),
      );

  void _relabel() {
    if (mounted) setState(() {});
  }

  static const _monthsEn = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  static const _monthsBn = ['জানুয়ারি', 'ফেব্রুয়ারি', 'মার্চ', 'এপ্রিল', 'মে', 'জুন', 'জুলাই', 'আগস্ট', 'সেপ্টেম্বর', 'অক্টোবর', 'নভেম্বর', 'ডিসেম্বর'];

  String _monthName(int month) => (bangla.value ? _monthsBn : _monthsEn)[month - 1];

  /// "Today", "Yesterday", or a date such as "25 December 2026".
  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final ago = DateTime.utc(now.year, now.month, now.day).difference(DateTime.utc(d.year, d.month, d.day)).inDays;
    if (ago == 0) return tr('Today');
    if (ago == 1) return tr('Yesterday');
    return '${d.day} ${_monthName(d.month)} ${d.year}';
  }

  /// A greeting for the time of day and the last backup, at the top of Home.
  Widget _welcome(List<_Item> all) {
    final hour = DateTime.now().hour;
    final hello = hour >= 5 && hour < 12
        ? 'Good morning'
        : hour >= 12 && hour < 17
            ? 'Good afternoon'
            : hour >= 17 && hour < 21
                ? 'Good evening'
                : 'Good night';
    return SliverToBoxAdapter(
      child: FutureBuilder<SharedPreferences>(
        future: SharedPreferences.getInstance(),
        builder: (_, snapshot) {
          final last = snapshot.data?.getString('backup_last')?.split('|');
          final when = last == null ? null : DateTime.fromMillisecondsSinceEpoch(int.parse(last.first));
          final accent = Theme.of(context).colorScheme.primary;
          final total = all.fold<int>(0, (sum, i) => sum + i.size);
          const white = TextStyle(color: Colors.white);
          return Container(
            margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(28),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [accent.withValues(alpha: 1), Color.lerp(accent, const Color(0xFF2FC5A8), .75)!],
              ),
              boxShadow: [BoxShadow(color: accent.withValues(alpha: .28), blurRadius: 18, offset: const Offset(0, 8))],
            ),
            child: Theme(
              data: ThemeData.dark(),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(tr(hello), style: white.copyWith(fontSize: 16)),
                const SizedBox(height: 4),
                Text(mb(total), style: white.copyWith(fontSize: 34, fontWeight: FontWeight.w800, letterSpacing: -1)),
                Text('${all.length} ${tr('files')}', style: white),
                const SizedBox(height: 14),
                Row(children: [
                  Expanded(
                    child: Text(when == null ? tr('No backup yet') : '${tr('Last backup')}: ${_dayLabel(when)}',
                        style: white.copyWith(fontSize: 13)),
                  ),
                  FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: const Color(0xFF241F4A)),
                    onPressed: _backupNow,
                    child: Text(tr('Back up')),
                  ),
                ]),
              ]),
            ),
          );
        },
      ),
    );
  }

  /// True only if the cloud still holds this exact file: the message exists, is fully sent,
  /// is not in Trash, belongs to [item] and has the same size.
  Future<bool> _stillInCloud(_Item item, int length) async {
    try {
      final m = await cloud.td.call({'@type': 'getMessage', 'chat_id': _drive.chatId, 'message_id': item.messages[0]!});
      if (m['sending_state'] != null) return false;
      final caption = _drive.overrides[item.messages[0]!] ?? m['content']?['caption']?['text'] as String? ?? '';
      if (!caption.startsWith('td1:')) return false;
      final meta = jsonDecode(caption.substring(4)) as Map<String, dynamic>;
      if (meta['id'] != item.id || meta['tr'] != null || meta['h'] != item.hash) return false;
      for (final kind in ['document', 'video', 'audio', 'animation']) {
        final file = m['content']?[kind]?[kind];
        if (file != null) return file['size'] == length && file['remote']?['is_uploading_completed'] == true;
      }
      return false;
    } catch (_) {
      return false; // if it cannot be checked, the phone copy stays
    }
  }

  /// Deletes photos from the phone only when an identical copy (same SHA-256) is in the cloud.
  Future<void> _freePhone() async {
    final bn = bangla.value;
    if (loading || uploading != null || !_drive.finished) {
      toast(bn ? 'তালিকা আপডেট শেষ হওয়া পর্যন্ত অপেক্ষা করুন' : 'Wait until the list has finished updating');
      return;
    }
    if (!(await PhotoManager.requestPermissionExtend()).hasAccess) {
      toast(tr('Photo access is off'));
      return;
    }
    final albums = await BackupService(cloud).albums();
    if (!mounted) return;
    final albumId = await _choose({for (final a in albums) a.id: a.name});
    if (albumId == null || !mounted) return;
    final album = albums.firstWhere((a) => a.id == albumId);

    final byHash = <String, _Item>{
      for (final i in _drive.byId.values)
        if (i.box.isEmpty && i.parts == 1 && i.hash != null && _visible(i)) i.hash!: i,
    };
    final sizes = {for (final i in byHash.values) i.size};

    final progress = ValueNotifier<String>(bn ? 'মিলিয়ে দেখছি…' : 'Checking…');
    final nav = Navigator.of(context, rootNavigator: true);
    var stop = false, open = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: ValueListenableBuilder(valueListenable: progress, builder: (_, text, __) => Text(text)),
          actions: [
            TextButton(
              onPressed: () {
                stop = true;
                open = false;
                nav.pop();
              },
              child: Text(bn ? 'বাতিল' : 'Cancel'),
            ),
          ],
        ),
      ),
    );

    final ids = <String>[];
    var bytes = 0, seen = 0;
    try {
      await cloud.ensureOpen();
      for (var page = 0; !stop && ids.length < 100; page++) {
        final batch = await album.getAssetListPaged(page: page, size: 100);
        if (batch.isEmpty) break;
        for (final asset in batch) {
          if (stop || ids.length >= 100) break;
          seen++;
          progress.value = bn ? '$seen টি দেখা হলো, ${ids.length} টি ক্লাউডে আছে' : 'Checked $seen, ${ids.length} are in the cloud';
          final file = await asset.originFile;
          if (file == null) continue;
          final length = await file.length();
          if (!sizes.contains(length)) continue;
          final item = byHash[(await sha256.bind(file.openRead()).first).toString()];
          if (item == null || item.size != length || !await _stillInCloud(item, length)) continue;
          ids.add(asset.id);
          bytes += length;
        }
      }
    } catch (e) {
      toast('$e');
    }
    if (open) nav.pop();
    if (stop || !mounted) return;
    if (ids.isEmpty) {
      toast(bn ? 'মোছার মতো নিশ্চিত কোনো ফাইল পাওয়া যায়নি' : 'No file could be confirmed as safe to delete');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bn ? 'ফোন থেকে ${ids.length} টি মুছবেন?' : 'Delete ${ids.length} from the phone?'),
        content: Text(bn
            ? '${album.name} · ${mb(bytes)}\n\nপ্রতিটির হুবহু কপি ক্লাউডে আছে। ফোন থেকে স্থায়ীভাবে মুছে যাবে। WhatsApp-এর মতো অ্যাপের চ্যাটেও এগুলো আর দেখা যাবে না।'
            : '${album.name} · ${mb(bytes)}\n\nEach has an identical copy in the cloud. They will be permanently removed from the phone, including from chats in apps such as WhatsApp.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(bn ? 'বাতিল' : 'Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(bn ? 'মুছুন' : 'Delete', style: const TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (ok != true) {
      await PhotoManager.clearFileCache();
      return;
    }
    try {
      final gone = await PhotoManager.editor.deleteWithIds(ids);
      await logTransfer('delete', '${gone.length} photos from the phone', album.name);
      toast(bn ? '${gone.length} টি ফোন থেকে মোছা হলো' : 'Deleted ${gone.length} from the phone');
    } catch (e) {
      toast('$e');
    }
    await PhotoManager.clearFileCache();
  }

  void _help() {
    final bn = bangla.value;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bn ? 'কীভাবে ব্যবহার করবেন' : 'How to use'),
        content: SingleChildScrollView(
          child: Text(bn
              ? '• ফাইল বা ছবি চেপে ধরলে সিলেক্ট হয়।\n\n• ফোল্ডার চেপে ধরলে Pin, রং, নাম বদলানো ও সরানো।\n\n• তারিখের লাইনে চাপলে সেই দিনের ছবি সিলেক্ট হয়।\n\n• Trash থেকে ফেরত আনা যায়। Delete forever দিলে আর ফেরে না।\n\n• ফোনের জায়গা খালি: শুধু যেগুলোর হুবহু কপি ক্লাউডে আছে সেগুলোই মোছার জন্য দেখায়।'
              : '• Long-press a file or photo to select it.\n\n• Long-press a folder to pin, color, rename or move it.\n\n• Tap a date to select that day.\n\n• Trash can be restored. Delete forever cannot.\n\n• Free phone space only offers files with an identical copy in the cloud.'),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(bn ? 'ঠিক আছে' : 'OK'))],
      ),
    );
  }

  void _details() {
    final i = _chosen.first;
    final d = DateTime.fromMillisecondsSinceEpoch(i.modified);
    final bn = bangla.value;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bn ? 'ফাইলের তথ্য' : 'File details'),
        content: SelectableText('${i.name}\n\n${bn ? 'ফোল্ডার' : 'Folder'}: ${i.folder.isEmpty ? '-' : i.folder}\n'
            '${bn ? 'সাইজ' : 'Size'}: ${mb(i.size)}\n${bn ? 'তারিখ' : 'Date'}: ${d.day}/${d.month}/${d.year}'),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: i.name));
              toast(bn ? 'নাম কপি হয়েছে' : 'Name copied');
            },
            child: Text(bn ? 'নাম কপি' : 'Copy name'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(bn ? 'ঠিক আছে' : 'OK')),
        ],
      ),
    );
  }

  bool bulk = false;
  String? dragAnchor;
  Set<String> dragBase = {};
  Offset dragFrom = Offset.zero, dragAt = Offset.zero;
  Timer? dragTimer;
  int galleryTab = 0; // All, Photos, Videos, Albums

  /// The file under the finger, if any.
  String? _idAt(Offset at) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, at, View.of(context).viewId);
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderMetaData && target.metaData is _Pick) return (target.metaData as _Pick).id;
    }
    return null;
  }

  void _dragStart(Offset at) {
    final id = _idAt(at);
    if (id == null || uploading != null) return;
    HapticFeedback.selectionClick();
    dragAnchor = id;
    dragBase = {...selected};
    dragFrom = dragAt = at;
    setState(() => selected.add(id));
    dragTimer?.cancel();
    dragTimer = Timer.periodic(const Duration(milliseconds: 16), (_) => _autoScroll());
  }

  /// Selects everything between where the finger went down and where it is now.
  void _dragTo(Offset at) {
    dragAt = at;
    final id = dragAnchor == null ? null : _idAt(at);
    if (id == null) return;
    var a = listed.indexWhere((i) => i.id == dragAnchor), b = listed.indexWhere((i) => i.id == id);
    if (a < 0 || b < 0) return;
    if (a > b) {
      final swap = a;
      a = b;
      b = swap;
    }
    setState(() => selected
      ..clear()
      ..addAll(dragBase)
      ..addAll(listed.sublist(a, b + 1).map((i) => i.id)));
  }

  /// Scrolls while the finger rests near the bottom or the top.
  void _autoScroll() {
    final list = PrimaryScrollController.maybeOf(context);
    if (list == null || !list.hasClients) return;
    final height = MediaQuery.sizeOf(context).height;
    var step = 0.0;
    if (dragAt.dy > height - 190 && dragAt.dy > dragFrom.dy + 20) {
      step = 6 + (dragAt.dy - (height - 190)) * .15;
    } else if (dragAt.dy < 230 && dragAt.dy < dragFrom.dy - 20) {
      step = -6 - (230 - dragAt.dy) * .15;
    }
    if (step == 0) return;
    list.jumpTo((list.offset + step).clamp(0.0, list.position.maxScrollExtent));
    _dragTo(dragAt);
  }

  void _dragEnd() {
    dragAnchor = null;
    dragTimer?.cancel();
  }

  bool _inGalleryTab(_Item i) =>
      galleryTab == 1 ? i.mime.startsWith('image/') : galleryTab == 2 ? i.mime.startsWith('video/') : true;

  Widget _galleryBar() => Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Material(
          color: Theme.of(context).navigationBarTheme.backgroundColor,
          borderRadius: BorderRadius.circular(30),
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Row(children: [
              for (var n = 0; n < 4; n++)
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: () => setState(() {
                      galleryTab = n;
                      album = null;
                      selected.clear();
                    }),
                    child: Container(
                      height: 40,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: galleryTab == n ? Theme.of(context).colorScheme.primaryContainer : null,
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: Text(tr(const ['All', 'Photos', 'Videos', 'Albums'][n]), style: const TextStyle(fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      );

  String? album; // the album open inside the Gallery
  String albumSort = 'count'; // 'count', 'new' or 'name'

  static const _albumSorts = {'count': 'Most items', 'new': 'Newest', 'name': 'Name'};

  Future<void> _nextAlbumSort() async {
    final keys = _albumSorts.keys.toList();
    setState(() => albumSort = keys[(keys.indexOf(albumSort) + 1) % keys.length]);
    await (await SharedPreferences.getInstance()).setString('album_sort', albumSort);
  }

  /// Folders that hold photos or videos, each with its newest picture as the cover.
  /// [all] is newest first.
  List<Widget> _albumSlivers(List<_Item> all) {
    final items = <String, List<_Item>>{};
    for (final i in all.where((i) => i.isMedia && i.folder.isNotEmpty)) {
      (items[i.folder] ??= []).add(i);
    }
    final paths = items.keys.toList(); // already newest first
    String name(String path) => path.split('/').last;
    if (albumSort == 'count') paths.sort((a, b) => items[b]!.length.compareTo(items[a]!.length));
    if (albumSort == 'name') paths.sort((a, b) => name(a).toLowerCase().compareTo(name(b).toLowerCase()));
    final ordered = [...paths.where(pins.contains), ...paths.where((p) => !pins.contains(p))];
    final repeated = <String, int>{};
    for (final p in paths) {
      repeated[name(p)] = (repeated[name(p)] ?? 0) + 1;
    }
    final text = Theme.of(context).textTheme;
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 90),
        sliver: SliverGrid(
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3, mainAxisSpacing: 10, crossAxisSpacing: 10, childAspectRatio: .68),
          delegate: SliverChildBuilderDelegate(childCount: ordered.length, (_, n) {
            final path = ordered[n];
            final list = items[path]!;
            // two folders with the same name also show their parent
            final label = repeated[name(path)]! > 1 && path.contains('/')
                ? path.split('/').reversed.take(2).toList().reversed.join('/')
                : name(path);
            return Material(
              color: Theme.of(context).navigationBarTheme.backgroundColor,
              borderRadius: BorderRadius.circular(20),
              child: InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => setState(() => album = path),
                onLongPress: () => _togglePin(path),
                child: Padding(
                  padding: const EdgeInsets.all(7),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    AspectRatio(
                      aspectRatio: 1,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(15),
                        child: Stack(fit: StackFit.expand, children: [
                          ColoredBox(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .07)),
                          _thumbView(list.first),
                          if (pins.contains(path))
                            const Align(alignment: Alignment.topRight, child: Padding(padding: EdgeInsets.all(4), child: Icon(Icons.push_pin, size: 16, color: Colors.white))),
                        ]),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                    Text('${list.length} ${tr('items')}', maxLines: 1, style: text.bodySmall),
                  ]),
                ),
              ),
            );
          }),
        ),
      ),
    ];
  }

  /// Under the Gallery bar: the sort choice, or the name of the open album with a way back.
  Widget _albumHeader() => Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 12, 4),
        child: album == null
            ? Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _nextAlbumSort,
                  icon: const Icon(Icons.sort, size: 18),
                  label: Text(tr(_albumSorts[albumSort]!)),
                ),
              )
            : Row(children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => setState(() {
                    album = null;
                    selected.clear();
                  }),
                ),
                Expanded(
                  child: Text(album!.split('/').last,
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleLarge),
                ),
              ]),
      );

  /// A spreadsheet of every listed file, as a record to keep outside Telegram.
  Future<void> _exportList() async {
    if (!_drive.finished) {
      toast(bangla.value ? 'তালিকা পড়া শেষ হওয়া পর্যন্ত অপেক্ষা করুন' : 'Wait until the list has finished loading');
      return;
    }
    String cell(Object v) => '"${'$v'.replaceAll('"', '""')}"';
    final rows = StringBuffer('\uFEFFName,Folder,Size (bytes),Date,SHA-256\n');
    var count = 0;
    for (final i in _drive.byId.values.where((i) => i.box.isEmpty && _visible(i))) {
      final date = DateTime.fromMillisecondsSinceEpoch(i.modified).toIso8601String().split('T').first;
      rows.writeln([i.name, i.folder, i.size, date, i.hash ?? ''].map(cell).join(','));
      count++;
    }
    try {
      final saved = await FilePicker.platform.saveFile(
          fileName: 'auracloud-files.csv', bytes: utf8.encode(rows.toString()));
      if (saved != null) toast(bangla.value ? '$count টি ফাইলের তালিকা সেভ হলো' : 'Saved a list of $count files');
    } catch (e) {
      toast('$e');
    }
  }

  Future<void> _moveFolderTo(List<_Item> files, String mark) async {
    if (uploading != null || loading) {
      toast(bangla.value ? 'আপডেট শেষ হওয়া পর্যন্ত অপেক্ষা করুন' : 'Wait until the update has finished');
      return;
    }
    final bn = bangla.value;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bn ? '${files.length} টি ফাইল সরাবেন?' : 'Move ${files.length} files?'),
        content: Text(bn ? 'Hidden বা Archive থেকে ফেরত আনা যাবে।' : 'You can bring them back from Hidden or Archive.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(bn ? 'বাতিল' : 'Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(bn ? 'সরান' : 'Move')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => selected
      ..clear()
      ..addAll(files.map((i) => i.id)));
    await _mark(mark, true);
  }

  Map<String, int> colors = {}; // folder path -> chosen color

  Future<void> _toggleLanguage() async {
    bangla.value = !bangla.value;
    await (await SharedPreferences.getInstance()).setBool('lang_bn', bangla.value);
  }

  Future<void> _pickColor(String path) async {
    const choices = [
      Color(0xFF8B7CFF), Color(0xFF2FC5A8), Color(0xFFF2B44C), Color(0xFFEF6F8E), Color(0xFF4DA8F0),
      Color(0xFFE5484D), Color(0xFF46A758), Color(0xFFF76B15), Color(0xFFD6409F), Color(0xFF00A2C7),
      Color(0xFFA18072), Color(0xFF8B8D98),
    ];
    final picked = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(spacing: 14, runSpacing: 14, children: [
            for (final color in choices)
              InkWell(
                onTap: () => Navigator.pop(ctx, color.toARGB32()),
                child: CircleAvatar(radius: 24, backgroundColor: color),
              ),
            TextButton(onPressed: () => Navigator.pop(ctx, 0), child: Text(bangla.value ? 'আগের রং' : 'Default')),
          ]),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => picked == 0 ? colors.remove(path) : colors[path] = picked);
    await (await SharedPreferences.getInstance())
        .setStringList('folder_colors', [for (final e in colors.entries) '${e.key}\t${e.value}']);
  }

  List<_Item> listed = []; // the files now on screen, for "Select first 50"

  Future<void> _setGrid() async {
    setState(() => grid = !grid);
    await (await SharedPreferences.getInstance()).setBool('drive_grid', grid);
  }

  void _pickSort() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final e in const {'new': 'Newest first', 'old': 'Oldest first', 'name': 'Name', 'size': 'Largest first'}.entries)
            ListTile(
              title: Text(tr(e.value)),
              trailing: sortBy == e.key ? const Icon(Icons.check) : null,
              onTap: () {
                Navigator.pop(ctx);
                setState(() => sortBy = e.key);
                SharedPreferences.getInstance().then((p) => p.setString('drive_sort', e.key));
              },
            ),
        ]),
      ),
    );
  }

  /// Removes downloaded copies from this phone. Offline files and the channel are not touched.
  Future<void> _freeSpace() async {
    try {
      await cloud.ensureOpen();
      final used = (await cloud.td.call({'@type': 'getStorageStatisticsFast'}))['files_size'] as int? ?? 0;
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Free up space'),
          content: Text('Downloaded copies use about ${mb(used)}. Remove them? Your cloud files and Offline files stay.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Cancel'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Remove')),
          ],
        ),
      );
      if (ok != true) return;
      await cloud.td.call({
        '@type': 'optimizeStorage',
        'size': 0,
        'ttl': 0,
        'count': 0,
        'immunity_delay': 0,
        'return_deleted_file_statistics': false,
        'chat_limit': 0,
      });
      _media.clear();
      _thumbs.clear();
      PaintingBinding.instance.imageCache.clear();
      if (mounted) setState(() {});
      toast('Space freed');
    } catch (e) {
      toast('Could not free space: $e');
    }
  }

  /// Photos taken on today's date in earlier years.
  Widget _onThisDay(List<_Item> all) {
    final now = DateTime.now();
    final old = all.where((i) {
      final t = DateTime.fromMillisecondsSinceEpoch(i.modified);
      return i.isMedia && t.month == now.month && t.day == now.day && t.year < now.year;
    }).toList();
    if (old.isEmpty) return const SliverToBoxAdapter(child: SizedBox.shrink());
    return SliverToBoxAdapter(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Text('${tr('On this day')} · ${old.length}', style: Theme.of(context).textTheme.titleMedium),
        ),
        SizedBox(
          height: 140,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            itemCount: old.length,
            itemBuilder: (_, i) => GestureDetector(
              onTap: () => _view(old[i], old),
              child: Container(
                width: 110,
                margin: const EdgeInsets.only(left: 8),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Expanded(child: _thumbView(old[i])),
                  Text('${DateTime.fromMillisecondsSinceEpoch(old[i].modified).year}', textAlign: TextAlign.center),
                ]),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _gridTile(_Item item, List<_Item> list, {bool name = false}) => GestureDetector(
        onTap: () => selected.isEmpty ? _view(item, list) : _toggle(item),
        child: MetaData(
          metaData: _Pick(item.id),
          behavior: HitTestBehavior.opaque,
          child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(fit: StackFit.expand, children: [
          ColoredBox(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .07), child: _thumbView(item)),
          if (item.mime.startsWith('video/'))
            const Center(child: Icon(Icons.play_circle_outline, size: 36, color: Colors.white)),
          if (name)
            Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                width: double.infinity,
                color: Colors.black54,
                padding: const EdgeInsets.all(3),
                child: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Colors.white)),
              ),
            ),
          if (selected.contains(item.id))
            const ColoredBox(
              color: Colors.black45,
              child: Align(alignment: Alignment.topRight, child: Icon(Icons.check_circle, color: Colors.white)),
            ),
        ]))),
      );

  /// Files and size by kind, shown when the count line is tapped.
  void _showStorage(List<_Item> all) {
    final count = <String, int>{}, size = <String, int>{};
    for (final i in all) {
      final kind = _kindOf(i);
      count[kind] = (count[kind] ?? 0) + 1;
      size[kind] = (size[kind] ?? 0) + i.size;
    }
    final kinds = count.keys.toList()..sort((a, b) => size[b]!.compareTo(size[a]!));
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          if (view.isEmpty)
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: Text(tr('Trash')),
              trailing: Text(mb(_drive.byId.values.where((i) => i.box == 'tr' && _visible(i)).fold<int>(0, (a, i) => a + i.size))),
              onTap: () {
                Navigator.pop(context);
                _show('tr');
              },
            ),
          for (final k in kinds)
            ListTile(title: Text(k), subtitle: Text('${count[k]} files'), trailing: Text(mb(size[k]!))),
        ]),
      ),
    );
  }

  void _toggle(_Item item) {
    if (uploading != null) return;
    setState(() => selected.contains(item.id) ? selected.remove(item.id) : selected.add(item.id));
  }

  void _show(String box) => setState(() {
        view = box;
        tab = 0;
        folder = '';
        favoritesOnly = false;
        selected.clear();
      });

  Future<void> _openHidden() async {
    if (await hasPin()) {
      if (!mounted) return;
      final pin = TextEditingController();
      final entered = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Enter PIN'),
          content: TextField(controller: pin, autofocus: true, obscureText: true, keyboardType: TextInputType.number),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, pin.text), child: const Text('Open')),
          ],
        ),
      );
      if (entered == null) return;
      final result = await verifyPin(entered);
      if (result != PinResult.ok) {
        toast(result == PinResult.locked ? 'Too many tries. Wait a little.' : 'Wrong PIN');
        return;
      }
    }
    if (mounted) _show('hd');
  }

  /// Changes some keys in the file's caption and keeps everything else in it. Null removes a key.
  Future<void> _setMark(_Item item, Map<String, Object?> changes) async {
    final messageId = item.messages[0]!;
    if (_drive.overrides.containsKey(messageId)) throw StateError('${item.name} cannot be changed yet');
    final message = await cloud.td.call({'@type': 'getMessage', 'chat_id': _drive.chatId, 'message_id': messageId});
    final caption = message['content']?['caption']?['text'] as String? ?? '';
    if (!caption.startsWith('td1:')) throw StateError('${item.name} cannot be changed');
    final meta = jsonDecode(caption.substring(4)) as Map<String, dynamic>;
    if (meta['id'] != item.id) throw StateError('${item.name} does not match its message');
    changes.forEach((key, value) => value == null ? meta.remove(key) : meta[key] = value);
    await cloud.td.call({
      '@type': 'editMessageCaption',
      'chat_id': _drive.chatId,
      'message_id': messageId,
      'caption': {'@type': 'formattedText', 'text': 'td1:${jsonEncode(meta)}'},
    });
    if (changes.containsKey('fv')) item.favorite = changes['fv'] != null;
    if (changes.containsKey('hd')) item.hidden = changes['hd'] != null;
    if (changes.containsKey('ar')) item.archived = changes['ar'] != null;
    if (changes.containsKey('tr')) item.trashed = changes['tr'] as int?;
    if (changes.containsKey('n')) item.name = changes['n'] as String;
    if (changes.containsKey('p')) {
      item.path = changes['p'] as String;
      item.folderId = changes['fid'] as String?;
    }
  }

  Future<String?> _ask(String title, String initial) => showDialog<String>(
        context: context,
        builder: (ctx) {
          final text = TextEditingController(text: initial);
          return AlertDialog(
            title: Text(title),
            content: TextField(controller: text, autofocus: true),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel'))),
              FilledButton(onPressed: () => Navigator.pop(ctx, text.text.trim()), child: Text(tr('Save'))),
            ],
          );
        },
      );

  Future<void> _rename() async {
    final item = _chosen.first;
    final name = await _ask(tr('Rename file'), item.name);
    if (name == null || name.isEmpty || name == item.name) return;
    if (name.contains('/')) {
      toast('A name cannot contain "/"');
      return;
    }
    await _each('Renaming', (i) => _setMark(i, {'n': name}));
  }

  /// Moves the selection to an existing folder, or to a new one typed by the user.
  Future<void> _move() async {
    final path = await _pickFolder(tr('Move to'));
    if (path == null || !mounted) return;
    String? folderId;
    for (final id in _drive.folders.keys) {
      if (!_private(id) && _pathOf(id) == path) folderId = id;
    }
    await _each('Moving', (i) => _setMark(i, {'p': path, 'fid': folderId}));
  }

  List<_Item> get _chosen => [for (final id in selected) if (_drive.byId[id] != null) _drive.byId[id]!];

  /// Runs [job] on each selected file, showing progress.
  Future<void> _each(String doing, Future<void> Function(_Item) job) async {
    final list = _chosen;
    var done = 0;
    bulk = true;
    stopFolder = false;
    try {
      await cloud.ensureOpen();
      for (final item in list) {
        if (stopFolder || !mounted) break;
        setState(() => uploading = '$doing ${done + 1} of ${list.length}…');
        for (var attempt = 0;; attempt++) {
          try {
            await job(item);
            break;
          } catch (e) {
            // Telegram asks to slow down when many edits come at once
            final wait = RegExp(r'retry after (\d+)').firstMatch('$e');
            if (wait == null || attempt >= 3) rethrow;
            await Future<void>.delayed(Duration(seconds: int.parse(wait[1]!) + 1));
          }
        }
        done++;
        if (done % 50 == 0) await _drive.save();
      }
      toast('Done: $done file${done == 1 ? '' : 's'}');
    } catch (e) {
      toast('Stopped after $done: $e');
    }
    try {
      await _drive.save();
    } catch (_) {}
    bulk = false;
    if (mounted) {
      setState(() {
        uploading = null;
        selected.clear();
      });
    }
  }

  Future<void> _mark(String key, Object? value) => _each('Updating', (item) => _setMark(item, {key: value}));

  Future<void> _trashSelected() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bangla.value ? '${selected.length}টি ট্র্যাশে সরাবেন?' : 'Move ${selected.length} to Trash?'),
        content: Text(tr('You can restore them from the Trash. Nothing is deleted from the channel.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Move to Trash'))),
        ],
      ),
    );
    if (ok != true) return;
    final ids = selected.toList();
    await _mark('tr', DateTime.now().millisecondsSinceEpoch);
    _offerUndo(ids);
  }

  /// A short chance to take back a move to Trash.
  void _offerUndo(List<String> ids) {
    final moved = [for (final id in ids) if (_drive.byId[id]?.trashed != null) id];
    if (moved.isEmpty || !mounted) return;
    messengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Text('Moved ${moved.length} to Trash'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () {
            if (!mounted || uploading != null) return;
            selected
              ..clear()
              ..addAll(moved);
            _mark('tr', null);
          },
        ),
      ));
  }

  /// Removes the file's messages from the channel. Each one is read again first, so only a file
  /// that is still in Trash, and really is that file, gets deleted.
  Future<void> _erase(_Item item) async {
    if (!item.complete) throw StateError('Not all parts of ${item.name} have been found');
    final ids = [for (var i = 0; i < item.parts; i++) item.messages[i]!];
    for (var i = 0; i < ids.length; i++) {
      final m = await cloud.td.call({'@type': 'getMessage', 'chat_id': _drive.chatId, 'message_id': ids[i]});
      final caption = _drive.overrides[ids[i]] ?? m['content']?['caption']?['text'] as String? ?? '';
      if (!caption.startsWith('td1:')) throw StateError('${item.name} could not be checked');
      final meta = jsonDecode(caption.substring(4)) as Map<String, dynamic>;
      if (meta['id'] != item.id) throw StateError('${item.name} does not match its message');
      if (i == 0 && meta['tr'] == null) throw StateError('${item.name} is no longer in Trash');
    }
    await cloud.td.call({'@type': 'deleteMessages', 'chat_id': _drive.chatId, 'message_ids': ids, 'revoke': true});
    _drive.byId.remove(item.id);
    await logTransfer('delete', item.name, 'Deleted forever');
  }

  Future<void> _deleteForever() async {
    final list = _chosen;
    final names = list.take(3).map((i) => i.name).join('\n');
    final more = list.length > 3 ? '\n…and ${list.length - 3} more' : '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${list.length} file${list.length == 1 ? '' : 's'} forever?'),
        content: Text('$names$more\n\nThey will be removed from your Telegram channel. This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Cancel'))),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('Delete forever'), style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (ok == true) await _each('Deleting', _erase);
  }

  Future<void> _shareSelected() async {
    if (selected.length > 100) {
      toast('Other apps cannot take that many. Share up to 100 at a time.');
      return;
    }
    final copies = <XFile>[];
    final root = '${(await getTemporaryDirectory()).path}/aura_share/${DateTime.now().millisecondsSinceEpoch}';
    await _each('Preparing', (item) async {
      final file = await _fetch(item);
      final dir = await Directory('$root/${copies.length}').create(recursive: true);
      copies.add(XFile((await file.copy('${dir.path}/${item.name.replaceAll('/', '_')}')).path));
    });
    if (copies.isNotEmpty) await Share.shareXFiles(copies);
  }

  Future<void> _downloadSelected() async {
    if (!(await PhotoManager.requestPermissionExtend()).hasAccess) {
      toast('Photo access is off');
      return;
    }
    await _each('Downloading', (item) async {
      if (!item.isMedia) throw StateError('${item.name} is not a photo or video');
      final file = await _fetch(item);
      final AssetEntity? asset = item.mime.startsWith('image/')
          ? await PhotoManager.editor.saveImageWithPath(file.path, title: item.name, relativePath: 'Pictures/AuraCloud')
          : await PhotoManager.editor.saveVideo(file, title: item.name, relativePath: 'Movies/AuraCloud');
      if (asset == null) throw StateError('The phone did not accept ${item.name}');
      // Already in the cloud, so backup must not send it again.
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      await prefs.setStringList('backed_up_ids', {...?prefs.getStringList('backed_up_ids'), asset.id}.toList());
    });
  }

  PreferredSizeWidget _selectionBar() {
    final idle = uploading == null;
    final allFavorite = _chosen.every((i) => i.favorite);
    return AppBar(
      leading: IconButton(icon: const Icon(Icons.close), onPressed: idle ? () => setState(selected.clear) : null),
      title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${selected.length}', style: const TextStyle(fontSize: 18)),
        Text(mb(_chosen.fold<int>(0, (sum, i) => sum + i.size)), style: const TextStyle(fontSize: 12)),
      ]),
      actions: [
        if (view.isEmpty)
          IconButton(
            icon: Icon(allFavorite ? Icons.star : Icons.star_border),
            tooltip: 'Favorite',
            onPressed: idle ? () => _mark('fv', allFavorite ? null : true) : null,
          )
        else
          IconButton(icon: const Icon(Icons.restore), tooltip: 'Restore', onPressed: idle ? () => _mark(view, null) : null),
        IconButton(icon: const Icon(Icons.share), tooltip: 'Share', onPressed: idle ? _shareSelected : null),
        if (view == 'tr')
          IconButton(
            icon: const Icon(Icons.delete_forever, color: Colors.redAccent),
            tooltip: 'Delete forever',
            onPressed: idle ? _deleteForever : null,
          ),
        if (view != 'tr')
          IconButton(icon: const Icon(Icons.delete_outline), tooltip: 'Move to Trash', onPressed: idle ? _trashSelected : null),
        PopupMenuButton<String>(
          enabled: idle,
          onSelected: (v) => v == 'info'
              ? _details()
              : v == 'copy'
              ? _saveCopy()
              : v == 'between'
              ? _selectBetween()
              : v == 'details'
              ? _showStorage(_chosen)
              : v == 'first50'
              ? setState(() => selected.addAll(listed.map((i) => i.id)))
              : v == 'offline'
              ? _offlineSelected()
              : v == 'phone'
              ? _downloadSelected()
              : v == 'rename'
                  ? _rename()
                  : v == 'move'
                      ? _move()
                      : _mark(v, true),
          itemBuilder: (_) => [
            PopupMenuItem(value: 'first50', child: Text(tr('Select all'))),
            PopupMenuItem(value: 'between', child: Text(tr('Select range'))),
            PopupMenuItem(value: 'details', child: Text(tr('Selection details'))),
            PopupMenuItem(value: 'phone', child: Text(tr('Download to phone'))),
            if (selected.length == 1) PopupMenuItem(value: 'info', child: Text(bangla.value ? 'ফাইলের তথ্য' : 'File details')),
            if (selected.length == 1) PopupMenuItem(value: 'copy', child: Text(tr('Save a copy to…'))),
            PopupMenuItem(value: 'offline', child: Text(tr('Save for offline'))),
            if (view.isEmpty && selected.length == 1) PopupMenuItem(value: 'rename', child: Text(tr('Rename'))),
            if (view.isEmpty) PopupMenuItem(value: 'move', child: Text(tr('Move to folder'))),
            if (view.isEmpty) PopupMenuItem(value: 'ar', child: Text(tr('Archive'))),
            if (view.isEmpty) PopupMenuItem(value: 'hd', child: Text(tr('Hide'))),
          ],
        ),
      ],
    );
  }

  Future<void> _upload() async {
    final picked = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (picked == null || !mounted) return;
    await _uploadPaths([for (final f in picked.files) if (f.path != null) f.path!], folder);
  }

  Future<void> _savePending(String target, List<String> paths) async {
    final p = await SharedPreferences.getInstance();
    paths.isEmpty ? await p.remove('pending_upload') : await p.setStringList('pending_upload', [target, ...paths]);
  }

  Future<void> _offerResume() async {
    final saved = (await SharedPreferences.getInstance()).getStringList('pending_upload');
    if (saved == null || saved.length < 2 || !mounted || uploading != null) return;
    final paths = [for (final path in saved.skip(1)) if (File(path).existsSync()) path];
    if (paths.isEmpty) return _savePending('', const []);
    final bn = bangla.value;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bn ? '${paths.length} টি আপলোড বাকি আছে' : '${paths.length} uploads did not finish'),
        content: Text(saved.first),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(bn ? 'বাদ দিন' : 'Discard')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(bn ? 'চালু করুন' : 'Resume')),
        ],
      ),
    );
    if (go == true && mounted) await _uploadPaths(paths, saved.first);
    if (go == false) await _savePending('', const []);
  }

  Future<void> _uploadPaths(List<String> paths, String target) async {
    var uploaded = 0;
    cancelUpload = false;
    setState(() => uploading = 'Preparing…');
    try {
      final index = await DriveIndex.load();
      if (index == null) throw StateError('Wait until the list has finished loading, then try again.');
      await _savePending(target, paths);
      for (var i = 0; i < paths.length && !cancelUpload; i++) {
        final name = paths[i].split('/').last;
        if (mounted) setState(() => uploading = 'Uploading ${i + 1} of ${paths.length}: $name');
        await uploadToDrive(cloud, index, File(paths[i]), name: name, folderPath: target);
        uploaded++;
        await _savePending(target, paths.sublist(i + 1));
      }
      if (cancelUpload) await _savePending(target, const []);
      toast('Uploaded $uploaded file${uploaded == 1 ? '' : 's'}');
    } catch (e) {
      toast('Upload failed after $uploaded: $e');
    }
    if (mounted) setState(() => uploading = null);
    await _sync();
  }

  static const _shareChannel = MethodChannel('auracloud/share');

  /// Files another app shared to AuraCloud: ask for a folder, then upload them.
  Future<void> _takeShared() async {
    try {
      final paths = await _shareChannel.invokeListMethod<String>('take') ?? const <String>[];
      if (paths.isEmpty || !mounted) return;
      if (uploading != null) {
        toast('An upload is already running. Share again when it has finished.');
        return;
      }
      await _drive.restore();
      if (!mounted) return;
      final target = await _pickFolder('Upload ${paths.length} shared file${paths.length == 1 ? '' : 's'} to');
      if (target != null && mounted) await _uploadPaths(paths, target);
    } catch (e) {
      toast('Could not take the shared files: $e');
    }
  }

  /// An existing folder or a new one. Null if the user backed out.
  Future<String?> _pickFolder(String title) async {
    final folders = _drive.byId.values.where(_visible).map((i) => i.folder).where((f) => f.isNotEmpty).toSet().toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    var target = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(title: Text(title), children: [
        SimpleDialogOption(onPressed: () => Navigator.pop(ctx, '+'), child: Text(tr('➕ New folder…'))),
        for (final f in folders) SimpleDialogOption(onPressed: () => Navigator.pop(ctx, f), child: Text(f)),
      ]),
    );
    if (target == '+') {
      final name = await _ask(tr('New folder name'), '');
      target = name == null ? null : _trim(name);
    }
    if (target == null || target.isEmpty) return null;
    final path = target;
    if (_drive.privatePaths.any((p) => path == p || path.startsWith('$p/'))) {
      toast('That is a hidden or trashed folder');
      return null;
    }
    return path;
  }

  final verified = <String>{};

  /// The downloaded file, checked against the SHA-256 in its caption (up to 500 MB).
  Future<File> _fetch(_Item item) async {
    final file = await _fetchRaw(item);
    if (item.hash == null || item.size > 500 * 1024 * 1024 || verified.contains(file.path)) return file;
    if (await _sha256Of(file.path) != item.hash) {
      await file.delete(); // it is fetched again next time
      _media.clear();
      throw StateError(bangla.value ? 'ডাউনলোড নষ্ট হয়েছে, আবার চেষ্টা করুন' : 'The download was damaged. Try again.');
    }
    verified.add(file.path);
    return file;
  }

  Future<File> _fetchRaw(_Item item) async {
    final saved = await offlineCopy(item.id);
    if (saved != null) return saved;
    if (!item.complete) throw StateError('Not all parts have been found yet');
    if (item.parts == 1) return File(await _download((await _lookup(item.messages[0]!)).file));
    final out = File('${(await getTemporaryDirectory()).path}/part_${item.id}_${item.name.replaceAll('/', '_')}');
    final sink = out.openWrite();
    try {
      for (var i = 0; i < item.parts; i++) {
        await sink.addStream(File(await _download((await _lookup(item.messages[i]!)).file)).openRead());
      }
    } finally {
      await sink.close();
    }
    return out;
  }

  /// [_fetch] behind a dialog that shows how much has arrived, with Cancel.
  Future<File?> _fetchShowingProgress(_Item item) async {
    final saved = await offlineCopy(item.id);
    if (saved != null) return saved;
    if (!await _confirmLarge(item)) return null;
    if (!mounted) return null;
    final progress = ValueNotifier<double>(0);
    final nav = Navigator.of(context, rootNavigator: true);
    var cancelled = false, open = true;
    int? current;

    final timer = Timer.periodic(const Duration(milliseconds: 700), (_) async {
      try {
        var have = 0;
        for (var i = 0; i < item.parts && item.messages[i] != null; i++) {
          final id = (await _lookup(item.messages[i]!)).file;
          final f = await cloud.td.call({'@type': 'getFile', 'file_id': id});
          have += f['local']?['downloaded_size'] as int? ?? 0;
          if (f['local']?['is_downloading_active'] == true) current = id;
        }
        if (open && item.size > 0) progress.value = (have / item.size).clamp(0.0, 1.0);
      } catch (_) {} // only the progress display
    });

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(item.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          content: ValueListenableBuilder(
            valueListenable: progress,
            builder: (_, value, __) => Column(mainAxisSize: MainAxisSize.min, children: [
              LinearProgressIndicator(value: value > 0 ? value : null),
              const SizedBox(height: 12),
              Text('${(value * 100).round()}% of ${mb(item.size)}'),
            ]),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                cancelled = true;
                open = false;
                nav.pop();
                final id = current;
                if (id != null) {
                  try {
                    await cloud.td.call({'@type': 'cancelDownloadFile', 'file_id': id, 'only_if_pending': false});
                  } catch (_) {}
                }
              },
              child: Text(tr('Cancel')),
            ),
          ],
        ),
      ),
    );

    try {
      final file = await _fetch(item);
      return cancelled ? null : file;
    } catch (e) {
      if (!cancelled) rethrow;
      return null;
    } finally {
      timer.cancel();
      if (open) {
        open = false;
        nav.pop();
      }
    }
  }

  Future<void> _view(_Item item, List<_Item> list) async {
    if (!item.mime.startsWith('image/')) return _open(item);
    final media = list.where((i) => i.isMedia).toList();
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => _Viewer(this, media, media.indexOf(item))));
    if (mounted) setState(() {});
  }

  /// One change from the viewer. Returns true if it worked.
  Future<bool> _change(_Item item, Map<String, Object?> changes) async {
    try {
      await cloud.ensureOpen();
      await _setMark(item, changes);
      await _drive.save();
      if (mounted) setState(() {});
      return true;
    } catch (e) {
      toast('$e');
      return false;
    }
  }

  Future<void> _offlineSelected() => _each('Saving', (item) async {
        await saveOffline(item.id, item.name, item.size, await _fetch(item));
      });

  /// Starts a video or song while it downloads. False if it is better opened the normal way.
  Future<bool> _stream(_Item item) async {
    if (!item.mime.startsWith('video/') && !item.mime.startsWith('audio/')) return false;
    if (item.parts != 1 || await offlineCopy(item.id) != null) return false;
    await cloud.ensureOpen();
    final id = (await _lookup(item.messages[0]!)).file;
    final f = await cloud.td.call({'@type': 'getFile', 'file_id': id});
    if (f['local']?['is_downloading_completed'] == true) return false; // already on the phone
    final server = await VideoStream.start(id, f['size'] as int);
    try {
      if (mounted) {
        await Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => VideoScreen(null, item.name, stream: server.url)));
      }
    } finally {
      await server.close();
    }
    return true;
  }

  bool limitCache = true;

  /// Keeps downloaded copies under about 1 GB by removing the oldest ones.
  Future<void> _trimCache() async {
    if (!limitCache) return;
    try {
      await cloud.ensureOpen();
      await cloud.td.call({
        '@type': 'optimizeStorage',
        'size': 1073741824,
        'ttl': -1,
        'count': -1,
        'immunity_delay': 3600,
        'return_deleted_file_statistics': false,
        'chat_limit': 0,
      });
    } catch (_) {}
  }

  Future<void> _toggleLimit() async {
    setState(() => limitCache = !limitCache);
    await (await SharedPreferences.getInstance()).setBool('drive_limit_cache', limitCache);
    await _trimCache();
  }

  // by extension too: some voice notes were uploaded without an audio type
  static bool _isAudio(_Item i) =>
      i.mime.startsWith('audio/') ||
      const {'mp3', 'm4a', 'aac', 'wav', 'ogg', 'opus', 'amr', 'flac'}.contains(i.name.split('.').last.toLowerCase());

  /// Plays [list] starting at [item] and shows the player.
  Future<void> _playAudio(_Item item, List<_Item> list) async {
    final songs = list.where(_isAudio).toList();
    final start = songs.indexWhere((i) => i.id == item.id);
    if (start < 0) songs.insert(0, item);
    AudioCenter.instance.play([for (final i in songs) Track(i.id, i.name, () => _fetch(i))], start < 0 ? 0 : start);
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AudioScreen()));
  }

  /// Every audio file in the cloud, newest first.
  Future<void> _allAudio() async {
    final songs = _drive.byId.values.where((i) => i.box.isEmpty && _visible(i) && _isAudio(i)).toList()
      ..sort((a, b) => b.modified.compareTo(a.modified));
    if (songs.isEmpty) {
      toast(bangla.value ? 'কোনো অডিও ফাইল নেই' : 'No audio files yet');
      return;
    }
    await _playAudio(songs.first, songs);
  }

  Future<void> _open(_Item item, {bool share = false}) async {
    try {
      if (!share && _isAudio(item)) {
        await _playAudio(item, listed);
        return;
      }
      if (item.mime.startsWith('video/')) AudioCenter.instance.pause();
      if (!share && await _stream(item)) return;
      final file = await _fetchShowingProgress(item);
      if (file == null) return;
      if (share) {
        await shareLocalFile(file, item.name);
      } else if (item.mime.startsWith('image/')) {
        if (!mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImagePreview(file, item.name)));
      } else if (item.mime.startsWith('video/') || item.mime.startsWith('audio/')) {
        if (!mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => VideoScreen(file, item.name)));
      } else {
        final r = await OpenFilex.open(file.path, type: item.mime.isEmpty ? null : item.mime);
        if (r.type != ResultType.done) toast('Cannot open: ${r.message}');
      }
    } catch (e) {
      _media.clear(); // look the messages up again next time, e.g. after being offline
      _thumbs.clear();
      toast('Could not open: $e');
    }
  }

  Widget _thumbView(_Item item, {int width = 360}) => FutureBuilder<String?>(
        key: ValueKey(item.id),
        future: _thumbnail(item),
        builder: (_, s) => s.data != null
            ? Image.file(File(s.data!), fit: BoxFit.cover, cacheWidth: width)
            : Icon(fileIcon(item.name)),
      );

  List<Widget> _fileSlivers(List<_Item> all, {bool searching = false}) {
    final subfolders = <String, int>{}, sizes = <String, int>{};
    final files = <_Item>[];
    final prefix = folder.isEmpty ? '' : '$folder/';
    for (final item in all) {
      if (view.isNotEmpty || searching) {
        files.add(item); // search results, Archive, Hidden and Trash are plain lists
      } else if (favoritesOnly) {
        if (item.favorite) files.add(item);
      } else if (item.folder == folder) {
        files.add(item);
      } else if (item.folder.startsWith(prefix)) {
        final next = item.folder.substring(prefix.length).split('/').first;
        subfolders[next] = (subfolders[next] ?? 0) + 1;
        sizes[next] = (sizes[next] ?? 0) + item.size;
      }
    }
    final names = subfolders.keys.toList()
      ..sort((a, b) {
        final pa = pins.contains('$prefix$a'), pb = pins.contains('$prefix$b');
        if (pa != pb) return pa ? -1 : 1;
        if (sortBy == 'size') return sizes[b]!.compareTo(sizes[a]!);
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    if (sortBy == 'old') files.sort((a, b) => a.modified.compareTo(b.modified));
    if (sortBy == 'name') files.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (sortBy == 'size') files.sort((a, b) => b.size.compareTo(a.size));
    listed = files;
    final rows = grid ? 0 : files.length;
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        sliver: SliverGrid(
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2, mainAxisSpacing: 10, crossAxisSpacing: 10, mainAxisExtent: 124),
          delegate: SliverChildBuilderDelegate(childCount: names.length, (_, i) {
            final name = names[i];
            return _folderCard(name, '$prefix$name', subfolders[name]!, sizes[name]!);
          }),
        ),
      ),
      SliverList(
        delegate: SliverChildBuilderDelegate(childCount: rows, (_, i) {
          final item = files[i];
          return MetaData(
            metaData: _Pick(item.id),
            behavior: HitTestBehavior.opaque,
            child: Card(
            margin: const EdgeInsets.fromLTRB(12, 3, 12, 3),
            elevation: 0,
            color: Theme.of(context).navigationBarTheme.backgroundColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
            clipBehavior: Clip.antiAlias,
            child: ListTile(
            leading: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox.square(dimension: 48, child: _thumbView(item, width: 120))),
            title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(searching && item.folder.isNotEmpty ? '${mb(item.size)} · ${item.folder}' : mb(item.size),
                maxLines: 1, overflow: TextOverflow.ellipsis),
            selected: selected.contains(item.id),
            trailing: selected.contains(item.id)
                ? const Icon(Icons.check_circle)
                : IconButton(icon: const Icon(Icons.share), onPressed: () => _open(item, share: true)),
            onTap: () => selected.isEmpty ? _view(item, files) : _toggle(item),
          ),
          ),
          );
        }),
      ),
      if (grid)
        SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: columns, mainAxisSpacing: 2, crossAxisSpacing: 2),
          delegate: SliverChildBuilderDelegate(childCount: files.length, (_, i) => _gridTile(files[i], files, name: true)),
        ),
    ];
  }

  List<Widget> _photoSlivers(List<_Item> all) {
    final days = <String, List<_Item>>{};
    for (final item in all.where((i) => i.isMedia && _inGalleryTab(i) && (!favoritesOnly || i.favorite))) {
      final t = DateTime.fromMillisecondsSinceEpoch(item.modified);
      (days[byMonth ? '${_monthName(t.month)} ${t.year}' : _dayLabel(t)] ??= []).add(item);
    }
    listed = all.where((i) => i.isMedia && _inGalleryTab(i) && (!favoritesOnly || i.favorite)).toList();
    return [
      if (view.isEmpty && query == null && !filtered) _onThisDay(all),
      for (final day in days.entries) ...[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
            child: InkWell(
              onTap: () => _selectAll(day.value),
              child: Row(children: [
                Text(day.key, style: Theme.of(context).textTheme.titleMedium),
                const Spacer(),
                Text('Select ${day.value.length}', style: Theme.of(context).textTheme.bodySmall),
              ]),
            ),
          ),
        ),
        SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: columns, mainAxisSpacing: 2, crossAxisSpacing: 2),
          delegate: SliverChildBuilderDelegate(childCount: day.value.length, (_, i) => _gridTile(day.value[i], all)),
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final all = _drive.byId.values.where((i) => i.box == view && _visible(i)).toList()
      ..sort((a, b) => b.modified.compareTo(a.modified));
    final words = (query ?? '').trim().toLowerCase();
    final shown = words.isEmpty
        ? all
        : all.where((i) => i.name.toLowerCase().contains(words) || i.folder.toLowerCase().contains(words)).toList();
    final results = _filter(shown);
    final total = _filter(shown).fold<int>(0, (sum, i) => sum + i.size);
    final atRoot = folder.isEmpty || tab != 0;
    // searching or filtering from Home shows the plain file list
    final home = tab == 2 && view.isEmpty && !filtered && !favoritesOnly && query == null;
    final viewName = const {'ar': 'Archive', 'hd': 'Hidden', 'tr': 'Trash'}[view];
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (selected.isNotEmpty) {
          if (uploading == null) setState(selected.clear);
        } else if (tab == 1 && galleryTab == 3 && album != null) {
          setState(() => album = null);
        } else if (filtered) {
          _clearFilters();
        } else if (query != null) {
          setState(() => query = null);
        } else if (view.isNotEmpty) {
          _show('');
        } else if (!atRoot) {
          setState(() => folder = folder.contains('/') ? folder.substring(0, folder.lastIndexOf('/')) : '');
        } else if (tab != 2 || favoritesOnly) {
          setState(() {
            tab = 2;
            favoritesOnly = false;
          });
        } else if (lastBack != null && DateTime.now().difference(lastBack!) < const Duration(seconds: 2)) {
          SystemNavigator.pop();
        } else {
          lastBack = DateTime.now();
          toast(tr('Press back again to exit'));
        }
      },
      child: Scaffold(
        appBar: selected.isNotEmpty ? _selectionBar() : AppBar(
          leading: view.isEmpty ? null : IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => _show('')),
          title: query != null
              ? TextField(
                  autofocus: true,
                  decoration: const InputDecoration(hintText: 'Search files or folders', border: InputBorder.none),
                  onChanged: (v) => setState(() => query = v),
                )
              : viewName != null || favoritesOnly || !atRoot
                  ? Text(viewName ?? (favoritesOnly ? 'Favorites' : folder.split('/').last))
                  : Row(children: [_mascot(), const SizedBox(width: 8), const Flexible(child: Text('AuraCloud'))]),
          actions: [
            IconButton(
              icon: Icon(query == null ? Icons.search : Icons.close),
              tooltip: 'Search',
              onPressed: () => setState(() => query = query == null ? '' : null),
            ),
            if (view.isEmpty)
              IconButton(
                icon: Icon(favoritesOnly ? Icons.star : Icons.star_border),
                tooltip: 'Favorites',
                onPressed: () => setState(() => favoritesOnly = !favoritesOnly),
              ),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'ar' || v == 'tr') {
                  _show(v);
                } else if (v == 'type' || v == 'month') {
                  _pickFilter(v, shown);
                } else if (v == 'backup') {
                  _backupNow();
                } else if (v == 'recent') {
                  setState(() {
                    recent = true;
                    selected.clear();
                  });
                } else if (v == 'large') {
                  setState(() {
                    large = true;
                    selected.clear();
                  });
                } else if (v == 'cols') {
                  _nextColumns();
                } else if (v == 'dups') {
                  setState(() {
                    duplicates = true;
                    selected.clear();
                  });
                } else if (v == 'lang') {
                  _toggleLanguage();
                } else if (v == 'limit') {
                  _toggleLimit();
                } else if (v == 'freephone') {
                  _freePhone();
                } else if (v == 'export') {
                  _exportList();
                } else if (v == 'chats') {
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ChatsScreen()));
                } else if (v == 'music') {
                  _allAudio();
                } else if (v == 'help') {
                  _help();
                } else if (v == 'shuffle') {
                  _shuffle(shown);
                } else if (v == 'years') {
                  _byYear(shown);
                } else if (v == 'folders') {
                  _biggestFolders(shown);
                } else if (v == 'ask') {
                  _toggleAskLarge();
                } else if (v == 'pending') {
                  _checkPending();
                } else if (v == 'bymonth') {
                  _toggleByMonth();
                } else if (v == 'sort') {
                  _pickSort();
                } else if (v == 'grid') {
                  _setGrid();
                } else if (v == 'space') {
                  _freeSpace();
                } else if (v == 'offline') {
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const OfflineScreen()));
                } else if (v == 'hd') {
                  _openHidden();
                } else if (v == 'all') {
                  if (!loading) _readAgain();
                } else {
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen()));
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: 'lang', child: Text(bangla.value ? 'English' : 'বাংলা ভাষা')),
                PopupMenuItem(value: 'backup', child: Text(tr('Back up now'))),
                PopupMenuItem(value: 'pending', child: Text(tr('What is not backed up?'))),
                PopupMenuItem(value: 'recent', child: Text(tr('Recently added'))),
                PopupMenuItem(value: 'large', child: Text(tr('Large files'))),
                PopupMenuItem(value: 'folders', child: Text(tr('Biggest folders'))),
                PopupMenuItem(value: 'years', child: Text(tr('By year'))),
                PopupMenuItem(value: 'shuffle', child: Text(tr('Shuffle slideshow'))),
                CheckedPopupMenuItem(value: 'ask', checked: askLarge, child: Text(tr('Ask before big downloads'))),
                PopupMenuItem(value: 'cols', child: Text('Grid size: $columns')),
                PopupMenuItem(value: 'type', child: Text(tr('Filter by type'))),
                PopupMenuItem(value: 'month', child: Text(tr('Go to month'))),
                PopupMenuItem(value: 'dups', child: Text(tr('Find duplicates'))),
                if (tab == 1) PopupMenuItem(value: 'bymonth', child: Text(byMonth ? 'Group by day' : 'Group by month')),
                if (tab == 0) PopupMenuItem(value: 'sort', child: Text(tr('Sort by…'))),
                if (tab == 0) PopupMenuItem(value: 'grid', child: Text(grid ? 'Show as list' : 'Show as grid')),
                PopupMenuItem(value: 'freephone', child: Text(bangla.value ? 'ফোনের জায়গা খালি করুন' : 'Free phone space')),
                PopupMenuItem(value: 'export', child: Text(bangla.value ? 'ফাইলের তালিকা সেভ করুন' : 'Export file list')),
                PopupMenuItem(value: 'chats', child: Text(bangla.value ? 'গ্রুপ ও চ্যানেল' : 'Groups & channels')),
                PopupMenuItem(value: 'music', child: Text(bangla.value ? 'অডিও প্লেয়ার' : 'Audio player')),
                PopupMenuItem(value: 'help', child: Text(bangla.value ? 'সাহায্য' : 'Help')),
                CheckedPopupMenuItem(
                    value: 'limit',
                    checked: limitCache,
                    child: Text(bangla.value ? 'ক্যাশ ১ GB-এর মধ্যে রাখুন' : 'Keep cache under 1 GB')),
                PopupMenuItem(value: 'space', child: Text(tr('Free up space'))),
                PopupMenuItem(value: 'ar', child: Text(tr('Archive'))),
                PopupMenuItem(value: 'hd', child: Text(tr('Hidden'))),
                PopupMenuItem(value: 'tr', child: Text(tr('Trash'))),
                PopupMenuItem(value: 'offline', child: Text(tr('Offline files'))),
                PopupMenuItem(value: 'settings', child: Text(tr('Settings'))),
                PopupMenuItem(value: 'all', child: Text(tr('Read everything again'))),
              ],
            ),
          ],
        ),
        floatingActionButton: tab == 0 && !favoritesOnly && view.isEmpty && selected.isEmpty
            ? FloatingActionButton(onPressed: uploading == null ? _upload : null, child: const Icon(Icons.upload_file))
            : null,
        body: Column(children: [
          if (loading || uploading != null) const LinearProgressIndicator(),
          if (uploading != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(children: [
                Expanded(child: Text(uploading!, maxLines: 2, overflow: TextOverflow.ellipsis)),
                if (uploading!.startsWith('Changing folder'))
                  TextButton(onPressed: () => stopFolder = true, child: const Text('Stop')),
                if (bulk) TextButton(onPressed: () => stopFolder = true, child: const Text('Stop')),
                if (uploading!.startsWith('Uploading'))
                  TextButton(
                    onPressed: () {
                      cancelUpload = true;
                      toast('Stopping after this file');
                    },
                    child: Text(tr('Cancel')),
                  ),
              ]),
            ),
          _backupCard(),
          if (!home && (error != null || loading))
            Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Text(error ?? tr('Updating…'))),
          if (tab == 0 && view.isEmpty && folder.isNotEmpty && query == null && !filtered && selected.isEmpty)
            _breadcrumb(),
          if (tab == 1 && view.isEmpty) _galleryBar(),
          if (tab == 1 && view.isEmpty && galleryTab == 3) _albumHeader(),
          if (filtered)
            Wrap(spacing: 8, children: [
              InputChip(
                label: Text([if (recent) 'Recently added', if (large) 'Over 50 MB', if (duplicates) 'Extra copies', if (kind != null) kind!, if (month != null) month!].join(' · ')),
                onDeleted: _clearFilters,
              ),
            ]),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _sync,
              child: GestureDetector(
                onLongPressStart: (d) => _dragStart(d.globalPosition),
                onLongPressMoveUpdate: (d) => _dragTo(d.globalPosition),
                onLongPressEnd: (_) => _dragEnd(),
                onLongPressCancel: _dragEnd,
                child: Scrollbar(
                interactive: true,
                thickness: 10,
                radius: const Radius.circular(5),
                child: CustomScrollView(
                key: PageStorageKey('$tab/$folder/$galleryTab/$album/$words/$kind/$month/$duplicates/$large/$recent'),
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: !loading && error == null && !home && results.isEmpty
                    ? [
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                            const AuraCloudMascotIcon(size: 120, mood: MascotMood.sleepy),
                            const SizedBox(height: 12),
                            Text(bangla.value ? 'এখানে কিছু নেই' : 'Nothing here yet',
                                style: Theme.of(context).textTheme.titleMedium),
                          ]),
                        ),
                      ]
                    : home
                    ? _homeSlivers(all)
                    : tab == 1
                        ? (galleryTab != 3 || view.isNotEmpty
                            ? _photoSlivers(results)
                            : album == null
                                ? _albumSlivers(results)
                                : _photoSlivers(results.where((i) => i.folder == album).toList()))
                        : _fileSlivers(results, searching: words.isNotEmpty || filtered || tab == 2),
              ),
              )),
            ),
          ),
        ]),
        bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
          const AudioMiniBar(),
          if (view.isEmpty)
            SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(30),
                    child: MediaQuery.removePadding(context: context, removeBottom: true, child: _navigation()),
                  ),
                ),
              ),
        ]),
      ),
    );
  }

  static const _tabs = [2, 0, 1]; // the order in the bar: Home, Files, Photos

  Widget _navigation() => NavigationBar(
        selectedIndex: _tabs.indexOf(tab),
        onDestinationSelected: (i) {
          if (i == 3) {
            Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen()));
            return;
          }
          final t = _tabs[i];
          if (t == tab) {
            final list = PrimaryScrollController.maybeOf(context);
            if (list != null && list.hasClients) {
              list.animateTo(0, duration: const Duration(milliseconds: 400), curve: Curves.easeOut);
            }
            if (favoritesOnly || filtered) {
              _clearFilters();
              setState(() => favoritesOnly = false);
            }
            return;
          }
          setState(() {
            tab = t;
            favoritesOnly = false;
            selected.clear();
          });
          SharedPreferences.getInstance().then((p) => p.setInt('drive_tab2', t));
        },
        destinations: [
          NavigationDestination(icon: const Icon(Icons.home_outlined), selectedIcon: const Icon(Icons.home_rounded), label: tr('Home')),
          NavigationDestination(icon: const Icon(Icons.folder_outlined), selectedIcon: const Icon(Icons.folder_rounded), label: tr('Files')),
          NavigationDestination(icon: const Icon(Icons.photo_library_outlined), selectedIcon: const Icon(Icons.photo_library), label: tr('Gallery')),
          NavigationDestination(icon: const Icon(Icons.settings_outlined), label: tr('Settings')),
        ],
      );

  static const _kindIcons = {
    'Videos': Icons.movie_rounded,
    'Photos': Icons.image_rounded,
    'Audio': Icons.music_note_rounded,
    'Documents': Icons.description_rounded,
    'Apps': Icons.apps_rounded,
    'Archives': Icons.folder_zip_rounded,
    'Other files': Icons.insert_drive_file_rounded,
  };

  Widget _panel(List<Widget> children) => SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Material(
            color: Theme.of(context).navigationBarTheme.backgroundColor,
            borderRadius: BorderRadius.circular(24),
            clipBehavior: Clip.antiAlias,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
          ),
        ),
      );

  Widget _row(IconData icon, Color color, String title, String detail, VoidCallback onTap) => ListTile(
        leading: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(color: color.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(14)),
          child: Icon(icon, color: color),
        ),
        title: Text(tr(title)),
        subtitle: Text(tr(detail)),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      );

  DateTime? lastBack;

  /// A row of pictures that scrolls sideways.
  Widget _strip(List<_Item> list) => SliverToBoxAdapter(
        child: SizedBox(
          height: 130,
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            scrollDirection: Axis.horizontal,
            itemCount: list.length,
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ClipRRect(borderRadius: BorderRadius.circular(18), child: SizedBox(width: 104, child: _gridTile(list[i], list))),
            ),
          ),
        ),
      );

  /// Home: the newest media, what takes the space, and the special places.
  List<Widget> _homeSlivers(List<_Item> all) {
    final text = Theme.of(context).textTheme;
    final latest = all.where((i) => i.isMedia).toList()..sort((a, b) => b.messages[0]!.compareTo(a.messages[0]!));
    final recentItems = latest.take(15).toList();
    final count = <String, int>{}, size = <String, int>{};
    var total = 0;
    for (final i in all) {
      final k = _kindOf(i);
      count[k] = (count[k] ?? 0) + 1;
      size[k] = (size[k] ?? 0) + i.size;
      total += i.size;
    }
    final kinds = size.keys.toList()..sort((a, b) => size[b]!.compareTo(size[a]!));
    Color colorOf(String k) => _kindColors[k] ?? _folderColors[3 + k.length % 2];
    Widget heading(String title) => SliverToBoxAdapter(
          child: Padding(padding: const EdgeInsets.fromLTRB(20, 10, 20, 4), child: Text(tr(title), style: text.titleMedium)),
        );

    final favorites = all.where((i) => i.isMedia && i.favorite).take(15).toList();
    List<_Item> inFolder(String path) => all.where((i) => i.folder == path || i.folder.startsWith('$path/')).toList();
    final pinned = pins.where((path) => inFolder(path).isNotEmpty).toList()..sort();
    return [
      if (error != null) SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.all(16), child: Text(error!))),
      _welcome(all),
      if (recentItems.isNotEmpty) ...[
        heading('Recent'),
        SliverToBoxAdapter(
          child: SizedBox(
            height: 150,
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              scrollDirection: Axis.horizontal,
              itemCount: recentItems.length,
              itemBuilder: (_, i) => Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: SizedBox(width: 118, child: _gridTile(recentItems[i], recentItems, name: true)),
                ),
              ),
            ),
          ),
        ),
      ],
      if (favorites.isNotEmpty) ...[heading('Favorites'), _strip(favorites)],
      _onThisDay(all),
      if (pinned.isNotEmpty) ...[
        heading('Pinned folders'),
        _panel([
          for (final path in pinned)
            _row(Icons.push_pin_rounded, colors[path] != null ? Color(colors[path]!) : _folderColors[0], path.split('/').last,
                '${inFolder(path).length} ${tr('files')}', () => _goTo(path)),
        ]),
      ],
      heading('Storage'),
      _panel([
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: _summary(all, total),
        ),
        for (final k in kinds)
          _row(_kindIcons[k]!, colorOf(k), k, '${count[k]} ${tr('files')}, ${mb(size[k]!)}', () => setState(() {
                kind = k;
                tab = 0;
                selected.clear();
              })),
      ]),
      _panel([
        _row(Icons.forum_rounded, _folderColors[4], bangla.value ? 'গ্রুপ ও চ্যানেল' : 'Groups & channels',
            bangla.value ? 'অন্য চ্যাটের ছবি ও ভিডিও' : 'Photos and videos from your chats',
            () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ChatsScreen()))),
        _row(Icons.star_rounded, _folderColors[2], 'Favorites', 'Files you starred', () => setState(() {
              tab = 0;
              favoritesOnly = true;
              selected.clear();
            })),
        _row(Icons.offline_pin_rounded, _folderColors[1], 'Offline files', 'Open without internet',
            () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const OfflineScreen()))),
        _row(Icons.archive_rounded, _folderColors[4], 'Archive', 'Kept out of the main lists', () => _show('ar')),
        _row(Icons.visibility_off_rounded, _folderColors[0], 'Hidden', 'Only visible here', _openHidden),
        _row(Icons.swap_vert_rounded, _folderColors[1], 'Transfer history', 'Uploads and downloads',
            () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HistoryScreen()))),
        _row(Icons.delete_rounded, _folderColors[3], 'Trash', 'Restore or delete forever', () => _show('tr')),
      ]),
      const SliverToBoxAdapter(child: SizedBox(height: 80)),
    ];
  }
}

/// Full-screen photos: swipe for the next one, pinch or double-tap to zoom.
class _Viewer extends StatefulWidget {
  final _DriveHomeState home;
  final List<_Item> items;
  final int start;
  final bool autoPlay;
  const _Viewer(this.home, this.items, this.start, {this.autoPlay = false});
  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  late int index = widget.start;
  late final pages = PageController(initialPage: widget.start);
  final files = <String, Future<File>>{};
  final zoom = TransformationController();
  bool zoomed = false;
  Timer? slides;
  int seconds = 4;

  void _nextSpeed() {
    final wasRunning = slides != null;
    if (wasRunning) _slideshow();
    seconds = seconds == 4 ? 8 : seconds == 8 ? 2 : 4;
    toast(bangla.value ? 'প্রতি ছবি $seconds সেকেন্ড' : '$seconds seconds per photo');
    if (wasRunning) _slideshow();
    setState(() {});
  }

  void _slideshow() {
    if (slides != null) {
      setState(() {
        slides!.cancel();
        slides = null;
      });
      return;
    }
    setState(() {
      slides = Timer.periodic(Duration(seconds: seconds), (_) {
        if (index >= widget.items.length - 1) {
          _slideshow();
        } else if (!zoomed) {
          pages.nextPage(duration: const Duration(milliseconds: 400), curve: Curves.easeInOut);
        }
      });
    });
  }

  _Item get item => widget.items[index];

  @override
  void initState() {
    super.initState();
    if (widget.autoPlay) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _slideshow();
      });
    }
  }

  Future<File> _file(_Item i) => files[i.id] ??= widget.home._fetch(i);

  @override
  void dispose() {
    slides?.cancel();
    pages.dispose();
    zoom.dispose();
    super.dispose();
  }

  void _toggleZoom() {
    setState(() {
      zoomed = !zoomed;
      zoom.value = zoomed ? Matrix4.diagonal3Values(2.5, 2.5, 1) : Matrix4.identity();
    });
  }

  Future<void> _share() async {
    try {
      await shareLocalFile(await _file(item), item.name);
    } catch (e) {
      files.remove(item.id);
      toast('Share failed: $e');
    }
  }

  Future<void> _offline() async {
    try {
      final i = item;
      await saveOffline(i.id, i.name, i.size, await _file(i));
      toast('Available offline: ${i.name}');
    } catch (e) {
      toast('Could not save: $e');
    }
  }

  Future<void> _trash() async {
    if (await widget.home._change(item, {'tr': DateTime.now().millisecondsSinceEpoch})) {
      widget.home._offerUndo([item.id]);
      if (mounted) Navigator.of(context).pop();
    }
  }

  /// Rename, move, download and "open with", without leaving the viewer.
  Future<void> _more(String action) async {
    final i = item;
    try {
      if (action == 'phone') {
        await widget.home._onOne(i, widget.home._downloadSelected);
      } else if (action == 'rename') {
        await widget.home._onOne(i, widget.home._rename);
      } else if (action == 'move') {
        await widget.home._onOne(i, widget.home._move);
      } else {
        final r = await OpenFilex.open((await _file(i)).path, type: i.mime.isEmpty ? null : i.mime);
        if (r.type != ResultType.done) toast('Cannot open: ${r.message}');
      }
    } catch (e) {
      toast('$e');
    }
    if (mounted) setState(() {});
  }

  void _info() {
    final t = DateTime.fromMillisecondsSinceEpoch(item.modified);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Details'),
        content: SelectableText('${item.name}\n\nFolder: ${item.folder.isEmpty ? '-' : item.folder}\n'
            'Size: ${mb(item.size)}\nDate: ${t.day}/${t.month}/${t.year}'),
        actions: [
          if (item.box.isEmpty && item.folder.isNotEmpty)
            TextButton(
              onPressed: () {
                final path = item.folder;
                Navigator.pop(ctx);
                Navigator.of(context).pop(); // leave the viewer
                widget.home._goTo(path);
              },
              child: const Text('Open folder'),
            ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Close'))),
        ],
      ),
    );
  }

  Widget _page(_Item i) {
    final preview = widget.home._thumbView(i, width: 720);
    if (i.mime.startsWith('video/')) {
      return Stack(fit: StackFit.expand, children: [
        preview,
        Center(
          child: IconButton(
            iconSize: 72,
            icon: const Icon(Icons.play_circle, color: Colors.white),
            onPressed: () => widget.home._open(i),
          ),
        ),
      ]);
    }
    return FutureBuilder<File>(
      future: _file(i),
      builder: (_, s) {
        if (s.hasError) return Center(child: Text('Could not load: ${s.error}', textAlign: TextAlign.center));
        if (!s.hasData) {
          // the small picture while the real one downloads
          return Stack(fit: StackFit.expand, children: [preview, const Center(child: CircularProgressIndicator())]);
        }
        return GestureDetector(
          onDoubleTap: _toggleZoom,
          child: InteractiveViewer(
            transformationController: i.id == item.id ? zoom : null,
            maxScale: 6,
            onInteractionEnd: (_) {
              final on = zoom.value.getMaxScaleOnAxis() > 1.05;
              if (on != zoomed) setState(() => zoomed = on);
            },
            child: Center(child: Image.file(s.data!, cacheWidth: 2160)),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          title: Text('${index + 1} / ${widget.items.length}'),
          actions: [
            IconButton(
              icon: Icon(item.favorite ? Icons.star : Icons.star_border),
              tooltip: 'Favorite',
              onPressed: () async {
                await widget.home._change(item, {'fv': item.favorite ? null : true});
                if (mounted) setState(() {});
              },
            ),
            IconButton(icon: const Icon(Icons.share), tooltip: 'Share', onPressed: _share),
            IconButton(icon: const Icon(Icons.delete_outline), tooltip: 'Move to Trash', onPressed: item.box == 'tr' ? null : _trash),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'info') {
                  _info();
                } else if (v == 'speed') {
                  _nextSpeed();
                } else if (v == 'slides') {
                  _slideshow();
                } else if (v == 'offline') {
                  _offline();
                } else {
                  _more(v);
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: 'speed', child: Text('${bangla.value ? 'স্লাইডের গতি' : 'Slide time'}: ${seconds}s')),
                PopupMenuItem(value: 'slides', child: Text(slides == null ? 'Slideshow' : 'Stop slideshow')),
                PopupMenuItem(value: 'phone', child: Text(tr('Download to phone'))),
                PopupMenuItem(value: 'offline', child: Text(tr('Save for offline'))),
                if (item.box.isEmpty) PopupMenuItem(value: 'rename', child: Text(tr('Rename'))),
                if (item.box.isEmpty) PopupMenuItem(value: 'move', child: Text(tr('Move to folder'))),
                PopupMenuItem(value: 'open', child: Text(tr('Open with…'))),
                PopupMenuItem(value: 'info', child: Text(tr('Details'))),
              ],
            ),
          ],
        ),
        body: PageView.builder(
          controller: pages,
          physics: zoomed ? const NeverScrollableScrollPhysics() : null,
          itemCount: widget.items.length,
          onPageChanged: (i) => setState(() {
            index = i;
            zoom.value = Matrix4.identity();
            zoomed = false;
          }),
          itemBuilder: (_, i) => _page(widget.items[i]),
        ),
      );
}

/// Marks a tile or row, so that a dragging finger can tell which file it is over.
class _Pick {
  final String id;
  const _Pick(this.id);
}

/// Off the screen's thread, so that hashing a large file does not freeze it.
Future<String> _sha256Of(String path) =>
    Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString());
