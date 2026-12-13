import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/pages/search/search_shortcuts.dart';
import 'package:venera/utils/translations.dart';

/// Per-request timeout. 20s used to let one stuck source stall a whole batch.
const _kSearchTimeout = Duration(seconds: 10);

/// Give up after this many failures in total (logged-out source, no network)
/// instead of grinding through every remaining artist.
const _kMaxConsecutiveFailures = 3;

/// Hard ceiling on collected works, so a 6-month window over 50 artists can't
/// build a list big enough to hurt. One page per artist is roughly 25-100
/// items, so this only bites on very wide windows; the header says so when it
/// does.
const _kMaxResults = 1500;

/// How many artists are in flight at once.
///
/// Three is the point where the wall clock drops noticeably (a 20-artist scan
/// is 20 network round trips) while the source still sees a human-ish request
/// rate. Everything still runs on the UI isolate, so a larger number only
/// trades stalls for throughput.
const _kConcurrency = 3;

/// One collected work plus the upload date the source reported for it.
///
/// The date is kept alongside instead of being re-parsed at render time: the
/// header's "undated" switch re-filters the same list, and re-parsing hundreds
/// of descriptions on the UI isolate for a checkbox tap is exactly the kind of
/// work this page has to avoid.
class _Hit {
  const _Hit(this.comic, this.date, this.artist);

  final Comic comic;

  /// Null when the source gave no upload date.
  final DateTime? date;

  /// The followed author this work was found under, used to group the works
  /// that carry no date (they can't be ordered against anything, so the author
  /// is the only meaningful grouping left).
  final String artist;
}

/// Search favourited authors on ONE source, keep only recent works, and show
/// everything as a single time-ordered feed.
///
/// The results are laid out directly in a [CustomScrollView] instead of going
/// through [ComicList]: works with an upload date form one date-ordered grid,
/// and the rest sit below in per-author groups that can be folded away.
class ArtistBatchSearchPage extends StatefulWidget {
  const ArtistBatchSearchPage({
    super.key,
    required this.artists,
    required this.source,
    this.rangeDays = 7,
    this.showUndated = false,
    this.showFiltered = false,
  });

  final List<String> artists;
  final ComicSource source;

  /// Only works dated within this many days are kept. 0 means no limit.
  final int rangeDays;

  /// Initial state of the "works without a date" switch in the header. The
  /// switch lives here rather than in the setup dialog so it can be flipped
  /// once the user sees how many undated works the source actually returned.
  final bool showUndated;

  /// Initial state of the "works filtered out" switch. Same reasoning as
  /// [showUndated]: the count is only known after the scan.
  final bool showFiltered;

  @override
  State<ArtistBatchSearchPage> createState() => _ArtistBatchSearchPageState();
}

class _ArtistBatchSearchPageState extends State<ArtistBatchSearchPage> {
  int _done = 0;
  int _found = 0;
  int _hidden = 0;
  int _undated = 0;
  int _consecutiveFailures = 0;

  /// Set when the scan stopped at [_kMaxResults] with artists left over, so the
  /// header can say why the feed is shorter than the window would suggest.
  bool _truncated = false;

  /// Comics already collected, so a work appearing under two artists' results
  /// is only listed once.
  final Set<String> _seen = <String>{};

  /// Same, for the works that failed the author check. Kept in its own set so
  /// a work rejected under one artist can still be listed when it legitimately
  /// matches another one.
  final Set<String> _seenFiltered = <String>{};

  /// Author groups the user folded away.
  final Set<String> _collapsed = <String>{};

  late final Map<String, List<String>> _aliases;

  late bool _showUndated = widget.showUndated;

  late bool _showFiltered = widget.showFiltered;

  /// Everything the scan collected, newest first with the undated works last.
  /// Null until the first scan finishes. Kept so flipping the undated switch
  /// is a rebuild of the layout, not a second pass over every artist.
  List<_Hit>? _hits;

  /// Works the author check threw away. Collected for the same reason as
  /// [_hits]: the header switch reveals them without a second network pass.
  List<_Hit>? _filtered;

  String? _error;

  bool _disposed = false;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _aliases = {
      for (final artist in widget.artists) artist: _aliasesFor(artist),
    };
    unawaited(_scan());
  }

  @override
  void dispose() {
    // Lets an in-flight scan stop instead of walking the remaining artists.
    _disposed = true;
    super.dispose();
  }

  // Compiled once: a RegExp literal builds a new instance per evaluation, and
  // these run for every result of every artist.
  static final RegExp _kDateRE = RegExp(
    r'^(\d{4})[-/.年](\d{1,2})(?:[-/.月](\d{1,2}))?',
  );
  static final RegExp _kDescriptionSplitRE = RegExp(r'[|/\n]');

  DateTime? _parseDate(String raw) {
    final m = _kDateRE.firstMatch(raw.trim());
    if (m == null) return null;
    final y = int.tryParse(m.group(1)!);
    final mo = int.tryParse(m.group(2)!);
    final d = int.tryParse(m.group(3) ?? '1');
    if (y == null || mo == null || d == null) return null;
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    return DateTime(y, mo, d);
  }

  /// Date a list result was uploaded.
  ///
  /// These sources emit a structured `time:YYYY-M-D` tag (e-hentai, wnacg,
  /// picacg and jm all do), which is far more reliable than scraping the
  /// human-readable description line.
  DateTime? _comicDate(Comic c) {
    for (final tag in c.tags ?? const <String>[]) {
      final idx = tag.indexOf(':');
      if (idx <= 0) continue;
      final ns = tag.substring(0, idx).trim().toLowerCase();
      if (ns != 'time' && ns != 'date' && ns != 'update' && ns != 'upload') {
        continue;
      }
      final d = _parseDate(tag.substring(idx + 1));
      if (d != null) return d;
    }
    // Fallback for sources that only put the date in the description.
    for (final part in c.description.split(_kDescriptionSplitRE)) {
      final d = _parseDate(part);
      if (d != null) return d;
    }
    return null;
  }

  /// Every name this artist is known by (display name + original tag).
  List<String> _aliasesFor(String artist) {
    for (final s in SearchShortcutManager.instance.all) {
      if (s.isAuthor && s.matchesAuthorName(artist)) {
        return authorAliases(artist, s);
      }
    }
    return authorAliases(artist);
  }

  Future<Res<List<Comic>>?> _searchOne(String artist) async {
    final data = widget.source.searchPageData;
    if (data == null) return null;
    final options =
        (data.searchOptions ?? []).map((e) => e.defaultValue).toList();
    try {
      final future = () async {
        if (data.loadPage != null) {
          return await data.loadPage!(artist, 1, options);
        }
        if (data.loadNext != null) {
          return await data.loadNext!(artist, null, options);
        }
        return const Res(<Comic>[]);
      }();
      return await future.timeout(_kSearchTimeout);
    } on TimeoutException {
      return Res.error('Timeout'.tl);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  /// Undated works are hidden unless the switch is on. "All time" keeps
  /// everything, so the switch has nothing to hide there.
  bool get _keepsUndated => _showUndated || widget.rangeDays <= 0;

  int _visibleCount(List<_Hit> hits) {
    if (_keepsUndated) return hits.length;
    var n = 0;
    for (final h in hits) {
      if (h.date != null) n++;
    }
    return n;
  }

  void _setShowUndated(bool value) {
    if (_showUndated == value) return;
    setState(() {
      _showUndated = value;
      final hits = _hits;
      if (hits != null) _found = _visibleCount(hits);
    });
    appdata.settings['artistFollowShowUndated'] = value;
    unawaited(appdata.saveData());
  }

  void _setShowFiltered(bool value) {
    if (_showFiltered == value) return;
    setState(() => _showFiltered = value);
    appdata.settings['artistFollowShowFiltered'] = value;
    unawaited(appdata.saveData());
  }

  void _toggleGroup(String artist) {
    setState(() {
      if (!_collapsed.remove(artist)) _collapsed.add(artist);
    });
  }

  void _toggleAll(Iterable<String> artists) {
    final allCollapsed = artists.every(_collapsed.contains);
    setState(() {
      if (allCollapsed) {
        _collapsed.removeAll(artists);
      } else {
        _collapsed.addAll(artists);
      }
    });
  }

  void _restart() {
    setState(() {
      _hits = null;
      _filtered = null;
      _error = null;
    });
    unawaited(_scan());
  }

  /// Walk every followed artist with a small worker pool.
  ///
  /// The feed has to be globally sorted by date, so nothing is shown until the
  /// last artist is done — running three at a time is what keeps that wait
  /// tolerable.
  Future<void> _scan() async {
    _done = 0;
    _found = 0;
    _hidden = 0;
    _undated = 0;
    _consecutiveFailures = 0;
    _seen.clear();
    _seenFiltered.clear();
    _finished = false;
    _truncated = false;

    final cutoff = widget.rangeDays > 0
        ? DateTime.now().subtract(Duration(days: widget.rangeDays))
        : null;

    final hits = <_Hit>[];
    final filtered = <_Hit>[];
    var next = 0;
    var aborted = false;
    String? lastError;

    Future<void> worker() async {
      while (true) {
        if (_disposed || aborted) return;
        if (hits.length >= _kMaxResults) {
          if (next < widget.artists.length) _truncated = true;
          return;
        }
        final index = next++;
        if (index >= widget.artists.length) return;
        final artist = widget.artists[index];

        final res = await _searchOne(artist);
        if (_disposed) return;

        if (res != null && res.error) {
          lastError = res.errorMessage ?? 'error';
          if (++_consecutiveFailures >= _kMaxConsecutiveFailures) {
            aborted = true;
            return;
          }
        } else if (res != null) {
          _consecutiveFailures = 0;
          final aliases = _aliases[artist] ?? [artist];
          var processed = 0;
          for (final c in res.data) {
            final d = _comicDate(c);
            // Same recency window for both lists: a work outside the range is
            // not interesting even as a "what got dropped" sample.
            if (d != null && cutoff != null && d.isBefore(cutoff)) continue;

            // Strict author check: a keyword inside a title must not pull in
            // someone else's work.
            if (!comicMatchesAnyAuthor(c, aliases)) {
              final key = '${c.sourceKey}\u0000${c.id}';
              // Already listed as a real hit under another artist — showing it
              // here as well would just be the same card twice.
              if (!_seen.contains(key) &&
                  _seenFiltered.add(key) &&
                  filtered.length < _kMaxResults) {
                filtered.add(_Hit(c, d, artist));
              }
              _hidden = filtered.length;
              continue;
            }

            if (d == null) {
              // No upload date: it can't be proven recent. Always collected —
              // the header switch decides whether it is listed, so flipping it
              // never needs another network pass.
              _undated++;
            }
            final key = '${c.sourceKey}\u0000${c.id}';
            if (!_seen.add(key)) continue;
            hits.add(_Hit(c, d, artist));
            if (hits.length >= _kMaxResults) {
              _truncated = true;
              break;
            }
            // A page of results resumes on the UI isolate alongside whatever
            // the rest of the app is doing. Hand the isolate back every few
            // items so the heartbeat timer and frames can run.
            if (++processed % 8 == 0) {
              await Future.delayed(Duration.zero);
              if (_disposed) return;
            }
          }
        }

        _done++;
        _found = _visibleCount(hits);
        // Keeps the progress bar moving; a 20-artist scan otherwise looks hung.
        if (mounted) setState(() {});
      }
    }

    await Future.wait([
      for (var i = 0; i < _kConcurrency; i++) worker(),
    ]);

    if (_disposed) return;

    _finished = true;

    if (hits.isEmpty && filtered.isEmpty) {
      if (mounted) setState(() => _error = lastError ?? 'No recent works'.tl);
      return;
    }

    // Newest first, undated last.
    int byDate(_Hit a, _Hit b) {
      final da = a.date;
      final db = b.date;
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return db.compareTo(da);
    }

    hits.sort(byDate);
    filtered.sort(byDate);

    if (!mounted) {
      _hits = hits;
      _filtered = filtered;
      return;
    }
    setState(() {
      _hits = hits;
      _filtered = filtered;
      _found = _visibleCount(hits);
    });
  }

  String get _rangeLabel => _rangeText(widget.rangeDays);

  /// Header above the grid: scan progress, what got filtered out, and the
  /// switches that reveal the works the feed would otherwise drop.
  Widget _buildHeader() {
    final total = widget.artists.length;
    final double? ratio = total == 0
        ? null
        : (_done / total).clamp(0.0, 1.0).toDouble();
    final detail = <String>[
      '$_done/$total ${'authors'.tl}',
      if (_found > 0) '$_found ${'works'.tl}',
      if (_hidden > 0) '$_hidden ${'filtered out'.tl}',
      if (_undated > 0) '$_undated ${'no date'.tl}',
      if (_truncated) 'Result limit reached'.tl,
    ].join(' · ');

    // Only offered once the scan is over (the count is final) and a window is
    // set — with "All time" nothing is hidden, so there would be nothing to
    // reveal.
    final canToggleUndated = _finished && widget.rangeDays > 0 && _undated > 0;
    final canToggleFiltered = _finished && _hidden > 0;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _finished ? 'Done'.tl : 'Searching…'.tl,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 4),
          Text(detail, style: Theme.of(context).textTheme.bodySmall),
          if (canToggleUndated)
            _HeaderSwitch(
              label: 'Show works without a date'.tl,
              value: _showUndated,
              onChanged: _setShowUndated,
            ),
          if (canToggleFiltered)
            _HeaderSwitch(
              label: 'Show filtered out works'.tl,
              value: _showFiltered,
              onChanged: _setShowFiltered,
            ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(value: _finished ? 1 : ratio),
          ),
        ],
      ),
    );
  }

  Widget _buildUndatedTitle(List<String> artists, int total) {
    final allCollapsed = artists.every(_collapsed.contains);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${'Works without a date'.tl} · $total',
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          TextButton(
            onPressed: () => _toggleAll(artists),
            child: Text(allCollapsed ? 'Expand all'.tl : 'Collapse all'.tl),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildBody() {
    final error = _error;
    if (error != null && _hits == null) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(error, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  Button.filled(onPressed: _restart, child: Text('Retry'.tl)),
                ],
              ),
            ),
          ),
        ),
      ];
    }

    final hits = _hits;
    if (hits == null) {
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }

    final dated = <Comic>[];
    final undated = <String, List<Comic>>{};
    for (final hit in hits) {
      if (hit.date != null) {
        dated.add(hit.comic);
      } else if (_keepsUndated) {
        (undated[hit.artist] ??= <Comic>[]).add(hit.comic);
      }
    }

    final slivers = <Widget>[];
    if (dated.isNotEmpty) {
      slivers.add(SliverGridComics(comics: dated));
    }
    if (undated.isNotEmpty) {
      // Followed-artist order, so the groups don't jump around between runs.
      final names = [
        for (final a in widget.artists)
          if (undated.containsKey(a)) a,
      ];
      slivers.add(
        SliverToBoxAdapter(
          child: _buildUndatedTitle(
            names,
            undated.values.fold<int>(0, (sum, list) => sum + list.length),
          ),
        ),
      );
      for (final name in names) {
        final comics = undated[name]!;
        final collapsed = _collapsed.contains(name);
        slivers.add(
          SliverToBoxAdapter(
            child: _UndatedGroupHeader(
              artist: name,
              count: comics.length,
              collapsed: collapsed,
              onTap: () => _toggleGroup(name),
            ),
          ),
        );
        if (!collapsed) {
          slivers.add(
            SliverGridComics(
              key: ValueKey('undated-$name'),
              comics: comics,
            ),
          );
        }
      }
    }

    // Only materialised when the switch is on: the grid builds a tile per
    // entry, and the filtered list can be as long as the feed itself.
    final filtered = _showFiltered ? _filtered : null;
    final hasFiltered = filtered != null && filtered.isNotEmpty;

    if (slivers.isEmpty && !hasFiltered) {
      slivers.add(
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: Text('No recent works'.tl)),
        ),
      );
    }

    if (filtered != null && filtered.isNotEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: _SectionTitle('Filtered out'.tl, filtered.length),
        ),
      );
      slivers.add(
        SliverGridComics(
          key: const ValueKey('filtered'),
          comics: [for (final h in filtered) h.comic],
        ),
      );
    }
    return slivers;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: Appbar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Search all authors'.tl),
            Text(
              '${widget.source.name} · $_rangeLabel',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      // Not [ComicList]: the feed is two different layouts (one date-ordered
      // grid, then per-author groups), and ComicList's first-page branch
      // renders a bare spinner that hid the progress header entirely.
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: _buildHeader()),
          ..._buildBody(),
        ],
      ),
    );
  }
}

/// Fold/unfold header for one author's undated works.
class _UndatedGroupHeader extends StatelessWidget {
  const _UndatedGroupHeader({
    required this.artist,
    required this.count,
    required this.collapsed,
    required this.onTap,
  });

  final String artist;
  final int count;
  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
        child: Row(
          children: [
            Icon(
              collapsed ? Icons.chevron_right : Icons.expand_more,
              size: 20,
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall,
              ),
            ),
            const SizedBox(width: 8),
            Text('$count', style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

/// Compact checkbox for the header — a full CheckboxListTile would push the
/// grid down more than it is worth.
class _HeaderSwitch extends StatelessWidget {
  const _HeaderSwitch({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 24,
              height: 24,
              child: Checkbox(
                value: value,
                onChanged: (v) => onChanged(v ?? false),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(label, style: Theme.of(context).textTheme.bodySmall),
            ),
          ],
        ),
      ),
    );
  }
}

/// Title row for an extra section below the main feed.
class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title, this.count);

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 4),
      child: Text(
        '$title · $count',
        style: Theme.of(context).textTheme.titleSmall,
      ),
    );
  }
}

List<ComicSource> _searchableSources() {
  final all =
      ComicSource.all().where((e) => e.searchPageData != null).toList();
  final settings = appdata.settings['searchSources'];
  if (settings is! List || settings.isEmpty) return all;
  final keys = settings.whereType<String>().toSet();
  final filtered = all.where((s) => keys.contains(s.key)).toList();
  return filtered.isEmpty ? all : filtered;
}

/// Recency windows, in days. Months are counted as 30 days.
const _kRangeOptions = <int>[7, 14, 30, 90, 180, 0];

/// Label for a window, shared by the picker and the app bar subtitle.
String _rangeText(int days) {
  if (days <= 0) return 'All time'.tl;
  if (days == 30) return '1 month'.tl;
  if (days % 30 == 0) return '@n months'.tlParams({'n': '${days ~/ 30}'});
  return '@n days'.tlParams({'n': '$days'});
}

/// Pick ONE source and a recency window, then search every followed author.
///
/// Single source on purpose: the cross-source version multiplied the request
/// count by the number of sources while the sources mostly overlap anyway.
/// Same model as JHenTai's artist feed.
Future<void> openArtistBatchSearch(BuildContext context) async {
  final names = <String>{};
  for (final s in SearchShortcutManager.instance.all) {
    if (s.isAuthor) names.add(s.value);
  }
  if (names.isEmpty) {
    context.showMessage(message: 'No favorite artists yet'.tl);
    return;
  }

  final candidates = _searchableSources();
  if (candidates.isEmpty) {
    context.showMessage(message: 'No Search Sources'.tl);
    return;
  }

  final savedSources = SearchShortcutManager.instance.artistFollowSourceKeys;
  var selected = candidates
      .firstWhere(
        (s) => savedSources.contains(s.key),
        orElse: () => candidates.first,
      )
      .key;

  final savedRange = appdata.settings['artistFollowRangeDays'];
  var rangeDays = 7;
  if (savedRange is int && _kRangeOptions.contains(savedRange)) {
    rangeDays = savedRange;
  }

  // Carried over from the last time the switch was used; it is no longer part
  // of this dialog because the count is only known after the scan.
  final savedUndated = appdata.settings['artistFollowShowUndated'];
  final showUndated = savedUndated is bool && savedUndated;
  final savedFiltered = appdata.settings['artistFollowShowFiltered'];
  final showFiltered = savedFiltered is bool && savedFiltered;

  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setLocalState) {
          return ContentDialog(
            title: 'Search all authors'.tl,
            content: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 520,
                maxHeight: mathMin(ctx),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Source'.tl, style: Theme.of(ctx).textTheme.titleSmall),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final s in candidates)
                          ChoiceChip(
                            label: Text(s.name),
                            // Set on the widget as well as the app theme: a
                            // padded tap target adds 8dp above and below every
                            // chip, which reads as a huge gap between wrapped
                            // rows. The widget value always wins, so this holds
                            // even if a caller rebuilds the theme.
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            visualDensity: VisualDensity.compact,
                            selected: selected == s.key,
                            onSelected: (v) {
                              if (!v) return;
                              setLocalState(() => selected = s.key);
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Uploaded within'.tl,
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final days in _kRangeOptions)
                          ChoiceChip(
                            label: Text(_rangeText(days)),
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            visualDensity: VisualDensity.compact,
                            selected: rangeDays == days,
                            onSelected: (v) {
                              if (!v) return;
                              setLocalState(() => rangeDays = days);
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'All @n authors are searched on the selected source, '
                              'then merged into one list sorted by upload date.'
                          .tlParams({'n': '${names.length}'}),
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                  ],
                ),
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
    },
  );

  if (ok != true || !context.mounted) return;

  final source = candidates.firstWhere((s) => s.key == selected);
  // Remember both choices as the defaults for next time.
  SearchShortcutManager.instance.setArtistFollowSourceKeys([source.key]);
  appdata.settings['artistFollowRangeDays'] = rangeDays;
  unawaited(appdata.saveData());

  context.to(
    () => ArtistBatchSearchPage(
      artists: names.toList(),
      source: source,
      rangeDays: rangeDays,
      showUndated: showUndated,
      showFiltered: showFiltered,
    ),
  );
}

double mathMin(BuildContext ctx) {
  final h = MediaQuery.sizeOf(ctx).height;
  return h > 120 ? h * 0.55 : 360;
}
