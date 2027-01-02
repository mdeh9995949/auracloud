import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import '../main.dart' show shareLocalFile;
import 'common.dart';

class Track {
  final String id, name;
  final Future<File> Function() load;
  Track(this.id, this.name, this.load);
}

/// The one player of the app. It keeps playing while you browse or use other apps
/// (until Android closes AuraCloud).
class AudioCenter extends ChangeNotifier {
  static final instance = AudioCenter();

  List<Track> tracks = [];
  int index = 0, repeat = 0; // 0 off, 1 all, 2 one
  bool shuffle = false, loading = false;
  double speed = 1;
  DateTime? sleepAt;
  Timer? _sleep;
  VideoPlayerController? player;
  File? file;
  int _request = 0;

  Track? get track => tracks.isEmpty ? null : tracks[index];
  bool get playing => player?.value.isPlaying ?? false;

  Future<void> play(List<Track> list, int start) async {
    await _drop();
    index = 0;
    tracks = List.of(list);
    await open(start);
  }

  Future<void> open(int i) async {
    final request = ++_request;
    await _drop();
    index = i;
    loading = true;
    notifyListeners();
    try {
      final f = await tracks[i].load();
      if (request != _request) return; // another track was chosen meanwhile
      final c = VideoPlayerController.file(f, videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true));
      await c.initialize();
      if (request != _request) return c.dispose();
      final saved = (await SharedPreferences.getInstance()).getInt('audio_pos_${tracks[i].id}') ?? 0;
      if (saved > 0) await c.seekTo(Duration(milliseconds: saved));
      await c.setPlaybackSpeed(speed);
      if (request != _request) return c.dispose();
      file = f;
      player = c..addListener(_watch);
      await c.play();
    } catch (e) {
      if (request == _request) toast('Cannot play: $e');
    }
    if (request == _request) loading = false;
    notifyListeners();
  }

  void _watch() {
    final c = player;
    if (c != null && c.value.isCompleted) {
      c.removeListener(_watch);
      next(finished: true);
    } else {
      notifyListeners();
    }
  }

  /// Closes the current track. Long recordings (over 10 minutes) remember their place.
  Future<void> _drop() async {
    final c = player, t = track;
    player = null;
    file = null;
    if (c == null) return;
    c.removeListener(_watch);
    final v = c.value;
    if (t != null && v.duration.inMinutes >= 10) {
      final p = await SharedPreferences.getInstance();
      v.isCompleted
          ? await p.remove('audio_pos_${t.id}')
          : await p.setInt('audio_pos_${t.id}', v.position.inMilliseconds);
    }
    await c.dispose();
  }

  Future<void> next({bool finished = false}) async {
    if (tracks.isEmpty) return;
    if (finished && repeat == 2) return open(index);
    if (shuffle && tracks.length > 1) {
      var i = Random().nextInt(tracks.length - 1);
      return open(i >= index ? i + 1 : i);
    }
    if (finished && repeat == 0 && index == tracks.length - 1) {
      await player?.pause();
      await player?.seekTo(Duration.zero);
      player?.addListener(_watch);
      return notifyListeners();
    }
    await open((index + 1) % tracks.length);
  }

  Future<void> previous() async {
    if (tracks.isEmpty) return;
    if ((player?.value.position.inSeconds ?? 0) > 3) return seek(Duration.zero);
    await open((index - 1 + tracks.length) % tracks.length);
  }

  Future<void> seek(Duration to) async => player?.seekTo(to);
  void skip(int seconds) => seek((player?.value.position ?? Duration.zero) + Duration(seconds: seconds));
  void toggle() => playing ? player?.pause() : player?.play();
  void pause() => player?.pause();

  void change(VoidCallback update) {
    update();
    player?.setPlaybackSpeed(speed);
    notifyListeners();
  }

  void sleepAfter(int minutes) {
    _sleep?.cancel();
    sleepAt = minutes == 0 ? null : DateTime.now().add(Duration(minutes: minutes));
    if (minutes > 0) {
      _sleep = Timer(Duration(minutes: minutes), () {
        pause();
        sleepAt = null;
        notifyListeners();
      });
    }
    notifyListeners();
  }

  Future<void> stop() async {
    _request++;
    sleepAfter(0);
    await _drop();
    tracks = [];
    index = 0;
    loading = false;
    notifyListeners();
  }
}

String _time(Duration d) =>
    '${d.inHours > 0 ? '${d.inHours}:' : ''}${(d.inMinutes % 60).toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

/// The small bar above the navigation while something is loaded.
class AudioMiniBar extends StatelessWidget {
  const AudioMiniBar({super.key});

  @override
  Widget build(BuildContext context) {
    final a = AudioCenter.instance;
    return ListenableBuilder(
      listenable: a,
      builder: (_, __) => a.track == null
          ? const SizedBox.shrink()
          : Material(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: ListTile(
                leading: const Icon(Icons.music_note),
                title: Text(a.track!.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(icon: Icon(a.playing ? Icons.pause : Icons.play_arrow), onPressed: a.toggle),
                  IconButton(icon: const Icon(Icons.close), onPressed: a.stop),
                ]),
                onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AudioScreen())),
              ),
            ),
    );
  }
}

class AudioScreen extends StatelessWidget {
  const AudioScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final a = AudioCenter.instance;
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: a,
      builder: (_, __) {
        final v = a.player?.value;
        final length = v?.duration ?? Duration.zero;
        final at = v?.position ?? Duration.zero;
        final left = a.sleepAt?.difference(DateTime.now()).inMinutes;
        return Scaffold(
          appBar: AppBar(
            title: Text(a.tracks.isEmpty ? 'Audio' : '${a.index + 1} / ${a.tracks.length}'),
            actions: [
              PopupMenuButton<int>(
                icon: Icon(a.sleepAt == null ? Icons.bedtime_outlined : Icons.bedtime),
                tooltip: 'Sleep timer',
                onSelected: a.sleepAfter,
                itemBuilder: (_) => [
                  for (final m in const [0, 15, 30, 60])
                    PopupMenuItem(value: m, child: Text(m == 0 ? 'Sleep timer off' : 'Stop after $m min')),
                ],
              ),
              if (a.file != null)
                IconButton(icon: const Icon(Icons.share), onPressed: () => shareLocalFile(a.file!, a.track!.name)),
            ],
          ),
          body: Column(children: [
            const SizedBox(height: 12),
            CircleAvatar(radius: 56, backgroundColor: scheme.primaryContainer, child: const Icon(Icons.music_note, size: 56)),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
              child: Text(a.track?.name ?? '', maxLines: 2, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis),
            ),
            if (left != null) Text('Stops in ${left + 1} min'),
            Slider(
              max: max(1, length.inMilliseconds).toDouble(),
              value: at.inMilliseconds.clamp(0, max(1, length.inMilliseconds)).toDouble(),
              onChanged: v == null ? null : (x) => a.seek(Duration(milliseconds: x.round())),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(_time(at)), Text(_time(length))]),
            ),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              IconButton(icon: const Icon(Icons.replay_10), onPressed: () => a.skip(-10)),
              IconButton(iconSize: 36, icon: const Icon(Icons.skip_previous), onPressed: a.previous),
              a.loading
                  ? const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator())
                  : IconButton.filled(iconSize: 44, icon: Icon(a.playing ? Icons.pause : Icons.play_arrow), onPressed: a.toggle),
              IconButton(iconSize: 36, icon: const Icon(Icons.skip_next), onPressed: a.next),
              IconButton(icon: const Icon(Icons.forward_10), onPressed: () => a.skip(10)),
            ]),
            Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
              IconButton(
                icon: Icon(Icons.shuffle, color: a.shuffle ? scheme.primary : null),
                onPressed: () => a.change(() => a.shuffle = !a.shuffle),
              ),
              IconButton(
                icon: Icon(a.repeat == 2 ? Icons.repeat_one : Icons.repeat, color: a.repeat > 0 ? scheme.primary : null),
                onPressed: () => a.change(() => a.repeat = (a.repeat + 1) % 3),
              ),
              PopupMenuButton<double>(
                onSelected: (x) => a.change(() => a.speed = x),
                itemBuilder: (_) => [
                  for (final x in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]) PopupMenuItem(value: x, child: Text('${x}x')),
                ],
                child: Padding(padding: const EdgeInsets.all(12), child: Text('${a.speed}x')),
              ),
            ]),
            const Divider(),
            Expanded(
              child: ListView.builder(
                itemCount: a.tracks.length,
                itemBuilder: (_, i) => ListTile(
                  selected: i == a.index,
                  leading: Icon(i == a.index ? Icons.graphic_eq : Icons.audiotrack),
                  title: Text(a.tracks[i].name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => a.open(i),
                ),
              ),
            ),
          ]),
        );
      },
    );
  }
}
