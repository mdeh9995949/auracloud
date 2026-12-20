// On-device face grouping: ML Kit finds faces -> MobileFaceNet (TFLite) embeds them ->
// greedy cosine clustering. Results persist in <documents>/faces/faces.json.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart' show rootBundle;
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:tflite_flutter/tflite_flutter.dart';

const kModelAsset = 'assets/models/mobilefacenet.tflite';
const kEmbedDim = 192;
const kMatchThreshold = 0.6; // cosine similarity; raise for stricter grouping
const kMinFacePx = 48; // ignore tiny faces
const _kMaxSide = 1024;

List<double>? _normalize(List<double> v) {
  var s = 0.0;
  for (final x in v) {
    s += x * x;
  }
  final n = sqrt(s);
  if (n.isNaN || n < 1e-6) return null; // zero/NaN embedding: unusable
  return [for (final x in v) x / n];
}

class FaceEntry {
  final String crop, source; // face thumbnail path, "asset:<id>" or "file:<path>"
  const FaceEntry(this.crop, this.source);
  Map<String, dynamic> toJson() => {'crop': crop, 'source': source};
  factory FaceEntry.fromJson(Map<String, dynamic> j) => FaceEntry(j['crop'] as String, j['source'] as String);
}

class FaceCluster {
  final String id;
  String name;
  List<double> centroid;
  final List<FaceEntry> faces;
  FaceCluster({required this.id, required this.name, required this.centroid, required this.faces});

  void add(List<double> e, FaceEntry entry) {
    final n = faces.length;
    centroid = _normalize([for (var i = 0; i < kEmbedDim; i++) centroid[i] * n + e[i]]) ?? centroid;
    faces.add(entry);
  }

  Map<String, dynamic> toJson() =>
      {'id': id, 'name': name, 'centroid': centroid, 'faces': [for (final f in faces) f.toJson()]};
  factory FaceCluster.fromJson(Map<String, dynamic> j) => FaceCluster(
        id: j['id'] as String,
        name: j['name'] as String,
        centroid: [for (final x in j['centroid'] as List) (x as num).toDouble()],
        faces: [for (final f in j['faces'] as List) FaceEntry.fromJson(Map<String, dynamic>.from(f as Map))],
      );
}

/// Runs in a worker isolate: decode, fix EXIF rotation, downscale, re-encode as JPEG.
Uint8List? _prepare(String path) {
  final d = img.decodeImage(File(path).readAsBytesSync());
  if (d == null) return null;
  var im = img.bakeOrientation(d);
  if (max(im.width, im.height) > _kMaxSide) {
    im = im.width >= im.height ? img.copyResize(im, width: _kMaxSide) : img.copyResize(im, height: _kMaxSide);
  }
  return Uint8List.fromList(img.encodeJpg(im, quality: 90));
}

class FaceService {
  Interpreter? _interp;
  FaceDetector? _detector;
  int _size = 112;
  late Directory _dir;
  bool _stopped = false;
  final clusters = <FaceCluster>[];
  final _scanned = <String>{};

  Future<void> init() async {
    if (_interp != null) return;
    final ByteData data;
    try {
      data = await rootBundle.load(kModelAsset);
    } catch (_) {
      throw StateError('Model missing: add $kModelAsset (MobileFaceNet, 112x112 -> $kEmbedDim floats).');
    }
    final it = Interpreter.fromBuffer(data.buffer.asUint8List());
    final inShape = it.getInputTensor(0).shape;
    final outShape = it.getOutputTensor(0).shape;
    if (inShape.length != 4 || inShape[3] != 3 || outShape.last != kEmbedDim) {
      it.close();
      throw StateError('Unexpected model shapes: input $inShape, output $outShape. Expected [1,S,S,3] -> [1,$kEmbedDim].');
    }
    _size = inShape[1];
    _interp = it;
    _detector = FaceDetector(options: FaceDetectorOptions(performanceMode: FaceDetectorMode.accurate, minFaceSize: 0.1));
    _dir = Directory('${(await getApplicationDocumentsDirectory()).path}/faces');
    await _dir.create(recursive: true);
    await _load();
  }

  void dispose() {
    _stopped = true;
    _interp?.close();
    _detector?.close();
    _interp = null;
  }

  // ---- scanning --------------------------------------------------------------------------
  /// Scans the newest [limit] gallery photos that have not been scanned yet.
  Future<int> scanRecentAssets({int limit = 200, void Function(int done, int total)? onProgress}) async {
    await init();
    if (!(await PhotoManager.requestPermissionExtend()).hasAccess) throw StateError('Photo permission denied');
    final albums = await PhotoManager.getAssetPathList(onlyAll: true, type: RequestType.image);
    if (albums.isEmpty) return 0;
    final assets = await albums.first.getAssetListRange(start: 0, end: limit);
    final todo = assets.where((a) => !_scanned.contains('asset:${a.id}')).toList();
    var found = 0;
    for (var i = 0; i < todo.length && !_stopped; i++) {
      final a = todo[i];
      final bytes = await a.thumbnailDataWithSize(ThumbnailSize.square(_kMaxSide), quality: 90);
      if (bytes != null) found += await _processJpeg(bytes, 'asset:${a.id}');
      _scanned.add('asset:${a.id}');
      onProgress?.call(i + 1, todo.length);
    }
    await _save();
    return found;
  }

  /// Scans photos the user picked from storage.
  Future<int> scanFiles(List<String> paths, {void Function(int done, int total)? onProgress}) async {
    await init();
    var found = 0;
    for (var i = 0; i < paths.length && !_stopped; i++) {
      final jpg = await compute(_prepare, paths[i]);
      if (jpg != null) found += await _processJpeg(jpg, 'file:${paths[i]}');
      _scanned.add('file:${paths[i]}');
      onProgress?.call(i + 1, paths.length);
    }
    await _save();
    return found;
  }

  Future<int> _processJpeg(Uint8List jpg, String source) async {
    final tmp = File('${(await getTemporaryDirectory()).path}/face_scan.jpg');
    await tmp.writeAsBytes(jpg, flush: true);
    final faces = await _detector!.processImage(InputImage.fromFilePath(tmp.path));
    if (faces.isEmpty) return 0;
    final image = img.decodeImage(jpg);
    if (image == null) return 0;
    var n = 0;
    for (final f in faces) {
      final b = f.boundingBox;
      // Padded box, clamped to the image, then trimmed to a centered square.
      final half = max(b.width, b.height) * 0.65;
      final x0 = max(0, (b.center.dx - half).floor()), x1 = min(image.width, (b.center.dx + half).ceil());
      final y0 = max(0, (b.center.dy - half).floor()), y1 = min(image.height, (b.center.dy + half).ceil());
      final w = x1 - x0, h = y1 - y0;
      final s = min(w, h);
      if (s < kMinFacePx) continue;
      final crop = img.copyCrop(image, x: x0 + (w - s) ~/ 2, y: y0 + (h - s) ~/ 2, width: s, height: s);
      final emb = _embed(img.copyResize(crop, width: _size, height: _size));
      if (emb == null) continue;
      final file = File('${_dir.path}/${DateTime.now().microsecondsSinceEpoch}_$n.jpg');
      await file.writeAsBytes(img.encodeJpg(img.copyResize(crop, width: 96, height: 96), quality: 85));
      _assign(emb, FaceEntry(file.path, source));
      n++;
    }
    return n;
  }

  /// Input scaled to [-1, 1] ((x-127.5)/128), RGB. Adjust if you use a different model.
  List<double>? _embed(img.Image im) {
    final s = _size;
    final input = Float32List(s * s * 3);
    var i = 0;
    for (final px in im) {
      input[i++] = (px.r.toDouble() - 127.5) / 128.0;
      input[i++] = (px.g.toDouble() - 127.5) / 128.0;
      input[i++] = (px.b.toDouble() - 127.5) / 128.0;
    }
    final output = List.filled(kEmbedDim, 0.0).reshape([1, kEmbedDim]);
    _interp!.run(input.reshape([1, s, s, 3]), output);
    return _normalize((output[0] as List).cast<double>());
  }

  void _assign(List<double> e, FaceEntry entry) {
    FaceCluster? best;
    var bestSim = kMatchThreshold;
    for (final c in clusters) {
      var sim = 0.0;
      for (var i = 0; i < kEmbedDim; i++) {
        sim += e[i] * c.centroid[i];
      }
      if (sim > bestSim) {
        bestSim = sim;
        best = c;
      }
    }
    if (best == null) {
      clusters.add(FaceCluster(
        id: '${DateTime.now().microsecondsSinceEpoch}',
        name: 'Person ${clusters.length + 1}',
        centroid: e,
        faces: [entry],
      ));
    } else {
      best.add(e, entry);
    }
  }

  // ---- persistence + helpers ---------------------------------------------------------------
  Future<void> rename(FaceCluster c, String name) async {
    c.name = name;
    await _save();
  }

  Future<void> clearAll() async {
    clusters.clear();
    _scanned.clear();
    if (await _dir.exists()) {
      await _dir.delete(recursive: true);
      await _dir.create(recursive: true);
    }
  }

  /// Original photo for a face's source key, or null if it no longer exists.
  Future<File?> resolveSource(String key) async {
    if (key.startsWith('file:')) {
      final f = File(key.substring(5));
      return await f.exists() ? f : null;
    }
    final a = await AssetEntity.fromId(key.substring(6));
    return a?.originFile;
  }

  File get _json => File('${_dir.path}/faces.json');

  Future<void> _load() async {
    clusters.clear();
    _scanned.clear();
    if (!await _json.exists()) return;
    try {
      final j = jsonDecode(await _json.readAsString()) as Map<String, dynamic>;
      for (final c in j['clusters'] as List) {
        clusters.add(FaceCluster.fromJson(Map<String, dynamic>.from(c as Map)));
      }
      _scanned.addAll((j['scanned'] as List).cast<String>());
    } catch (_) {
      clusters.clear(); // corrupted file: start fresh
    }
  }

  Future<void> _save() => _json.writeAsString(jsonEncode({
        'clusters': [for (final c in clusters) c.toJson()],
        'scanned': _scanned.toList(),
      }));
}
