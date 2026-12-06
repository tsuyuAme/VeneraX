import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/pages/aggregated_search_page.dart';
import 'package:venera/pages/search/search_shortcuts.dart';
import 'package:venera/pages/search/artist_batch_search_page.dart';
import 'package:venera/utils/translations.dart';

Map<String, Set<String>> groupArtistShortcuts(List<SearchShortcut> shortcuts) {
  final artists = <String, Set<String>>{};
  for (final shortcut in shortcuts) {
    if (shortcut.kind != SearchShortcutKind.author) continue;
    artists.putIfAbsent(shortcut.value, () => <String>{}).add(
          shortcut.sourceKey,
        );
  }
  return artists;
}

class ArtistFavoritesPage extends StatefulWidget {
  const ArtistFavoritesPage({super.key});

  @override
  State<ArtistFavoritesPage> createState() => _ArtistFavoritesPageState();
}

class _ArtistFavoritesPageState extends State<ArtistFavoritesPage> {
  Map<String, Set<String>> _artists = {};
  String _query = '';

  void _refresh() {
    final artists = groupArtistShortcuts(SearchShortcutManager.instance.all);
    if (mounted) setState(() => _artists = artists);
  }

  @override
  void initState() {
    SearchShortcutManager.instance.addListener(_refresh);
    _refresh();
    super.initState();
  }

  @override
  void dispose() {
    SearchShortcutManager.instance.removeListener(_refresh);
    super.dispose();
  }

  List<MapEntry<String, Set<String>>> get _filtered {
    final q = _query.trim().toLowerCase();
    final entries = _artists.entries.toList();
    if (q.isEmpty) return entries;
    return entries
        .where((e) => e.key.toLowerCase().contains(q))
        .toList(growable: false);
  }

  /// Normalized name -> shortcut that carries an avatar (preferred) for that
  /// name. Built once per build so the item builder stays O(1).
  Map<String, SearchShortcut> _avatarIndex() {
    final out = <String, SearchShortcut>{};
    for (final s in SearchShortcutManager.instance.all) {
      if (!s.isAuthor) continue;
      for (final n in [s.value, if (s.rawValue != null) s.rawValue!]) {
        final key = normalizeAuthorName(n);
        if (key.isEmpty) continue;
        final existing = out[key];
        if (existing == null ||
            (existing.avatar == null && s.avatar != null)) {
          out[key] = s;
        }
      }
    }
    return out;
  }

  void _openSearch(String name, SearchShortcut? shortcut) {
    // Filter results by the author tag (display name + original tag) so comics
    // whose *title* merely contains the keyword don't pollute the artist list.
    context.to(
      () => AggregatedSearchPage(
        keyword: name,
        authorNames: authorAliases(name, shortcut),
      ),
    );
  }

  void _copy(String name) {
    Clipboard.setData(ClipboardData(text: name));
    context.showMessage(message: 'Copied'.tl);
  }

  Future<void> _edit(String name) async {
    // Reuse favorite dialog with a synthetic draft for rename.
    final matches = SearchShortcutManager.instance.all
        .where((s) => s.isAuthor && (s.value == name || s.searchValue == name))
        .toList();
    if (matches.isEmpty) return;
    final draft = matches.first;
    final controller = TextEditingController(text: name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return ContentDialog(
          title: 'Edit'.tl,
          content: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: TextField(
              controller: controller,
              decoration: InputDecoration(
                labelText: 'Author name'.tl,
                border: const OutlineInputBorder(),
              ),
              autofocus: true,
              onSubmitted: (_) => Navigator.of(ctx).pop(true),
            ),
          ),
          actions: [
            Button.text(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('Cancel'.tl),
            ),
            Button.filled(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('Confirm'.tl),
            ),
          ],
        );
      },
    );
    final newName = controller.text.trim();
    controller.dispose();
    if (ok == true && newName.isNotEmpty && newName != name) {
      SearchShortcutManager.instance.updateAuthorName(name, newName);
    }
  }

  void _remove(String name) {
    showConfirmDialog(
      context: context,
      title: 'Unfavorite author'.tl,
      content: name,
      onConfirm: () {
        SearchShortcutManager.instance.removeAuthorByName(name);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final list = _filtered;
    final avatarIndex = _avatarIndex();
    return Scaffold(
      body: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(
            title: Text('Favorite authors'.tl),
            actions: [
              Tooltip(
                message: 'Search all authors'.tl,
                child: IconButton(
                  icon: const Icon(Icons.manage_search),
                  onPressed: () => openArtistBatchSearch(context),
                ),
              ),
            ],
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: TextField(
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: 'Search'.tl,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          ),
          if (list.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  _artists.isEmpty
                      ? 'No favorite artists yet'.tl
                      : 'No results'.tl,
                ),
              ),
            )
          else
            SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) {
                  final entry = list[index];
                  final name = entry.key;
                  final shortcut = avatarIndex[normalizeAuthorName(name)];
                  final rawName = shortcut?.rawValue;
                  final sources = [
                    entry.value.join(', '),
                    if (rawName != null &&
                        normalizeAuthorName(rawName) !=
                            normalizeAuthorName(name))
                      rawName,
                  ].join(' · ');
                  return ListTile(
                    leading: _ArtistAvatar(
                      name: name,
                      shortcut: shortcut,
                    ),
                    title: Text(name),
                    subtitle: Text(sources),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Edit'.tl,
                          icon: const Icon(Icons.edit_outlined, size: 20),
                          onPressed: () => _edit(name),
                        ),
                        IconButton(
                          tooltip: 'Delete'.tl,
                          icon: const Icon(Icons.delete_outline, size: 20),
                          onPressed: () => _remove(name),
                        ),
                        IconButton(
                          tooltip: 'Copy'.tl,
                          icon: const Icon(Icons.copy, size: 20),
                          onPressed: () => _copy(name),
                        ),
                      ],
                    ),
                    onTap: () => _openSearch(name, shortcut),
                    onLongPress: () => _edit(name),
                  );
                },
                childCount: list.length,
              ),
            ),
        ],
      ),
    );
  }
}

/// Artist avatar: the representative cover recorded when following, falling
/// back to the first letter of the name (old shortcuts have no avatar).
class _ArtistAvatar extends StatelessWidget {
  const _ArtistAvatar({required this.name, required this.shortcut});

  final String name;
  final SearchShortcut? shortcut;

  @override
  Widget build(BuildContext context) {
    final fallback = _letter(context);
    final avatar = shortcut?.avatar;
    if (avatar == null || avatar.isEmpty) return fallback;
    return SizedBox(
      width: 40,
      height: 40,
      child: ClipOval(
        child: Image(
          image: CachedImageProvider(
            avatar,
            sourceKey: shortcut!.sourceKey,
          ),
          width: 40,
          height: 40,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => fallback,
        ),
      ),
    );
  }

  Widget _letter(BuildContext context) {
    final trimmed = name.trim();
    final initial = trimmed.isEmpty ? '?' : trimmed.substring(0, 1).toUpperCase();
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: context.colorScheme.primaryContainer,
        shape: BoxShape.circle,
      ),
      child: Text(
        initial,
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: context.colorScheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
