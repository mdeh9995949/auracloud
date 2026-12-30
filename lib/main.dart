import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'services/backup_service.dart';
import 'services/memory_service.dart';
import 'services/security_service.dart';
import 'services/telegram_cloud.dart';
import 'ui/common.dart';
import 'ui/faces_screen.dart';
import 'ui/favorites.dart';
import 'ui/gallery_screen.dart';
import 'ui/mascot.dart';
import 'ui/offline.dart';
import 'ui/teledrive.dart';

final cloud = TelegramCloud();
const _secure = FlutterSecureStorage();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AuraApp());
  cleanShared().ignore();
}

/// AuraCloud's look: a deep indigo night with a violet and teal glow.
ThemeData auraTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final page = dark ? const Color(0xFF121022) : const Color(0xFFF7F6FD);
  final panel = dark ? const Color(0xFF1C1935) : Colors.white;
  final scheme = ColorScheme.fromSeed(seedColor: Color(accentColor.value), brightness: brightness)
      .copyWith(surface: page, tertiary: const Color(0xFF2FC5A8));
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: page,
    appBarTheme: AppBarTheme(
      backgroundColor: page,
      scrolledUnderElevation: 0,
      titleTextStyle: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -0.4, color: scheme.onSurface),
    ),
    navigationBarTheme: NavigationBarThemeData(backgroundColor: panel, height: 68),
    bottomSheetTheme: BottomSheetThemeData(backgroundColor: panel, showDragHandle: true),
    dialogTheme: DialogThemeData(backgroundColor: panel, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
    listTileTheme: ListTileThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18))),
    popupMenuTheme: PopupMenuThemeData(color: panel, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
    floatingActionButtonTheme: FloatingActionButtonThemeData(backgroundColor: scheme.primary, foregroundColor: scheme.onPrimary),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
  );
}

/// System, light or dark, as chosen in Settings.
final themeMode = ValueNotifier(ThemeMode.system);
final accentColor = ValueNotifier(0xFF7C6CF0);

class AuraApp extends StatefulWidget {
  const AuraApp({super.key});
  @override
  State<AuraApp> createState() => _AuraAppState();
}

class _AuraAppState extends State<AuraApp> with WidgetsBindingObserver {
  DateTime? _pausedAt;
  Timer? _releaseTimer;
  bool _lockShown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SharedPreferences.getInstance().then((p) {
      themeMode.value = ThemeMode.values[p.getInt('theme') ?? 0];
      accentColor.value = p.getInt('accent') ?? accentColor.value;
      bangla.value = p.getBool('lang_bn') ?? false;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// After 2 minutes in the background the app hands TDLib back, so the WorkManager job can use it.
  /// Any later Telegram call re-opens TDLib automatically (TelegramCloud.ensureOpen).
  void _scheduleRelease() {
    _releaseTimer?.cancel();
    _releaseTimer = Timer(const Duration(minutes: 2), () async {
      if (!cloud.isReady) return;
      if (cloud.busy) return _scheduleRelease();
      await cloud.close();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) async {
    if (s == AppLifecycleState.paused) {
      _pausedAt = DateTime.now();
      _scheduleRelease();
    } else if (s == AppLifecycleState.resumed) {
      _releaseTimer?.cancel();
      final at = _pausedAt;
      _pausedAt = null;
      if (cloud.wasReady && !cloud.isOpen) unawaited(cloud.ensureOpen().catchError((_) {}));
      if (at != null && DateTime.now().difference(at) > const Duration(seconds: 60) && await hasPin()) {
        _showLock();
      }
    }
  }

  Future<void> _showLock() async {
    if (_lockShown) return;
    _lockShown = true;
    await navKey.currentState?.push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const PinScreen()));
    _lockShown = false;
  }

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF6C5CE7);
    return ListenableBuilder(
      listenable: Listenable.merge([themeMode, accentColor]),
      builder: (_, __) => MaterialApp(
      themeMode: themeMode.value,
      title: 'AuraCloud',
      navigatorKey: navKey,
      scaffoldMessengerKey: messengerKey,
      theme: auraTheme(Brightness.light),
      darkTheme: auraTheme(Brightness.dark),
      home: const BootScreen(),
    ),
    );
  }
}

// ============================ 1) App lock ============================
class BootScreen extends StatefulWidget {
  const BootScreen({super.key});
  @override
  State<BootScreen> createState() => _BootScreenState();
}

class _BootScreenState extends State<BootScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _go());
  }

  Future<void> _go() async {
    final locked = await hasPin();
    if (!mounted) return;
    if (locked) {
      await Navigator.of(context).push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const PinScreen()));
      if (!mounted) return;
    }
    Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => const LoginScreen()));
  }

  @override
  Widget build(BuildContext context) => const Scaffold(body: Center(child: CircularProgressIndicator()));
}

class PinScreen extends StatefulWidget {
  const PinScreen({super.key});
  @override
  State<PinScreen> createState() => _PinScreenState();
}

class _PinScreenState extends State<PinScreen> {
  final _ctl = TextEditingController();
  String? _error;
  bool _bio = false;

  @override
  void initState() {
    super.initState();
    _initBio();
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  Future<void> _initBio() async {
    final ok = await biometricAvailable();
    if (!mounted) return;
    setState(() => _bio = ok);
    if (ok) await _tryBio();
  }

  Future<void> _tryBio() async {
    if (await biometricUnlock() && mounted) Navigator.of(context).pop(true);
  }

  Future<void> _submit() async {
    final r = await verifyPin(_ctl.text);
    if (!mounted) return;
    if (r == PinResult.ok) {
      Navigator.of(context).pop(true);
      return;
    }
    final secs = r == PinResult.locked ? await lockRemainingSeconds() : 0;
    if (!mounted) return;
    setState(() {
      _error = r == PinResult.locked ? 'Too many attempts. Try again in ${secs}s.' : 'Wrong PIN';
      _ctl.clear();
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        child: Scaffold(
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.lock_outline, size: 56),
                  const SizedBox(height: 8),
                  Text('AuraCloud', style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 24),
                  TextField(
                    controller: _ctl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    onSubmitted: (_) => _submit(),
                    decoration: InputDecoration(labelText: 'PIN', errorText: _error),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: _submit, child: const Text('Unlock')),
                  if (_bio) TextButton.icon(onPressed: _tryBio, icon: const Icon(Icons.fingerprint), label: const Text('Use fingerprint')),
                ]),
              ),
            ),
          ),
        ),
      );
}

// ============================ 2) Telegram credentials + login ============================
class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  // Get api_id / api_hash at https://my.telegram.org -> "API development tools".
  final apiId = TextEditingController(), apiHash = TextEditingController();
  final phone = TextEditingController(), code = TextEditingController(), pw = TextEditingController();
  String state = 'init';
  bool busy = false, _entering = false;
  StreamSubscription<String>? _sub, _errSub;

  @override
  void initState() {
    super.initState();
    _autoStart();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _errSub?.cancel();
    super.dispose();
  }

  Future<void> _autoStart() async {
    final id = int.tryParse(await _secure.read(key: 'api_id') ?? '');
    final hash = await _secure.read(key: 'api_hash');
    if (!mounted) return;
    if (id != null && hash != null && hash.isNotEmpty) {
      await _start(id, hash);
    } else {
      setState(() => state = 'setup');
    }
  }

  Future<void> _start(int id, String hash) async {
    setState(() {
      busy = true;
      state = 'init';
    });
    try {
      await _secure.write(key: 'api_id', value: '$id');
      await _secure.write(key: 'api_hash', value: hash);
      _sub ??= cloud.authState.stream.listen(_onState);
      _errSub ??= cloud.authErrors.stream.listen(toast);
      await cloud.init(apiId: id, apiHash: hash);
      await _onState(cloud.state);
    } catch (e) {
      toast('$e');
      if (mounted) setState(() => state = 'setup');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _onState(String s) async {
    if (!mounted) return;
    if (s == kAuthReady) {
      if (_entering) return;
      _entering = true;
      try {
        // only the old group needs this, so it does not hold up the main page
        cloud.ensureStorage().catchError((Object e) => debugPrint('Old group: $e'));
        await schedule();
        await requestNotificationPermission();
        if (!mounted) return;
        Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => const DriveHome()));
      } catch (e) {
        _entering = false;
        toast('Setup failed: $e');
      }
      return;
    }
    if (s == 'authorizationStateClosed' || s == 'authorizationStateClosing') return;
    setState(() => state = s);
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() => busy = true);
    try {
      await f();
    } on TdException catch (e) {
      toast(e.message);
    } catch (e) {
      toast('$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _resetCredentials() async {
    await cloud.close();
    await _secure.delete(key: 'api_id');
    await _secure.delete(key: 'api_hash');
    if (mounted) setState(() => state = 'setup');
  }

  Widget _step(TextEditingController t, String label, Future<void> Function() go, {bool obscure = false, TextInputType? type}) => Column(children: [
        TextField(controller: t, obscureText: obscure, keyboardType: type, autofocus: true, decoration: InputDecoration(labelText: label)),
        const SizedBox(height: 16),
        FilledButton(onPressed: busy ? null : () => _run(go), child: const Text('Next')),
        TextButton(onPressed: busy ? null : _resetCredentials, child: const Text('Change API credentials')),
      ]);

  @override
  Widget build(BuildContext context) {
    Widget body;
    switch (state) {
      case 'setup':
        body = Column(children: [
          const Text('Enter the API credentials from my.telegram.org.'),
          TextField(controller: apiId, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'api_id')),
          TextField(controller: apiHash, decoration: const InputDecoration(labelText: 'api_hash')),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: busy
                ? null
                : () {
                    final id = int.tryParse(apiId.text.trim());
                    if (id == null || apiHash.text.trim().isEmpty) return toast('Enter a numeric api_id and an api_hash');
                    _start(id, apiHash.text.trim());
                  },
            child: const Text('Connect'),
          ),
        ]);
      case 'authorizationStateWaitPhoneNumber':
        body = _step(phone, 'Phone number (+960…)', () => cloud.sendPhone(phone.text.trim()), type: TextInputType.phone);
      case 'authorizationStateWaitCode':
        body = _step(code, 'Login code', () => cloud.sendCode(code.text.trim()), type: TextInputType.number);
      case 'authorizationStateWaitPassword':
        body = _step(pw, '2FA password', () => cloud.sendPassword(pw.text), obscure: true);
      case 'init':
      case 'authorizationStateWaitTdlibParameters':
        body = const Center(child: CircularProgressIndicator());
      default:
        body = Text('Unsupported login step: $state\nFinish it in the official Telegram app, then restart AuraCloud.');
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Connect Telegram'), actions: [
        // Reachable while connecting, so saved files open without internet.
        IconButton(icon: const Icon(Icons.offline_pin), tooltip: 'Offline files', onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const OfflineScreen()))),
      ]),
      body: Padding(padding: const EdgeInsets.all(24), child: body),
    );
  }
}

// ============================ 3) Home ============================
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<CloudFolder> folders = [];
  bool loading = true;
  String? error;
  int memories = 0;

  @override
  void initState() {
    super.initState();
    _load();
    _loadMemories();
  }

  Future<void> _load() async {
    try {
      folders = await cloud.listFolders();
      error = null;
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _loadMemories() async {
    try {
      final m = await findMemories();
      if (mounted) setState(() => memories = m.length);
    } catch (_) {}
  }

  Future<void> _newFolder() async {
    final name = TextEditingController();
    var color = 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('New folder'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: name, autofocus: true, decoration: const InputDecoration(labelText: 'Name')),
            const SizedBox(height: 16),
            Wrap(spacing: 10, children: [
              for (var i = 0; i < kLabelColors.length; i++)
                InkWell(
                  onTap: () => set(() => color = i),
                  child: CircleAvatar(radius: 16, backgroundColor: labelColor(kLabelColors[i]), child: color == i ? const Icon(Icons.check, size: 18, color: Colors.black87) : null),
                ),
            ]),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create')),
          ],
        ),
      ),
    );
    if (ok != true || name.text.trim().isEmpty || !mounted) return;
    try {
      await cloud.createFolder(name.text.trim(), color);
    } catch (e) {
      toast('Could not create folder: $e');
    }
    if (mounted) _load();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('AuraCloud'), actions: [
          IconButton(icon: const Icon(Icons.photo_library), tooltip: 'Gallery', onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const GalleryScreen()))),
          IconButton(icon: const Icon(Icons.star), tooltip: 'Favorites', onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const FavoritesScreen()))),
          IconButton(icon: const Icon(Icons.search), onPressed: () => showSearch(context: context, delegate: CloudSearch(folders))),
          IconButton(icon: const Icon(Icons.face), tooltip: 'People', onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => FacesScreen(cloud: cloud)))),
          IconButton(icon: const Icon(Icons.settings), onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen()))),
        ]),
        floatingActionButton: FloatingActionButton.extended(onPressed: _newFolder, icon: const Icon(Icons.create_new_folder), label: const Text('Folder')),
        body: Column(children: [
          StatsCard(key: ObjectKey(folders)), // recounts whenever the folders reload
          if (memories > 0)
            Card(
              margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: ListTile(
                leading: const Icon(Icons.auto_awesome),
                title: const Text('On this day'),
                subtitle: Text('$memories photo${memories == 1 ? '' : 's'} from past years'),
                onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const MemoriesScreen())),
              ),
            ),
          Expanded(
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : RefreshIndicator(
                    onRefresh: _load,
                    child: error != null
                        ? ListView(children: [Padding(padding: const EdgeInsets.all(24), child: Text('Could not load folders:\n$error'))])
                        : GridView.count(
                            physics: const AlwaysScrollableScrollPhysics(),
                            crossAxisCount: 2,
                            padding: const EdgeInsets.all(12),
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 12,
                            children: [
                              for (final f in folders)
                                Card(
                                  color: labelColor(f.color).withValues(alpha: .22),
                                  child: InkWell(
                                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => FolderView(f))),
                                    child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                                      Icon(Icons.folder, size: 56, color: labelColor(f.color)),
                                      Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                    ]),
                                  ),
                                ),
                            ],
                          ),
                  ),
          ),
        ]),
      );
}

// ============================ Folder + file open/preview ============================
const _imageExt = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'};
String _ext(String n) => n.contains('.') ? n.split('.').last.toLowerCase() : '';

IconData fileIcon(String name) {
  final e = _ext(name);
  if (_imageExt.contains(e)) return Icons.image;
  if (const {'mp4', 'mkv', 'mov', 'avi', 'webm'}.contains(e)) return Icons.movie;
  if (const {'mp3', 'wav', 'flac', 'm4a', 'ogg'}.contains(e)) return Icons.audiotrack;
  if (e == 'apk') return Icons.android;
  if (e == 'pdf') return Icons.picture_as_pdf;
  if (const {'zip', 'rar', '7z', 'tar', 'gz'}.contains(e)) return Icons.archive;
  return Icons.insert_drive_file;
}

// ---------------------------- Storage summary on the home screen ----------------------------
const _kinds = <String, Set<String>>{
  'Photos': _imageExt,
  'Videos': {'mp4', 'mkv', 'mov', 'avi', 'webm', '3gp'},
  'Audio': {'mp3', 'wav', 'flac', 'm4a', 'ogg', 'aac', 'opus'},
  'Documents': {'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt'},
  'Apps': {'apk'},
  'Archives': {'zip', 'rar', '7z', 'tar', 'gz'},
};

class StatsCard extends StatefulWidget {
  const StatsCard({super.key});
  @override
  State<StatsCard> createState() => _StatsCardState();
}

class _StatsCardState extends State<StatsCard> {
  List<CloudFile>? files;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      files = null;
      failed = false;
    });
    try {
      final all = await cloud.listFiles();
      if (mounted) setState(() => files = all);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final all = files;
    final count = <String, int>{}, size = <String, int>{};
    var total = 0;
    for (final f in all ?? <CloudFile>[]) {
      final e = _ext(f.name);
      var kind = 'Other';
      for (final k in _kinds.entries) {
        if (k.value.contains(e)) kind = k.key;
      }
      count[kind] = (count[kind] ?? 0) + 1;
      size[kind] = (size[kind] ?? 0) + f.size;
      total += f.size;
    }
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      child: InkWell(
        onTap: all != null || failed ? _load : null,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(failed ? 'Could not count files. Tap to retry.' : all == null ? 'Counting files…' : mb(total),
                style: all == null ? null : Theme.of(context).textTheme.headlineMedium),
            if (all != null) Text('${all.length} file${all.length == 1 ? '' : 's'}'),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final k in [..._kinds.keys, 'Other'])
                if (count[k] != null) Chip(label: Text('$k ${count[k]} · ${mb(size[k]!)}')),
            ]),
          ]),
        ),
      ),
    );
  }
}

/// Downloads a cloud file (joining parts) and opens it: in-app for images, otherwise with the
/// system app (video, PDF, APK installer, ...).
Future<void> openCloudFile(BuildContext context, CloudFile f) async {
  final nav = Navigator.of(context, rootNavigator: true);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(content: Row(children: [const CircularProgressIndicator(), const SizedBox(width: 20), Expanded(child: Text('Downloading ${f.name}…'))])),
    ),
  );
  File? file;
  try {
    file = await offlineFile(f) ?? await cloud.download(f);
  } catch (e) {
    toast('Download failed: $e');
  }
  nav.pop(); // close the progress dialog
  final opened = file;
  if (opened == null || !context.mounted) return;
  if (_imageExt.contains(_ext(f.name))) {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImagePreview(opened, f.name, cloudFile: f)));
    return;
  }
  final r = await OpenFilex.open(opened.path);
  if (r.type != ResultType.done) toast('Cannot open ${f.name}: ${r.message}');
}

// ---------------------------- Share to other apps ----------------------------
Future<Directory> _shareDir() async => Directory('${(await getTemporaryDirectory()).path}/aura_share');

/// Removes temporary share copies older than an hour (the receiving app is done with them).
Future<void> cleanShared() async {
  final dir = await _shareDir();
  if (!await dir.exists()) return;
  final limit = DateTime.now().subtract(const Duration(hours: 1));
  await for (final e in dir.list()) {
    if ((await e.stat()).changed.isBefore(limit)) await e.delete(recursive: true);
  }
}

/// Copies [file] under its real name and opens the system share sheet.
Future<void> shareLocalFile(File file, String name) async {
  try {
    await cleanShared();
    final dir = Directory('${(await _shareDir()).path}/${DateTime.now().millisecondsSinceEpoch}');
    await dir.create(recursive: true);
    final copy = await file.copy('${dir.path}/${name.replaceAll('/', '_')}');
    await Share.shareXFiles([XFile(copy.path)]);
  } catch (e) {
    toast('Share failed: $e');
  }
}

/// Downloads [f] temporarily, shares it, and drops the downloaded copy from the app cache.
Future<void> shareCloudFile(BuildContext context, CloudFile f) async {
  final nav = Navigator.of(context, rootNavigator: true);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(content: Row(children: [const CircularProgressIndicator(), const SizedBox(width: 20), Expanded(child: Text('Preparing ${f.name}…'))])),
    ),
  );
  File? file;
  try {
    file = await cloud.download(f);
  } catch (e) {
    toast('Download failed: $e');
  }
  nav.pop();
  if (file == null) return;
  await shareLocalFile(file, f.name);
  try {
    if (f.fileIds.length == 1) {
      await cloud.td.call({'@type': 'deleteFile', 'file_id': f.fileIds.first});
    } else {
      await file.delete();
    }
  } catch (_) {} // only cache cleanup
}

/// Shares several files at once. [keep] lists cached paths that are still on screen.
Future<bool> shareCloudFiles(List<CloudFile> files, void Function(String) onProgress, {Iterable<String> keep = const []}) async {
  if (files.length > 30) {
    toast('Select up to 30 files to share at once.');
    return false;
  }
  try {
    await cleanShared();
    final root = '${(await _shareDir()).path}/${DateTime.now().millisecondsSinceEpoch}';
    final copies = <XFile>[];
    for (var i = 0; i < files.length; i++) {
      onProgress('Preparing ${i + 1} of ${files.length}…');
      final f = files[i];
      final saved = await offlineFile(f);
      final file = saved ?? await cloud.download(f);
      final dir = await Directory('$root/$i').create(recursive: true);
      copies.add(XFile((await file.copy('${dir.path}/${f.name.replaceAll('/', '_')}')).path));
      if (saved == null && f.fileIds.length == 1 && !keep.contains(file.path)) {
        try {
          await cloud.td.call({'@type': 'deleteFile', 'file_id': f.fileIds.first});
        } catch (_) {} // only cache cleanup
      }
    }
    await Share.shareXFiles(copies);
    return true;
  } catch (e) {
    toast('Share failed: $e');
    return false;
  }
}

/// Saves several files for offline use and reports how many worked.
Future<void> makeAllOffline(List<CloudFile> files, void Function(String) onProgress) async {
  var saved = 0;
  for (var i = 0; i < files.length; i++) {
    onProgress('Saving ${i + 1} of ${files.length}…');
    await makeOffline(files[i]);
    if (await offlineFile(files[i]) != null) saved++;
  }
  toast('Saved $saved of ${files.length} for offline');
}

/// Copies photos and videos into the phone gallery (album "AuraCloud").
Future<void> saveToPhone(List<CloudFile> files, void Function(String) onProgress) async {
  if (!(await PhotoManager.requestPermissionExtend()).hasAccess) {
    toast('Photo access is off');
    return;
  }
  var saved = 0, skipped = 0;
  String? error;
  for (var i = 0; i < files.length; i++) {
    onProgress('Downloading ${i + 1} of ${files.length}…');
    final f = files[i];
    final isPhoto = _imageExt.contains(_ext(f.name));
    if (!isPhoto && !_kinds['Videos']!.contains(_ext(f.name))) {
      skipped++;
      continue;
    }
    try {
      final file = await offlineFile(f) ?? await cloud.download(f);
      final AssetEntity? asset = isPhoto
          ? await PhotoManager.editor.saveImageWithPath(file.path, title: f.name, relativePath: 'Pictures/AuraCloud')
          : await PhotoManager.editor.saveVideo(file, title: f.name, relativePath: 'Movies/AuraCloud');
      if (asset == null) throw StateError('The phone did not accept the file');
      // It is already in the cloud, so auto-backup must not upload it again.
      final p = await SharedPreferences.getInstance();
      await p.reload();
      await p.setStringList('backed_up_ids', {...?p.getStringList('backed_up_ids'), asset.id}.toList());
      saved++;
      await logTransfer('download', f.name, 'Gallery');
    } catch (e) {
      error = '$e';
      await logTransfer('download', f.name, 'Gallery', error: error);
    }
  }
  final failed = files.length - saved - skipped;
  toast('Saved $saved to Gallery'
      '${skipped == 0 ? '' : ' · $skipped not a photo or video'}'
      '${failed == 0 ? '' : ' · $failed failed: $error'}');
}

class ImagePreview extends StatelessWidget {
  final File file;
  final String title;
  final CloudFile? cloudFile; // null for previews that are not a listed cloud file
  const ImagePreview(this.file, this.title, {this.cloudFile, super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(title: Text(title, overflow: TextOverflow.ellipsis), actions: [
          if (cloudFile != null) FavoriteButton(cloudFile!),
          IconButton(icon: const Icon(Icons.share), tooltip: 'Share', onPressed: () => shareLocalFile(file, title)),
          IconButton(icon: const Icon(Icons.open_in_new), tooltip: 'Open with…', onPressed: () => OpenFilex.open(file.path)),
        ]),
        body: InteractiveViewer(maxScale: 6, child: Center(child: Image.file(file))),
      );
}

class FolderView extends StatefulWidget {
  final CloudFolder folder;
  const FolderView(this.folder, {super.key});
  @override
  State<FolderView> createState() => _FolderViewState();
}

class _FolderViewState extends State<FolderView> {
  List<CloudFile> files = [];
  bool loading = true;
  String? error;
  double? progress;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      files = await cloud.listFiles(folder: widget.folder);
      error = null;
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _upload() async {
    final r = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (r == null || !mounted) return;
    final paths = r.paths.whereType<String>().toList();
    setState(() => progress = 0);
    try {
      for (var i = 0; i < paths.length; i++) {
        await cloud.upload(File(paths[i]), widget.folder, onProgress: (p) {
          if (mounted) setState(() => progress = (i + p) / paths.length);
        });
      }
      toast('Uploaded ${paths.length} file${paths.length == 1 ? '' : 's'}');
    } catch (e) {
      toast('Upload failed: $e');
    }
    if (mounted) setState(() => progress = null);
    if (mounted) _load();
  }

  final selected = <int, CloudFile>{}; // by message id
  String? busy;

  void _toggle(CloudFile f) {
    if (busy != null) return;
    final id = f.messageIds.first;
    setState(() => selected.containsKey(id) ? selected.remove(id) : selected[id] = f);
  }

  void _progress(String text) {
    if (mounted) setState(() => busy = text);
  }

  /// Runs [job] on the selection, then leaves selection mode if it succeeded.
  Future<void> _bulk(Future<bool> Function(List<CloudFile>) job) async {
    _progress('Working…');
    var ok = false;
    try {
      ok = await job(selected.values.toList());
    } catch (e) {
      toast('$e');
    }
    if (mounted) {
      setState(() {
        busy = null;
        if (ok) selected.clear();
      });
    }
  }

  Future<bool> _move(List<CloudFile> list, String box) async {
    for (final f in list) {
      await cloud.moveTo(f, box);
    }
    toast(box == 'archive' ? 'Archived' : 'Hidden');
    if (mounted) await _load();
    return true;
  }

  Future<bool> _favorite(List<CloudFile> list) async {
    final ids = await favoriteIds();
    for (final f in list) {
      if (!ids.contains('${f.messageIds.first}')) await toggleFavorite(f);
    }
    toast('Added to favorites');
    return true;
  }

  Future<bool> _offline(List<CloudFile> list) async {
    await makeAllOffline(list, _progress);
    return true;
  }

  Future<bool> _trash(List<CloudFile> list) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Move ${list.length} file${list.length == 1 ? '' : 's'} to Trash?'),
        content: const Text('You can restore them from Settings → Trash.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Move to Trash')),
        ],
      ),
    );
    if (ok != true) return false;
    for (final f in list) {
      await cloud.deleteFile(f);
    }
    if (mounted) await _load();
    return true;
  }

  PreferredSizeWidget _selectionBar() {
    final idle = busy == null;
    return AppBar(
      leading: IconButton(icon: const Icon(Icons.close), onPressed: idle ? () => setState(selected.clear) : null),
      title: Text(busy ?? '${selected.length}'),
      actions: [
        IconButton(icon: const Icon(Icons.star), tooltip: 'Favorite', onPressed: idle ? () => _bulk(_favorite) : null),
        IconButton(icon: const Icon(Icons.download_for_offline), tooltip: 'Save for offline', onPressed: idle ? () => _bulk(_offline) : null),
        IconButton(icon: const Icon(Icons.share), tooltip: 'Share', onPressed: idle ? () => _bulk((l) => shareCloudFiles(l, _progress)) : null),
        IconButton(icon: const Icon(Icons.delete), tooltip: 'Delete', onPressed: idle ? () => _bulk(_trash) : null),
        PopupMenuButton<String>(
          enabled: idle,
          onSelected: (v) {
            if (v == 'all') {
              setState(() {
                for (final f in files) {
                  selected[f.messageIds.first] = f;
                }
              });
            } else if (v == 'phone') {
              _bulk((list) async {
                await saveToPhone(list, _progress);
                return true;
              });
            } else {
              _bulk((list) => _move(list, v));
            }
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'all', child: Text('Select all')),
            PopupMenuItem(value: 'phone', child: Text('Download to phone')),
            PopupMenuItem(value: 'archive', child: Text('Archive')),
            PopupMenuItem(value: 'hidden', child: Text('Hide')),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: selected.isEmpty && busy == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && busy == null) setState(selected.clear);
        },
        child: Scaffold(
        appBar: selected.isNotEmpty
            ? _selectionBar()
            : AppBar(
          title: Text(widget.folder.name),
          bottom: progress == null ? null : PreferredSize(preferredSize: const Size.fromHeight(4), child: LinearProgressIndicator(value: progress)),
        ),
        floatingActionButton: selected.isNotEmpty ? null : FloatingActionButton(onPressed: progress == null ? _upload : null, child: const Icon(Icons.upload_file)),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: error != null
                    ? ListView(children: [Padding(padding: const EdgeInsets.all(24), child: Text('Could not load files:\n$error'))])
                    : files.isEmpty
                        ? ListView(children: const [Padding(padding: EdgeInsets.all(48), child: Center(child: Text('Empty folder. Tap upload to add files.')))])
                        : ListView(children: [
                            for (final f in files)
                              ListTile(
                                leading: Icon(fileIcon(f.name)),
                                title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                subtitle: Text('${mb(f.size)}${f.fileIds.length > 1 ? ' · ${f.fileIds.length} parts' : ''}'),
                                selected: selected.containsKey(f.messageIds.first),
                                trailing: selected.containsKey(f.messageIds.first) ? const Icon(Icons.check_circle) : null,
                                onTap: () => selected.isEmpty ? openCloudFile(context, f) : _toggle(f),
                                onLongPress: () => _toggle(f),
                              ),
                          ]),
              ),
      ),
      );
}

class CloudSearch extends SearchDelegate<void> {
  final Map<int, String> names;
  String? _lastQuery;
  Future<List<CloudFile>>? _future;

  CloudSearch(List<CloudFolder> folders)
      : names = {for (final f in folders) f.threadId: f.name},
        super(searchFieldLabel: 'Search all folders');

  @override
  List<Widget> buildActions(BuildContext c) => [IconButton(icon: const Icon(Icons.clear), onPressed: () => query = '')];
  @override
  Widget buildLeading(BuildContext c) => BackButton(onPressed: () => close(c, null));
  @override
  Widget buildSuggestions(BuildContext c) => const Center(child: Text('Type a file name and press search'));

  @override
  Widget buildResults(BuildContext c) {
    if (query.trim().isEmpty) return buildSuggestions(c);
    if (_lastQuery != query) {
      _lastQuery = query;
      _future = cloud.listFiles(query: query);
    }
    return FutureBuilder<List<CloudFile>>(
      future: _future,
      builder: (ctx, s) {
        if (s.hasError) return Center(child: Text('${s.error}'));
        if (!s.hasData) return const Center(child: CircularProgressIndicator());
        if (s.data!.isEmpty) return const Center(child: Text('No files found'));
        return ListView(children: [
          for (final f in s.data!)
            ListTile(
              leading: Icon(fileIcon(f.name)),
              title: Text(f.name),
              subtitle: Text('${names[f.threadId] ?? 'Folder'} · ${mb(f.size)}'),
              onTap: () => openCloudFile(ctx, f),
            ),
        ]);
      },
    );
  }
}

// ============================ Memories ============================
class AssetThumb extends StatefulWidget {
  final AssetEntity asset;
  const AssetThumb(this.asset, {super.key});
  @override
  State<AssetThumb> createState() => _AssetThumbState();
}

class _AssetThumbState extends State<AssetThumb> {
  late final Future<Uint8List?> _f = widget.asset.thumbnailDataWithSize(ThumbnailSize.square(300));
  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
        future: _f,
        builder: (_, s) => s.data == null ? const ColoredBox(color: Colors.black12) : Image.memory(s.data!, fit: BoxFit.cover, gaplessPlayback: true),
      );
}

class MemoriesScreen extends StatefulWidget {
  const MemoriesScreen({super.key});
  @override
  State<MemoriesScreen> createState() => _MemoriesScreenState();
}

class _MemoriesScreenState extends State<MemoriesScreen> {
  late final Future<List<Memory>> _f = findMemories();
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('On this day')),
        body: FutureBuilder<List<Memory>>(
          future: _f,
          builder: (ctx, s) {
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            final now = DateTime.now().year;
            return GridView.builder(
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 3, mainAxisSpacing: 6, crossAxisSpacing: 6),
              itemCount: s.data!.length,
              itemBuilder: (_, i) {
                final m = s.data![i];
                return InkWell(
                  onTap: () async {
                    final f = await m.asset.originFile;
                    if (f != null && ctx.mounted) Navigator.of(ctx).push(MaterialPageRoute(builder: (_) => ImagePreview(f, '${m.taken.year}')));
                  },
                  child: Stack(fit: StackFit.expand, children: [
                    AssetThumb(m.asset),
                    Positioned(
                      left: 4,
                      bottom: 4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(8)),
                        child: Text('${now - m.taken.year}y ago', style: const TextStyle(color: Colors.white, fontSize: 12)),
                      ),
                    ),
                  ]),
                );
              },
            );
          },
        ),
      );
}

// ============================ Settings ============================
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final backup = BackupService(cloud);
  List<AssetPathEntity> albums = [];
  Set<String> enabled = {};
  bool denied = false, pin = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final perm = await PhotoManager.requestPermissionExtend();
    final hp = await hasPin();
    List<AssetPathEntity> a = [];
    Set<String> en = {};
    if (perm.hasAccess) {
      a = await backup.albums();
      en = await backup.enabled();
    }
    if (!mounted) return;
    setState(() {
      denied = !perm.hasAccess;
      albums = a;
      enabled = en;
      pin = hp;
    });
  }

  Future<void> _backupNow() async {
    try {
      await backup.run();
      final s = BackupService.status.value;
      if (!s.running && s.total == 0) toast('No new files to back up');
    } catch (e) {
      toast('Backup failed: $e');
    }
  }

  /// Forgets which photos were already uploaded, so the next backup sends them all.
  Future<void> _resetBackupHistory() async {
    if (BackupService.status.value.running) return toast('Wait for the backup to finish first.');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Back up everything again?'),
        content: const Text('The next backup will upload every photo in the enabled albums. Photos still in the cloud will be duplicated.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Reset')),
        ],
      ),
    );
    if (ok != true) return;
    await (await SharedPreferences.getInstance()).remove('backed_up_ids');
    toast('Done. Now tap "Back up now".');
  }

  Widget _backupPanel(BackupStatus s) {
    final summary = s.total == 0
        ? 'No new files'
        : '${s.cancelled ? 'Cancelled' : 'Finished'}: ${s.uploaded} uploaded${s.failed == 0 ? '' : ', ${s.failed} failed'}';
    if (!s.running) {
      return ListTile(
        leading: const Icon(Icons.backup),
        title: Text(tr('Back up now')),
        subtitle: s.done == 0 && s.total == 0 && s.error == null ? null : Text(s.error == null ? summary : '$summary\n${s.error}'),
        onTap: enabled.isEmpty ? null : _backupNow,
      );
    }
    return Card(
      margin: const EdgeInsets.all(12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(s.cancelled ? 'Cancelling…' : s.paused ? 'Paused' : 'Backing up…', style: Theme.of(context).textTheme.titleLarge),
          Text(s.total == 0 ? 'Looking for new files…' : '${s.done} of ${s.total} files${s.failed == 0 ? '' : ' · ${s.failed} failed'}'),
          if (s.current.isNotEmpty) Text(s.current, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (s.error != null) Text(s.error!, maxLines: 3, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: s.total == 0 ? null : s.done / s.total),
          const SizedBox(height: 12),
          Row(children: [
            FilledButton(onPressed: s.cancelled ? null : BackupService.togglePause, child: Text(s.paused ? 'Resume' : 'Pause')),
            const SizedBox(width: 12),
            OutlinedButton(onPressed: s.cancelled ? null : BackupService.cancel, child: const Text('Cancel')),
          ]),
        ]),
      ),
    );
  }

  Future<void> _setPin() async {
    final a = TextEditingController(), b = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(pin ? tr('Change PIN') : tr('Set PIN')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: a, obscureText: true, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'New PIN (4–12 digits)')),
          TextField(controller: b, obscureText: true, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Repeat PIN')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!RegExp(r'^\d{4,12}$').hasMatch(a.text) || a.text != b.text) {
      toast('PINs must match and be 4–12 digits');
      return;
    }
    await setPin(a.text);
    toast('PIN saved');
    _load();
  }

  Future<void> _clearCache() async {
    try {
      toast('Freed ${mb(await clearCache(cloud))}');
    } catch (e) {
      toast('$e');
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(valueListenable: bangla, builder: (context, _, __) => _page(context));

  Widget _page(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr('Settings'))),
        body: ListView(children: [
          ListTile(title: Text(tr('Auto-backup albums')), subtitle: Text(tr('Runs in the background on Wi-Fi. Each album goes into a folder of its own name.'))),
          if (denied)
            ListTile(
              leading: const Icon(Icons.warning_amber),
              title: Text(tr('Photo access is off')),
              trailing: TextButton(onPressed: PhotoManager.openSetting, child: Text(tr('Open settings'))),
            ),
          for (final a in albums)
            SwitchListTile(
              title: Text(a.name),
              value: enabled.contains(a.id),
              onChanged: (v) async {
                await backup.setEnabled(a.id, v);
                _load();
              },
            ),
          ValueListenableBuilder(valueListenable: BackupService.status, builder: (_, s, __) => _backupPanel(s)),
          ListTile(leading: const Icon(Icons.restart_alt), title: Text(tr('Back up everything again')), subtitle: Text(tr('Use this if files were deleted from the cloud')), onTap: _resetBackupHistory),
          ListTile(
            leading: const AuraCloudMascotIcon(size: 36),
            title: Text(tr('Mascot')),
            subtitle: Text(tr('Colors, face and motion')),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const MascotScreen())),
          ),
          const BackupOptions(),
          const Divider(),
          ListTile(leading: const Icon(Icons.pin), title: Text(pin ? tr('Change PIN') : tr('Set PIN')), subtitle: Text(tr('Fingerprint unlock is offered once a PIN exists')), onTap: _setPin),
          if (pin)
            ListTile(
              leading: const Icon(Icons.lock_open),
              title: Text(tr('Remove PIN')),
              onTap: () async {
                await removePin();
                _load();
              },
            ),
          const Divider(),
          ListTile(leading: const Icon(Icons.folder_shared_outlined), title: Text(tr('Old group files')), subtitle: Text(tr('Files saved before the channel')), onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HomeScreen()))),
          ListTile(leading: const Icon(Icons.swap_vert), title: Text(tr('Transfer history')), onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HistoryScreen()))),
          ListTile(leading: const Icon(Icons.offline_pin), title: Text(tr('Offline files')), onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const OfflineScreen()))),
          ListTile(leading: const Icon(Icons.cleaning_services), title: Text(tr('Clear cache')), subtitle: Text(tr('Temporary files and Telegram download cache')), onTap: _clearCache),
        ]),
      );
}

// ============================ Archive, Hidden, Trash ============================
/// Opens Hidden files, asking for the app PIN first if one is set.
Future<void> openHidden(BuildContext context) async {
  if (await hasPin()) {
    if (!context.mounted) return;
    final ctl = TextEditingController();
    final entered = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Enter PIN'),
        content: TextField(controller: ctl, autofocus: true, obscureText: true, keyboardType: TextInputType.number),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text), child: const Text('Open')),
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
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const BoxScreen('hidden', 'Hidden')));
}
class BoxScreen extends StatefulWidget {
  final String box, title;
  const BoxScreen(this.box, this.title, {super.key});
  @override
  State<BoxScreen> createState() => _BoxScreenState();
}

class _BoxScreenState extends State<BoxScreen> {
  List<CloudFile>? files;
  String? error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      files = await cloud.listFiles(box: widget.box);
      error = null;
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() {});
  }

  Future<void> _restore(CloudFile f) async {
    await cloud.moveTo(f, '');
    toast('Restored ${f.name}');
    await _load();
  }

  Future<void> _deleteForever(CloudFile f) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete forever?'),
        content: Text('${f.name} will be removed from Telegram. This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete forever')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await cloud.deleteForever(f);
    } catch (e) {
      toast('Delete failed: $e');
    }
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final list = files;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: error != null
          ? Padding(padding: const EdgeInsets.all(24), child: Text('Could not load ${widget.title}:\n$error'))
          : list == null
              ? const Center(child: CircularProgressIndicator())
              : list.isEmpty
                  ? Center(child: Text('${widget.title} is empty.'))
                  : ListView(children: [
                      for (final f in list)
                        ListTile(
                          onTap: widget.box == 'trash' ? null : () => openCloudFile(context, f),
                          leading: Icon(fileIcon(f.name)),
                          title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(mb(f.size)),
                          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                            IconButton(icon: const Icon(Icons.restore), tooltip: 'Restore', onPressed: () => _restore(f)),
                            widget.box == 'trash'
                                ? IconButton(icon: const Icon(Icons.delete_forever), tooltip: 'Delete forever', onPressed: () => _deleteForever(f))
                                : IconButton(
                                    icon: const Icon(Icons.delete_outline),
                                    tooltip: 'Move to Trash',
                                    onPressed: () async {
                                      await cloud.deleteFile(f);
                                      await _load();
                                    }),
                          ]),
                        ),
                    ]),
    );
  }
}

// ============================ Transfer history ============================
class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});
  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  List<Map<String, dynamic>>? items;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    final list = [for (final s in p.getStringList(kTransferLog) ?? const <String>[]) jsonDecode(s) as Map<String, dynamic>];
    if (mounted) setState(() => items = list);
  }

  String _when(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.day}/${t.month}/${t.year} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final list = items;
    return Scaffold(
      appBar: AppBar(title: const Text('Transfer history'), actions: [
        IconButton(
          icon: const Icon(Icons.delete_sweep),
          tooltip: 'Clear history',
          onPressed: () async {
            await (await SharedPreferences.getInstance()).remove(kTransferLog);
            await _load();
          },
        ),
      ]),
      body: list == null
          ? const Center(child: CircularProgressIndicator())
          : list.isEmpty
              ? const Center(child: Text('No transfers yet.'))
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.builder(
                    itemCount: list.length,
                    itemBuilder: (_, i) {
                      final e = list[i];
                      final error = e['error'] as String?;
                      return ListTile(
                        leading: Icon(
                          error != null ? Icons.error_outline : (e['type'] == 'upload' ? Icons.upload : Icons.download),
                          color: error != null ? Colors.redAccent : null,
                        ),
                        title: Text(e['name'] as String, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text('${_when(e['t'] as int)} · ${e['where']}${error == null ? '' : '\n$error'}'),
                      );
                    },
                  ),
                ),
    );
  }
}

// ============================ Backup options and theme ============================
class BackupOptions extends StatefulWidget {
  const BackupOptions({super.key});
  @override
  State<BackupOptions> createState() => _BackupOptionsState();
}

class _BackupOptionsState extends State<BackupOptions> {
  SharedPreferences? prefs;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) async {
      await p.reload(); // the background job writes the last result
      if (mounted) setState(() => prefs = p);
    });
  }

  Future<void> _set(String key, bool value) async {
    await prefs!.setBool(key, value);
    setState(() {});
    try {
      await schedule(replace: true);
    } catch (e) {
      toast('Could not apply the setting: $e');
    }
  }

  String _last() {
    final parts = prefs!.getString('backup_last')?.split('|');
    if (parts == null || parts.length != 3) return 'Not yet';
    final t = DateTime.fromMillisecondsSinceEpoch(int.parse(parts[0]));
    String two(int n) => n.toString().padLeft(2, '0');
    final failed = parts[2] == '0' ? '' : ', ${parts[2]} failed';
    return '${t.day}/${t.month}/${t.year} ${two(t.hour)}:${two(t.minute)} · ${parts[1]} uploaded$failed';
  }

  @override
  Widget build(BuildContext context) {
    final p = prefs;
    if (p == null) return const SizedBox.shrink();
    return Column(children: [
      ListTile(
        leading: const Icon(Icons.translate),
        title: const Text('ভাষা / Language'),
        subtitle: Text(bangla.value ? 'বাংলা' : 'English'),
        onTap: () async {
          bangla.value = !bangla.value;
          await p.setBool('lang_bn', bangla.value);
          setState(() {});
        },
      ),
      ListTile(
        leading: const Icon(Icons.palette),
        title: Text(bangla.value ? 'অ্যাপের রং' : 'App color'),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Wrap(spacing: 10, runSpacing: 10, children: [
            for (final color in const [0xFF7C6CF0, 0xFF2F7DF0, 0xFF12A594, 0xFF46A758, 0xFFF76B15, 0xFFE5484D, 0xFFD6409F])
              InkWell(
                onTap: () async {
                  accentColor.value = color;
                  await p.setInt('accent', color);
                  setState(() {});
                },
                child: CircleAvatar(
                  radius: 16,
                  backgroundColor: Color(color),
                  child: accentColor.value == color ? const Icon(Icons.check, size: 18, color: Colors.white) : null,
                ),
              ),
          ]),
        ),
      ),
      SwitchListTile(
        title: Text(bangla.value ? 'WhatsApp-এর সব মিডিয়া ব্যাকআপ' : 'Back up all WhatsApp media'),
        subtitle: Text(bangla.value ? 'ছবি, ভিডিও, অডিও, ভয়েস নোট ও ডকুমেন্ট' : 'Photos, videos, audio, voice notes and documents'),
        value: p.getBool('backup_whatsapp') ?? false,
        onChanged: (v) async {
          if (v && await const MethodChannel('auracloud/share').invokeMethod<bool>('allFiles') != true) {
            toast(bangla.value ? '"All files access" চালু করে ফিরে আবার সুইচ চাপুন' : 'Turn on "All files access", come back and switch this on again');
            return;
          }
          await _set('backup_whatsapp', v);
        },
      ),
      SwitchListTile(
        title: Text(tr('Auto-backup on mobile data')),
        subtitle: Text(tr('Off: Wi-Fi only')),
        value: p.getBool('backup_mobile') ?? false,
        onChanged: (v) => _set('backup_mobile', v),
      ),
      SwitchListTile(
        title: Text(tr('Auto-backup only while charging')),
        value: p.getBool('backup_charging') ?? false,
        onChanged: (v) => _set('backup_charging', v),
      ),
      ListTile(
        leading: const Icon(Icons.history),
        title: Text(tr('Last backup')),
        subtitle: Text([_last(), if ((p.getString('backup_last_error') ?? '').isNotEmpty) p.getString('backup_last_error')!].join('\n'),
            maxLines: 4, overflow: TextOverflow.ellipsis),
      ),
      ListTile(
        leading: const Icon(Icons.brightness_6),
        title: Text(tr('Theme')),
        subtitle: Text([tr('Same as phone'), tr('Light'), tr('Dark')][themeMode.value.index]),
        onTap: () async {
          final next = ThemeMode.values[(themeMode.value.index + 1) % 3];
          await p.setInt('theme', next.index);
          setState(() => themeMode.value = next);
        },
      ),
    ]);
  }
}
