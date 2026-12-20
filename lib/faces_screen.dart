import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../services/face_service.dart';
import '../services/telegram_cloud.dart';
import 'common.dart';

class FacesScreen extends StatefulWidget {
  final TelegramCloud cloud;
  const FacesScreen({super.key, required this.cloud});
  @override
  State<FacesScreen> createState() => _FacesScreenState();
}

class _FacesScreenState extends State<FacesScreen> {
  final svc = FaceService();
  bool ready = false;
  String? error;
  double? progress;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    svc.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      await svc.init();
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => ready = error == null);
  }

  Future<void> _scan(Future<int> Function(void Function(int, int) onProgress) job) async {
    setState(() => progress = 0);
    try {
      final n = await job((d, t) {
        if (mounted) setState(() => progress = t == 0 ? null : d / t);
      });
      toast('Found $n face${n == 1 ? '' : 's'}');
    } catch (e) {
      toast('Scan failed: $e');
    }
    if (mounted) setState(() => progress = null);
  }

  Future<void> _pick() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.image, allowMultiple: true);
    if (r == null || !mounted) return;
    await _scan((cb) => svc.scanFiles(r.paths.whereType<String>().toList(), onProgress: cb));
  }

  @override
  Widget build(BuildContext context) {
    final scanning = progress != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('People'),
        bottom: scanning ? PreferredSize(preferredSize: const Size.fromHeight(4), child: LinearProgressIndicator(value: progress)) : null,
        actions: [
          IconButton(
            tooltip: 'Reset',
            icon: const Icon(Icons.delete_sweep),
            onPressed: !ready || scanning ? null : () async {
              await svc.clearAll();
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      body: error != null
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(error!, textAlign: TextAlign.center)))
          : !ready
              ? const Center(child: CircularProgressIndicator())
              : svc.clusters.isEmpty
                  ? const Center(child: Padding(padding: EdgeInsets.all(24), child: Text('No faces yet. Scan your recent photos or pick some.', textAlign: TextAlign.center)))
                  : GridView.builder(
                      padding: const EdgeInsets.all(12),
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 3, mainAxisSpacing: 12, crossAxisSpacing: 12, childAspectRatio: .85),
                      itemCount: svc.clusters.length,
                      itemBuilder: (_, i) {
                        final c = svc.clusters[i];
                        return InkWell(
                          onTap: () async {
                            await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ClusterScreen(svc: svc, cluster: c, index: i, cloud: widget.cloud)));
                            if (mounted) setState(() {});
                          },
                          child: Column(children: [
                            Expanded(child: ClipOval(child: Image.file(File(c.faces.first.crop), fit: BoxFit.cover, width: double.infinity, cacheWidth: 240))),
                            const SizedBox(height: 4),
                            Text('${c.name} · ${c.faces.length}', maxLines: 1, overflow: TextOverflow.ellipsis),
                          ]),
                        );
                      },
                    ),
      floatingActionButton: !ready || scanning
          ? null
          : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
              FloatingActionButton.small(heroTag: 'pick', onPressed: _pick, child: const Icon(Icons.add_photo_alternate)),
              const SizedBox(height: 8),
              FloatingActionButton.extended(
                heroTag: 'scan',
                onPressed: () => _scan((cb) => svc.scanRecentAssets(limit: 200, onProgress: cb)),
                icon: const Icon(Icons.face_retouching_natural),
                label: const Text('Scan recent'),
              ),
            ]),
    );
  }
}

class ClusterScreen extends StatefulWidget {
  final FaceService svc;
  final FaceCluster cluster;
  final int index;
  final TelegramCloud cloud;
  const ClusterScreen({super.key, required this.svc, required this.cluster, required this.index, required this.cloud});
  @override
  State<ClusterScreen> createState() => _ClusterScreenState();
}

class _ClusterScreenState extends State<ClusterScreen> {
  double? progress;

  Future<void> _rename() async {
    final ctl = TextEditingController(text: widget.cluster.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename'),
        content: TextField(controller: ctl, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    await widget.svc.rename(widget.cluster, name);
    if (mounted) setState(() {});
  }

  /// Uploads the original photos of this person into a cloud folder named after them.
  Future<void> _saveToCloud() async {
    final sources = widget.cluster.faces.map((f) => f.source).toSet().toList();
    setState(() => progress = 0);
    try {
      final folder = await widget.cloud.ensureFolder(widget.cluster.name, colorIdx: widget.index);
      var done = 0, saved = 0;
      for (final s in sources) {
        final f = await widget.svc.resolveSource(s);
        if (f != null) {
          await widget.cloud.upload(f, folder);
          saved++;
        }
        done++;
        if (mounted) setState(() => progress = done / sources.length);
      }
      toast('Saved $saved photo${saved == 1 ? '' : 's'} to "${widget.cluster.name}"');
    } catch (e) {
      toast('Upload failed: $e');
    }
    if (mounted) setState(() => progress = null);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.cluster;
    return Scaffold(
      appBar: AppBar(
        title: Text(c.name),
        bottom: progress == null ? null : PreferredSize(preferredSize: const Size.fromHeight(4), child: LinearProgressIndicator(value: progress)),
        actions: [
          IconButton(icon: const Icon(Icons.edit), onPressed: _rename),
          IconButton(tooltip: 'Save photos to cloud folder', icon: const Icon(Icons.cloud_upload), onPressed: progress == null ? _saveToCloud : null),
        ],
      ),
      body: GridView.builder(
        padding: const EdgeInsets.all(8),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 4, mainAxisSpacing: 6, crossAxisSpacing: 6),
        itemCount: c.faces.length,
        itemBuilder: (_, i) => Image.file(File(c.faces[i].crop), fit: BoxFit.cover, cacheWidth: 200),
      ),
    );
  }
}
