import 'dart:io';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import '../main.dart' show shareLocalFile;

/// Plays a downloaded video inside the app.
class VideoScreen extends StatefulWidget {
  final File file;
  final String title;
  const VideoScreen(this.file, this.title, {super.key});
  @override
  State<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends State<VideoScreen> {
  late final VideoPlayerController video = VideoPlayerController.file(widget.file);
  String? error;

  @override
  void initState() {
    super.initState();
    video.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      video.play();
    }).catchError((Object e) {
      if (mounted) setState(() => error = '$e');
    });
  }

  @override
  void dispose() {
    video.dispose();
    super.dispose();
  }

  String _time(Duration d) {
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '${d.inMinutes}:$seconds';
  }

  void _seek(int seconds) => video.seekTo(video.value.position + Duration(seconds: seconds));

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          title: Text(widget.title),
          actions: [IconButton(icon: const Icon(Icons.share), onPressed: () => shareLocalFile(widget.file, widget.title))],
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
                                child: AspectRatio(aspectRatio: value.aspectRatio, child: VideoPlayer(video)),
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
                        ]),
                ),
        ),
      );
}
