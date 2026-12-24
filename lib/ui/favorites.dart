import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart' show cloud, fileIcon, openCloudFile;
import '../services/telegram_cloud.dart';
import 'common.dart';

const _kFavorites = 'favorite_ids';

/// Favorites are remembered on this phone, by the file's first message id.
Future<Set<String>> favoriteIds() async =>
    ((await SharedPreferences.getInstance()).getStringList(_kFavorites) ?? const []).toSet();

/// Adds or removes [f]. Returns true if it is a favorite now.
Future<bool> toggleFavorite(CloudFile f) async {
  final ids = await favoriteIds();
  final id = '${f.messageIds.first}';
  final added = ids.add(id);
  if (!added) ids.remove(id);
  await (await SharedPreferences.getInstance()).setStringList(_kFavorites, ids.toList());
  return added;
}

class FavoriteButton extends StatefulWidget {
  final CloudFile file;
  const FavoriteButton(this.file, {super.key});
  @override
  State<FavoriteButton> createState() => _FavoriteButtonState();
}

class _FavoriteButtonState extends State<FavoriteButton> {
  bool on = false;

  @override
  void initState() {
    super.initState();
    favoriteIds().then((ids) {
      if (mounted) setState(() => on = ids.contains('${widget.file.messageIds.first}'));
    });
  }

  @override
  Widget build(BuildContext context) => IconButton(
        icon: Icon(on ? Icons.star : Icons.star_border, color: on ? Colors.amber : null),
        tooltip: 'Favorite',
        onPressed: () async {
          final now = await toggleFavorite(widget.file);
          if (mounted) setState(() => on = now);
        },
      );
}

class FavoritesScreen extends StatefulWidget {
  const FavoritesScreen({super.key});
  @override
  State<FavoritesScreen> createState() => _FavoritesScreenState();
}

class _FavoritesScreenState extends State<FavoritesScreen> {
  List<CloudFile>? files;
  String? error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final ids = await favoriteIds();
      final all = await cloud.listFiles();
      files = all.where((f) => ids.contains('${f.messageIds.first}')).toList();
      error = null;
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final list = files;
    return Scaffold(
      appBar: AppBar(title: const Text('Favorites')),
      body: error != null
          ? Padding(padding: const EdgeInsets.all(24), child: Text('Could not load favorites:\n$error'))
          : list == null
              ? const Center(child: CircularProgressIndicator())
              : list.isEmpty
                  ? const Center(child: Padding(padding: EdgeInsets.all(32), child: Text('No favorites yet. Open a photo and tap the star.')))
                  : ListView(children: [
                      for (final f in list)
                        ListTile(
                          leading: Icon(fileIcon(f.name)),
                          title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(mb(f.size)),
                          trailing: IconButton(
                            icon: const Icon(Icons.star, color: Colors.amber),
                            onPressed: () async {
                              await toggleFavorite(f);
                              await _load();
                            },
                          ),
                          onTap: () async {
                            await openCloudFile(context, f);
                          },
                        ),
                    ]),
    );
  }
}
