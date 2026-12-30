import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import '../main.dart' show shareLocalFile;

/// Plays a video or song inside the app, from a file or while it downloads ([stream]).
class VideoScreen extends StatefulWidget {
  final File? file; // null while streaming
  final Uri? stream;
  final String title;
  const VideoScreen(this.file, this.title, {this.stream, super.key});
  @override
  State<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends State<VideoScreen> {
  late final VideoPlayerController video = widget.stream != null
      ? VideoPlayerController.networkUrl(widget.stream!)
      : VideoPlayerController.file(widget.file!);
  static const _phone = MethodChannel('auracloud/share');

  String? error, hint; // hint: the short note in the middle, e.g. "+10s"
  bool controls = true, wide = false, locked = false, loop = false, muted = false, fill = false;
  double speed = 1;
  Duration? dragTo; // where a sideways swipe will jump
  double tapX = 0;
  Timer? hideTimer, hintTimer;

  String get _key => 'video_pos_${widget.title}';

  @override
  void initState() {
    super.initState();
    _keepScreenOn(true);
    _start().catchError((Object e) {
      if (mounted) setState(() => error = '$e');
    });
  }

  void _keepScreenOn(bool on) => _phone.invokeMethod<void>('keepOn', on).catchError((_) {});

  /// Carries on from where this video was left last time.
  Future<void> _start() async {
    await video.initialize();
    final saved = (await SharedPreferences.getInstance()).getInt(_key) ?? 0;
    if (!mounted) return;
    if (saved > 0 && saved < video.value.duration.inMilliseconds) {
      await video.seekTo(Duration(milliseconds: saved));
      _say('আগের জায়গা থেকে · Resumed');
    }
    if (!mounted) return;
    setState(() {});
    await video.play();
    _hideLater();
  }

  /// Remembers the position, unless the video was barely started or nearly over.
  void _remember() {
    final value = video.value;
    if (!value.isInitialized) return;
    final at = value.position.inMilliseconds;
    final keep = at > 5000 && at < value.duration.inMilliseconds - 5000;
    final key = _key;
    SharedPreferences.getInstance().then((p) => keep ? p.setInt(key, at) : p.remove(key));
  }

  void _hideLater() {
    hideTimer?.cancel();
    hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && video.value.isPlaying) setState(() => controls = false);
    });
  }

  void _say(String text) {
    hintTimer?.cancel();
    setState(() => hint = text);
    hintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => hint = null);
    });
  }

  void _playPause() {
    video.value.isPlaying ? video.pause() : video.play();
    setState(() => controls = true);
    _hideLater();
  }

  void _seek(int seconds) {
    video.seekTo(video.value.position + Duration(seconds: seconds));
    _say(seconds > 0 ? '+${seconds}s' : '${seconds}s');
    _hideLater();
  }

  void _setWide(bool on) {
    SystemChrome.setPreferredOrientations(on ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : []);
    SystemChrome.setEnabledSystemUIMode(on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
    if (mounted) setState(() => wide = on);
  }

  @override
  void dispose() {
    _remember();
    _keepScreenOn(false);
    hideTimer?.cancel();
    hintTimer?.cancel();
    if (wide) {
      SystemChrome.setPreferredOrientations([]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    video.dispose();
    super.dispose();
  }

  String _time(Duration d) {
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    final m = d.inMinutes % 60;
    return d.inHours > 0 ? '${d.inHours}:${m.toString().padLeft(2, '0')}:$s' : '$m:$s';
  }

  Widget _round(IconData icon, VoidCallback onTap, {double size = 30}) => IconButton.filled(
        style: IconButton.styleFrom(backgroundColor: Colors.black45, foregroundColor: Colors.white),
        iconSize: size,
        icon: Icon(icon),
        onPressed: onTap,
      );

  Widget _player(VideoPlayerValue value) {
    final width = MediaQuery.sizeOf(context).width;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() => controls = !controls);
        if (controls) _hideLater();
      },
      onDoubleTapDown: (d) => tapX = d.localPosition.dx,
      onDoubleTap: locked
          ? null
          : () => tapX < width / 3
              ? _seek(-10)
              : tapX > width * 2 / 3
                  ? _seek(10)
                  : _playPause(),
      // hold for double speed
      onLongPressStart: locked
          ? null
          : (_) {
              video.setPlaybackSpeed(2);
              hintTimer?.cancel();
              setState(() => hint = '2x ▶▶');
            },
      onLongPressEnd: locked
          ? null
          : (_) {
              video.setPlaybackSpeed(speed);
              setState(() => hint = null);
            },
      // swipe sideways: a full width is 90 seconds
      onHorizontalDragUpdate: locked
          ? null
          : (d) {
              var to = (dragTo ?? value.position) + Duration(milliseconds: (d.delta.dx / width * 90000).round());
              if (to < Duration.zero) to = Duration.zero;
              if (to > value.duration) to = value.duration;
              hintTimer?.cancel();
              setState(() {
                dragTo = to;
                hint = '${_time(to)} / ${_time(value.duration)}';
              });
            },
      onHorizontalDragEnd: locked
          ? null
          : (_) {
              if (dragTo != null) video.seekTo(dragTo!);
              setState(() {
                dragTo = null;
                hint = null;
              });
            },
      child: Stack(fit: StackFit.expand, children: [
        ClipRect(
          child: FittedBox(
            fit: fill ? BoxFit.cover : BoxFit.contain,
            child: SizedBox(width: value.size.width, height: value.size.height, child: VideoPlayer(video)),
          ),
        ),
        if (value.isBuffering) const Center(child: CircularProgressIndicator()),
        if (hint != null)
          Align(
            alignment: const Alignment(0, -.55),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
              child: Text(hint!, style: const TextStyle(color: Colors.white, fontSize: 16)),
            ),
          ),
        if (locked && controls)
          Align(alignment: Alignment.centerLeft, child: _round(Icons.lock, () => setState(() => locked = false))),
        if (!locked && controls) ...[
          Center(
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              _round(Icons.replay_10, () => _seek(-10)),
              const SizedBox(width: 24),
              _round(value.isPlaying ? Icons.pause : Icons.play_arrow, _playPause, size: 48),
              const SizedBox(width: 24),
              _round(Icons.forward_10, () => _seek(10)),
            ]),
          ),
          Align(alignment: Alignment.bottomCenter, child: _bar(value)),
        ],
      ]),
    );
  }

  Widget _bar(VideoPlayerValue value) => Container(
        color: Colors.black54,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          VideoProgressIndicator(video, allowScrubbing: true, padding: const EdgeInsets.symmetric(vertical: 12)),
          IconTheme(
            data: const IconThemeData(color: Colors.white),
            child: Row(children: [
              Expanded(
                child: Text('${_time(value.position)} / ${_time(value.duration)}',
                    style: const TextStyle(color: Colors.white, fontSize: 13)),
              ),
              PopupMenuButton<double>(
                initialValue: speed,
                onSelected: (x) {
                  setState(() => speed = x);
                  video.setPlaybackSpeed(x);
                },
                itemBuilder: (_) => [
                  for (final x in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]) PopupMenuItem(value: x, child: Text('${x}x')),
                ],
                child: Padding(padding: const EdgeInsets.all(8), child: Text('${speed}x', style: const TextStyle(color: Colors.white))),
              ),
              IconButton(
                icon: Icon(muted ? Icons.volume_off : Icons.volume_up, color: Colors.white),
                onPressed: () {
                  setState(() => muted = !muted);
                  video.setVolume(muted ? 0 : 1);
                },
              ),
              IconButton(
                icon: Icon(loop ? Icons.repeat_on : Icons.repeat, color: Colors.white),
                onPressed: () {
                  setState(() => loop = !loop);
                  video.setLooping(loop);
                },
              ),
              IconButton(
                icon: Icon(fill ? Icons.fit_screen : Icons.crop_free, color: Colors.white),
                onPressed: () => setState(() => fill = !fill),
              ),
              IconButton(
                icon: const Icon(Icons.lock_open, color: Colors.white),
                onPressed: () => setState(() => locked = true),
              ),
              IconButton(
                icon: Icon(wide ? Icons.fullscreen_exit : Icons.fullscreen, color: Colors.white),
                onPressed: () => _setWide(!wide),
              ),
            ]),
          ),
        ]),
      );

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !wide && !locked,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (locked) {
            setState(() => controls = true);
          } else {
            _setWide(false);
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          appBar: wide || locked
              ? null
              : AppBar(
                  backgroundColor: Colors.black,
                  foregroundColor: Colors.white,
                  title: Text(widget.title, style: const TextStyle(fontSize: 16, color: Colors.white)),
                  actions: [
                    if (widget.file != null)
                      IconButton(icon: const Icon(Icons.share), onPressed: () => shareLocalFile(widget.file!, widget.title)),
                  ],
                ),
          body: SafeArea(
            child: error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text('This video cannot be played:\n$error', style: const TextStyle(color: Colors.white)),
                    ),
                  )
                : ValueListenableBuilder(
                    valueListenable: video,
                    builder: (_, value, __) =>
                        value.isInitialized ? _player(value) : const Center(child: CircularProgressIndicator()),
                  ),
          ),
        ),
      );
}
