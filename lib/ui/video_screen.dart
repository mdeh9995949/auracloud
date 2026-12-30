import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import '../main.dart' show shareLocalFile;

/// Plays a downloaded video inside the app.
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
  String? error;
  bool wide = false; // full screen, sideways

  String get _key => 'video_pos_${widget.title}';

  /// Full screen in landscape, or back to normal.
  void _setWide(bool on) {
    SystemChrome.setPreferredOrientations(on ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : []);
    SystemChrome.setEnabledSystemUIMode(on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
    if (mounted) setState(() => wide = on);
  }

  /// Carries on from where this video was left last time.
  Future<void> _start() async {
    await video.initialize();
    final saved = (await SharedPreferences.getInstance()).getInt(_key) ?? 0;
    if (!mounted) return;
    if (saved > 0 && saved < video.value.duration.inMilliseconds) {
      await video.seekTo(Duration(milliseconds: saved));
    }
    if (!mounted) return;
    setState(() {});
    await video.play();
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

  @override
  void initState() {
    super.initState();
    _start().catchError((Object e) {
      if (mounted) setState(() => error = '$e');
    });
  }

  @override
  void dispose() {
    _remember();
    if (wide) {
      SystemChrome.setPreferredOrientations([]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    video.dispose();
    super.dispose();
  }

  String _time(Duration d) {
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '${d.inMinutes}:$seconds';
  }

  void _seek(int seconds) => video.seekTo(video.value.position + Duration(seconds: seconds));

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !wide,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _setWide(false);
        },
        child: Scaffold(
        backgroundColor: Colors.black,
        appBar: wide ? null : AppBar(
          title: Text(widget.title),
          actions: [
            if (widget.file != null)
              IconButton(icon: const Icon(Icons.share), onPressed: () => shareLocalFile(widget.file!, widget.title)),
          ],
        ),
        body: SafeArea(
          child: error != null
              ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text('This video cannot be played:\n$error')))
              : ValueListenableBuilder(
                  valueListenable: video,
                  builder: (_, value, __) => !value.isInitialized
                      ? const Center(child: CircularProgressIndicator())
                      : Column(children: [
                          Expanded(
                            child: Center(
                              child: GestureDetector(
                                onTap: () => value.isPlaying ? video.pause() : video.play(),
                                child: AspectRatio(
                                  aspectRatio: value.aspectRatio,
                                  child: Stack(alignment: Alignment.center, children: [
                                    VideoPlayer(video),
                                    if (value.isBuffering) const CircularProgressIndicator(),
                                  ]),
                                ),
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: VideoProgressIndicator(video, allowScrubbing: true, padding: const EdgeInsets.symmetric(vertical: 12)),
                          ),
                          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                            Text(_time(value.position)),
                            IconButton(icon: const Icon(Icons.replay_10), onPressed: () => _seek(-10)),
                            IconButton(
                              iconSize: 48,
                              icon: Icon(value.isPlaying ? Icons.pause_circle : Icons.play_circle),
                              onPressed: () => value.isPlaying ? video.pause() : video.play(),
                            ),
                            IconButton(icon: const Icon(Icons.forward_10), onPressed: () => _seek(10)),
                            Text(_time(value.duration)),
                          ]),
                          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                            PopupMenuButton<double>(
                              initialValue: value.playbackSpeed,
                              onSelected: video.setPlaybackSpeed,
                              itemBuilder: (_) => [
                                for (final x in const [0.5, 1.0, 1.25, 1.5, 2.0]) PopupMenuItem(value: x, child: Text('${x}x')),
                              ],
                              child: Padding(padding: const EdgeInsets.all(12), child: Text('Speed ${value.playbackSpeed}x')),
                            ),
                            IconButton(
                              icon: Icon(wide ? Icons.fullscreen_exit : Icons.fullscreen),
                              tooltip: 'Full screen',
                              onPressed: () => _setWide(!wide),
                            ),
                          ]),
                        ]),
                ),
        ),
      ),
      );
}
