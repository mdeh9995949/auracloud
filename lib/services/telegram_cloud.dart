// AuraCloud storage layer.
//   One private forum supergroup ("AuraCloud Storage") -> one forum topic per folder.
//   Each file (or each part of a big file) is a document message; the caption is a JSON manifest.
// TDLib renamed topic fields in recent versions (message_thread_id -> topic_id). Requests below
// send both spellings; TDLib's JSON parser ignores the one it does not know.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'chunker.dart';
import 'td_client.dart';

export 'td_client.dart' show TdException;

/// Telegram only allows these 6 topic icon colors, so they double as folder color labels.
const kLabelColors = [0x6FB9F0, 0xFFD67E, 0xCB86DB, 0x8EEE98, 0xFF93B2, 0xFB6F5F];
const kStorageTitle = 'AuraCloud Storage';
const kBackupsFolder = 'Backups';
const kAuthReady = 'authorizationStateReady';
const _kLock = 'td_lock';

class CloudFolder {
  final int threadId;
  final String name;
  final int color;
  const CloudFolder(this.threadId, this.name, this.color);
}

class CloudFile {
  final String name;
  final int size, date, threadId;
  final List<int> fileIds, messageIds; // all parts, in order
  const CloudFile(this.name, this.size, this.date, this.threadId, this.fileIds, this.messageIds);
}

class LoginRequiredException implements Exception {
  @override
  String toString() => 'Telegram login required. Open AuraCloud and sign in.';
}

class TdBusyException implements Exception {
  @override
  String toString() => 'Telegram is in use by another AuraCloud task. Try again shortly.';
}

class TelegramCloud {
  TdClient td = TdClient();
  final authState = StreamController<String>.broadcast();
  final authErrors = StreamController<String>.broadcast();
  String state = 'authorizationStateClosed';
  int? chatId;
  int partSize = kPartBytesFree;
  bool wasReady = false;

  int? _apiId;
  String? _apiHash;
  bool _background = false, _started = false, _paramsSent = false;
  int _busy = 0;
  Timer? _hb;
  Future<void>? _opening;
  final _owner = const Uuid().v4();
  final _sendDone = <int, Completer<void>>{};

  bool get isOpen => _started;
  bool get isReady => _started && state == kAuthReady;
  bool get busy => _busy > 0;
  bool get hasCredentials => _apiId != null;

  // ---- lifecycle -------------------------------------------------------------------------
  /// Credentials come from https://my.telegram.org (entered on the login screen and kept in
  /// flutter_secure_storage). [background] = running inside the WorkManager isolate.
  Future<void> init({required int apiId, required String apiHash, bool background = false}) async {
    _apiId = apiId;
    _apiHash = apiHash;
    _background = background;
    await _open();
  }

  Future<void> _open() async {
    if (_started) return;
    if (!await _acquire(wait: _background ? Duration.zero : const Duration(minutes: 3))) {
      throw TdBusyException();
    }
    td = TdClient();
    _paramsSent = false;
    try {
      await td.start();
    } catch (_) {
      await _release();
      rethrow;
    }
    _started = true;
    _hb = Timer.periodic(const Duration(seconds: 20), (_) => _touchLock());
    td.updates.listen(_onUpdate);
    // TDLib only starts delivering updates after the first request.
    final st = await td.call({'@type': 'getAuthorizationState'});
    await _handleAuth(st['@type'] as String);
  }

  /// Re-opens TDLib if the app released it (see AuraApp lifecycle) and loads the storage chat.
  Future<void> ensureOpen() {
    final o = _opening;
    if (o != null) return o;
    if (_started) return Future.value();
    if (_apiId == null || _apiHash == null) return Future.error(StateError('Telegram not initialised'));
    return _opening = () async {
      try {
        await _open();
        await waitReady();
        if (chatId != null) await td.call({'@type': 'getChat', 'chat_id': chatId});
      } finally {
        _opening = null;
      }
    }();
  }

  Future<void> close() async {
    if (!_started) return;
    final closed = authState.stream
        .firstWhere((s) => s == 'authorizationStateClosed', orElse: () => '')
        .timeout(const Duration(seconds: 10), onTimeout: () => '');
    try {
      await td.call({'@type': 'close'}).timeout(const Duration(seconds: 10));
    } catch (_) {}
    await closed;
    _hb?.cancel();
    td.dispose();
    _started = false;
    _paramsSent = false;
    state = 'authorizationStateClosed';
    await _release();
  }

  // ---- auth ------------------------------------------------------------------------------
  Future<void> _onUpdate(Map<String, dynamic> u) async {
    try {
      switch (u['@type']) {
        case 'updateAuthorizationState':
          await _handleAuth(u['authorization_state']['@type'] as String);
        case 'updateMessageSendSucceeded':
          _sendDone.remove(u['old_message_id'])?.complete();
        case 'updateMessageSendFailed':
          _sendDone.remove(u['old_message_id'])?.completeError(
              TdException(u['error']['code'] as int? ?? 0, '${u['error']['message']}'));
      }
    } catch (e) {
      authErrors.add('$e');
    }
  }

  Future<void> _handleAuth(String s) async {
    state = s;
    if (s == kAuthReady) wasReady = true;
    authState.add(s);
    if (s == 'authorizationStateWaitTdlibParameters' && !_paramsSent) {
      _paramsSent = true;
      final dir = await getApplicationSupportDirectory();
      await td.call({
        '@type': 'setTdlibParameters',
        'use_test_dc': false,
        'database_directory': '${dir.path}/td_db',
        'files_directory': '${dir.path}/td_files',
        'database_encryption_key': await _dbKey(),
        'use_file_database': true,
        'use_chat_info_database': true,
        'use_message_database': true,
        'use_secret_chats': false,
        'api_id': _apiId,
        'api_hash': _apiHash,
        'system_language_code': 'en',
        'device_model': 'Android',
        'system_version': 'Android',
        'application_version': '1.0.0',
      });
    }
  }

  Future<String> _dbKey() async {
    const store = FlutterSecureStorage();
    var k = await store.read(key: 'td_db_key');
    if (k == null) {
      final r = Random.secure();
      k = base64.encode(List<int>.generate(32, (_) => r.nextInt(256)));
      await store.write(key: 'td_db_key', value: k);
    }
    return k;
  }

  /// Completes when logged in; fails with [LoginRequiredException] if a login step is needed.
  Future<void> waitReady({Duration timeout = const Duration(seconds: 60)}) {
    bool needsLogin(String s) => s.startsWith('authorizationStateWait') && s != 'authorizationStateWaitTdlibParameters';
    if (state == kAuthReady) return Future.value();
    if (needsLogin(state)) return Future.error(LoginRequiredException());
    final c = Completer<void>();
    late StreamSubscription<String> sub;
    sub = authState.stream.listen((s) {
      if (c.isCompleted) return;
      if (s == kAuthReady) {
        c.complete();
      } else if (needsLogin(s)) {
        c.completeError(LoginRequiredException());
      }
    });
    return c.future.timeout(timeout).whenComplete(sub.cancel);
  }

  Future<void> sendPhone(String phone) => td.call({'@type': 'setAuthenticationPhoneNumber', 'phone_number': phone});
  Future<void> sendCode(String code) => td.call({'@type': 'checkAuthenticationCode', 'code': code});
  Future<void> sendPassword(String pw) => td.call({'@type': 'checkAuthenticationPassword', 'password': pw});

  // ---- cross-isolate lock (WorkManager isolate vs UI isolate must never share TDLib) --------
  Future<bool> _acquire({required Duration wait}) async {
    final p = await SharedPreferences.getInstance();
    final end = DateTime.now().add(wait);
    while (true) {
      await p.reload();
      final v = (p.getString(_kLock) ?? '').split('|');
      final owner = v.first;
      final ts = v.length > 1 ? int.tryParse(v[1]) ?? 0 : 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      // There is only ever one app screen, so a lock left by an earlier screen is dead:
      // take it at once. A lock held by the background backup is still respected.
      final deadScreen = !_background && v.length > 2 && v[2] == 'ui';
      if (owner.isEmpty || owner == _owner || deadScreen || now - ts > 60000) {
        await p.setString(_kLock, '$_owner|$now|${_background ? 'bg' : 'ui'}');
        return true;
      }
      if (DateTime.now().isAfter(end)) return false;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }

  Future<void> _touchLock() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kLock, '$_owner|${DateTime.now().millisecondsSinceEpoch}|${_background ? 'bg' : 'ui'}');
  }

  Future<void> _release() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    if ((p.getString(_kLock) ?? '').startsWith('$_owner|')) await p.setString(_kLock, '');
  }

  // ---- storage chat + folders ------------------------------------------------------------
  Map<String, dynamic> _req0(Map<String, dynamic> r) => r;
  Future<Map<String, dynamic>> _req(Map<String, dynamic> r) async {
    await ensureOpen();
    return td.call(_req0(r));
  }

  Map<String, dynamic> _topic(int id) => {
        'message_thread_id': id,
        'topic_id': {'@type': 'messageTopicForum', 'forum_topic_id': id},
      };
  int _topicId(Map i) => (i['message_thread_id'] ?? i['forum_topic_id']) as int;

  /// Supergroup id if [id] is a group (not a channel) with the storage title, else null.
  Future<int?> _storageGroup(int id) async {
    try {
      final c = await td.call({'@type': 'getChat', 'chat_id': id});
      final type = c['type'];
      if (c['title'] != kStorageTitle || type?['@type'] != 'chatTypeSupergroup') return null;
      if (type['is_channel'] == true) return null;
      return type['supergroup_id'] as int;
    } catch (_) {
      return null;
    }
  }

  /// Finds or creates the private forum group, then makes sure a "Backups" folder exists.
  Future<void> ensureStorage() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    final me = await td.call({'@type': 'getMe'});
    partSize = me['is_premium'] == true ? kPartBytesPremium : kPartBytesFree;

    // Only a real group can hold Topics, so channels are always skipped.
    chatId = null;
    final saved = p.getInt('storage_chat');
    if (saved != null && await _storageGroup(saved) != null) chatId = saved;

    if (chatId == null) {
      // Load the chat list first, so that existing groups can be found.
      try {
        for (var i = 0; i < 50; i++) {
          await td.call({'@type': 'loadChats', 'chat_list': {'@type': 'chatListMain'}, 'limit': 100});
        }
      } catch (_) {} // TDLib returns an error once everything is loaded
      for (final method in ['searchChats', 'searchChatsOnServer']) {
        final found = await td.call({'@type': method, 'query': kStorageTitle, 'limit': 20});
        for (final id in (found['chat_ids'] as List? ?? const [])) {
          if (await _storageGroup(id as int) != null) {
            chatId = id;
            break;
          }
        }
        if (chatId != null) break;
      }
    }

    if (chatId == null) {
      final c = await td.call({
        '@type': 'createNewSupergroupChat',
        'title': kStorageTitle,
        'is_forum': true,
        'is_channel': false,
        'description': 'Private AuraCloud storage',
      });
      chatId = c['id'] as int;
    }

    // Folders are forum topics: switch Topics on if the group does not have them.
    final groupId = await _storageGroup(chatId!);
    if (groupId == null) {
      throw TdException(0, 'Storage chat is not a group. Create a group named "$kStorageTitle" with Topics on.');
    }
    final group = await td.call({'@type': 'getSupergroup', 'supergroup_id': groupId});
    if (group['is_forum'] != true) {
      await td.call({
        '@type': 'toggleSupergroupIsForum',
        'supergroup_id': groupId,
        'is_forum': true,
        'has_forum_tabs': false,
      });
    }
    await p.setInt('storage_chat', chatId!);
    await ensureFolder(kBackupsFolder, colorIdx: 3);
  }

  Future<CloudFolder> createFolder(String name, int colorIdx) async {
    final c = kLabelColors[colorIdx % kLabelColors.length];
    final r = await _req({
      '@type': 'createForumTopic',
      'chat_id': chatId,
      'name': name,
      'icon': {'@type': 'forumTopicIcon', 'color': c, 'custom_emoji_id': '0'},
    });
    return CloudFolder(_topicId(r), name, c);
  }

  Future<List<CloudFolder>> listFolders() async {
    final r = await _req({
      '@type': 'getForumTopics',
      'chat_id': chatId,
      'query': '',
      'offset_date': 0,
      'offset_message_id': 0,
      'offset_message_thread_id': 0,
      'offset_forum_topic_id': 0,
      'limit': 100,
    });
    final out = <CloudFolder>[];
    for (final t in (r['topics'] as List? ?? const [])) {
      final i = t['info'] as Map;
      out.add(CloudFolder(_topicId(i), i['name'] as String, (i['icon']?['color'] as int?) ?? kLabelColors[0]));
    }
    return out;
  }

  /// Returns the folder named [name], creating it when missing.
  Future<CloudFolder> ensureFolder(String name, {int colorIdx = 0}) async {
    for (final f in await listFolders()) {
      if (f.name == name) return f;
    }
    return createFolder(name, colorIdx);
  }

  // ---- files -----------------------------------------------------------------------------
  Future<T> _track<T>(Future<T> Function() job) async {
    _busy++;
    try {
      return await job();
    } finally {
      _busy--;
    }
  }

  /// Uploads [f] into [folder]; files above [partSize] are split into parts automatically.
  Future<void> upload(File f, CloudFolder folder, {String? name, void Function(double)? onProgress}) async {
    final title = name ?? f.uri.pathSegments.last;
    try {
      await _upload(f, folder, name: name, onProgress: onProgress);
      await logTransfer('upload', title, folder.name);
    } catch (e) {
      await logTransfer('upload', title, folder.name, error: '$e');
      rethrow;
    }
  }

  Future<void> _upload(File f, CloudFolder folder, {String? name, void Function(double)? onProgress}) =>
      _track(() async {
        await ensureOpen();
        final fname = name ?? f.uri.pathSegments.last;
        final total = await f.length();
        final split = await splitFile(f, await getTemporaryDirectory(), partSize: partSize, name: fname);
        final id = const Uuid().v4();
        try {
          for (var i = 0; i < split.parts.length; i++) {
            final caption = jsonEncode({'v': 1, 'id': id, 'name': fname, 'part': i + 1, 'of': split.parts.length, 'size': total});
            final m = await td.call({
              '@type': 'sendMessage',
              'chat_id': chatId,
              ..._topic(folder.threadId),
              'input_message_content': {
                '@type': 'inputMessageDocument',
                // TDLib 1.8.71+ wraps the file in inputDocument.
                'document': {
                  '@type': 'inputDocument',
                  'document': {'@type': 'inputFileLocal', 'path': split.parts[i].path},
                  'disable_content_type_detection': true, // keep photos/videos as original files
                },
                'caption': {'@type': 'formattedText', 'text': caption},
              },
            });
            final done = Completer<void>();
            _sendDone[m['id'] as int] = done;
            await done.future;
            if (split.tempDir != null) await split.parts[i].delete();
            onProgress?.call((i + 1) / split.parts.length);
          }
        } finally {
          if (split.tempDir != null && await split.tempDir!.exists()) await split.tempDir!.delete(recursive: true);
        }
      });

  /// Posts [file] with [caption] to a chat and waits until Telegram has it.
  Future<void> sendDocument(int chat, File file, String caption, {File? thumbnail}) => _track(() async {
        await ensureOpen();
        await td.call({'@type': 'getChat', 'chat_id': chat});
        final m = await td.call({
          '@type': 'sendMessage',
          'chat_id': chat,
          'input_message_content': {
            '@type': 'inputMessageDocument',
            'document': {
              '@type': 'inputDocument',
              'document': {'@type': 'inputFileLocal', 'path': file.path},
              if (thumbnail != null)
                'thumbnail': {
                  '@type': 'inputThumbnail',
                  'thumbnail': {'@type': 'inputFileLocal', 'path': thumbnail.path},
                  'width': 0,
                  'height': 0,
                },
              'disable_content_type_detection': true,
            },
            'caption': {'@type': 'formattedText', 'text': caption},
          },
        });
        final done = Completer<void>();
        _sendDone[m['id'] as int] = done;
        await done.future;
      });

  /// Lists logical files (parts merged). [folder] == null searches every folder.
  Future<List<CloudFile>> listFiles({CloudFolder? folder, String query = '', String box = ''}) async {
    final boxes = await _boxes();
    final groups = <String, List<Map<String, dynamic>>>{};
    var from = 0;
    for (var page = 0; page < 100; page++) {
      final r = await _req({
        '@type': 'searchChatMessages',
        'chat_id': chatId,
        if (folder != null) ..._topic(folder.threadId),
        'query': '',
        'from_message_id': from,
        'offset': 0,
        'limit': 100,
        'filter': {'@type': 'searchMessagesFilterDocument'},
      });
      final msgs = (r['messages'] as List?) ?? const [];
      for (final m in msgs) {
        final cap = m['content']?['caption']?['text'];
        if (cap is! String) continue;
        Map<String, dynamic> meta;
        try {
          meta = Map<String, dynamic>.from(jsonDecode(cap) as Map);
        } catch (_) {
          continue; // not one of ours
        }
        if (meta['id'] is! String) continue;
        groups.putIfAbsent(meta['id'] as String, () => []).add({
          ...meta,
          'fid': m['content']['document']['document']['id'],
          'mid': m['id'],
          'date': m['date'],
          'tid': m['message_thread_id'] ?? m['topic_id']?['forum_topic_id'] ?? 0,
        });
      }
      from = (r['next_from_message_id'] as int?) ?? 0;
      if (msgs.isEmpty || from == 0) break;
    }
    final q = query.trim().toLowerCase();
    final out = <CloudFile>[];
    for (final g in groups.values) {
      if (g.length < (g.first['of'] as int)) continue; // incomplete upload
      g.sort((a, b) => (a['part'] as int).compareTo(b['part'] as int));
      final name = g.first['name'] as String;
      if (q.isNotEmpty && !name.toLowerCase().contains(q)) continue;
      final first = '${g.first['mid']}';
      if ((boxes[first] ?? '') != box) continue;
      out.add(CloudFile(name, g.first['size'] as int, g.first['date'] as int, g.first['tid'] as int,
          [for (final e in g) e['fid'] as int], [for (final e in g) e['mid'] as int]));
    }
    out.sort((a, b) => b.date.compareTo(a.date));
    return out;
  }

  /// Downloads every part and returns the original file (joined when split).
  Future<File> download(CloudFile f) => _track(() async {
        await ensureOpen();
        final parts = <File>[];
        for (final id in f.fileIds) {
          final r = await td.call({'@type': 'downloadFile', 'file_id': id, 'priority': 16, 'offset': 0, 'limit': 0, 'synchronous': true});
          final path = r['local']?['path'] as String?;
          if (path == null || path.isEmpty || r['local']['is_downloading_completed'] != true) {
            throw StateError('Download failed for ${f.name}');
          }
          parts.add(File(path));
        }
        if (parts.length == 1) return parts.first;
        final dir = Directory('${(await getTemporaryDirectory()).path}/aura_downloads');
        final joined = await joinParts(parts, File('${dir.path}/${f.name}'), expectedSize: f.size);
        for (final id in f.fileIds) {
          try {
            await td.call({'@type': 'deleteFile', 'file_id': id}); // free the part copies
          } catch (_) {}
        }
        return joined;
      });

  // Trash, Archive and Hidden are lists kept on this phone; the file stays in Telegram.
  static const _boxNames = ['trash', 'archive', 'hidden'];

  /// Message id -> the box it was moved to.
  Future<Map<String, String>> _boxes() async {
    final p = await SharedPreferences.getInstance();
    await p.reload(); // the background task has its own copy
    return {
      for (final box in _boxNames)
        for (final id in p.getStringList('${box}_ids') ?? const <String>[]) id: box,
    };
  }

  /// Moves [f] to 'trash', 'archive' or 'hidden'; '' puts it back in the normal lists.
  Future<void> moveTo(CloudFile f, String box) async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    final id = '${f.messageIds.first}';
    for (final name in _boxNames) {
      final ids = (p.getStringList('${name}_ids') ?? const <String>[]).toSet();
      final changed = name == box ? ids.add(id) : ids.remove(id);
      if (changed) await p.setStringList('${name}_ids', ids.toList());
    }
  }

  /// Moves [f] to Trash.
  Future<void> deleteFile(CloudFile f) => moveTo(f, 'trash');

  Future<void> deleteForever(CloudFile f) async {
    await _req({'@type': 'deleteMessages', 'chat_id': chatId, 'message_ids': f.messageIds, 'revoke': true});
    await moveTo(f, '');
  }

  /// Deletes TDLib's local file cache. Returns freed bytes.
  Future<int> clearTdCache() async {
    if (!isReady) return 0;
    final r = await td.call({
      '@type': 'optimizeStorage',
      'size': 0,
      'ttl': 0,
      'count': 0,
      'immunity_delay': 0,
      'file_types': [],
      'chat_ids': [],
      'exclude_chat_ids': [],
      'return_deleted_file_statistics': true,
      'chat_limit': 0,
    });
    return (r['size'] as num?)?.toInt() ?? 0;
  }
}

// ---- transfer history, kept on this phone -------------------------------------------------
const kTransferLog = 'transfer_log';

/// Remembers the latest 200 transfers. Never throws: history must not break a transfer.
Future<void> logTransfer(String type, String name, String where, {String? error}) async {
  try {
    final p = await SharedPreferences.getInstance();
    await p.reload(); // the background task writes here too
    final log = [
      jsonEncode({'t': DateTime.now().millisecondsSinceEpoch, 'type': type, 'name': name, 'where': where, 'error': error}),
      ...?p.getStringList(kTransferLog),
    ];
    await p.setStringList(kTransferLog, log.take(200).toList());
  } catch (_) {}
}
