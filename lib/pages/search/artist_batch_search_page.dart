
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

/// Give up after this many consecutive failures (logged-out source, no
/// network) instead of grinding through every remaining artist.
const _kMaxConsecutiveFailures = 3;

/// Hard ceiling on collected works, so a 30-day window over 50 artists can't
/// build a list big enough to hurt.
const _kMaxResults = 800;

/// One collected work plus the upload date the source reported for it.
///
/// The date is kept alongside instead of being re-parsed at render time: the
/// header's "undated" switch re-filters the same list, and re-parsing hundreds
/// of descriptions on the UI isolate for a checkbox tap is exactly the kind of
/// work this page has to avoid.
class _Hit {
  const _Hit(this.comic, this.date);

  final Comic comic;

  /// Null when the source gave no upload date.
  final DateTime? date;
}

/// Search favourited authors on ONE source, keep only recent works, and show
/// everything as a single time-ordered feed.
///
/// All artists are searched sequentially (one request at a time, with a short
/// gap) because the feed has to be globally sorted by date — you can't sort
/// until the last artist is done. Sequential awaits keep the UI isolate free,
/// which is what the 10s "window stopped responding" watchdog actually cares
/// about; the old version fired everything at once and waited on a JS pool that
/// had collapsed to a single engine.
class ArtistBatchSearchPage extends StatefulWidget {
  const ArtistBatchSearchPage({
    super.key,
    required this.artists,
    required this.source,
    this.rangeDays = 7,
    this.showUndated = false,
  });

  final List<String> artists;
  final ComicSource source;

  /// Only works dated within this many days are kept. 0 means no limit.
  final int rangeDays;

  /// Initial state of the "works without a date" switch in the header. The
  /// switch lives here rather than in the setup dialog so it can be flipped
  /// once the user sees how many undated works the source actually returned.
  final bool showUndated;

  @override
  State<ArtistBatchSearchPage> createState() => _ArtistBatchSearchPageState();
}

class _ArtistBatchSearchPageState extends State<ArtistBatchSearchPage> {
  int _done = 0;
  int _found = 0;
  int _hidden = 0;
  int _undated = 0;
  int _consecutiveFailures = 0;

  /// Comics already collected, so a work appearing under two artists' results
  /// is only listed once.
  final Set<String> _seen = <String>{};

  late final Map<String, List<String>> _aliases;

  late bool _showUndated = widget.showUndated;

  /// Everything the scan collected, newest first with the undated works last.
  /// Null until the first scan finishes. Kept so flipping the undated switch
  /// is a re-filter of this list, not a second pass over every artist.
  List<_Hit>? _hits;

  bool _disposed = false;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _aliases = {
      for (final artist in widget.artists) artist: _aliasesFor(artist),
    };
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

  List<Comic> _visibleFrom(List<_Hit> hits) {
    if (_keepsUndated) return [for (final h in hits) h.comic];
    return [
      for (final h in hits)
        if (h.date != null) h.comic,
    ];
  }

  int _countVisible(List<_Hit> hits) {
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
      if (hits != null) _found = _countVisible(hits);
    });
    appdata.settings['artistFollowShowUndated'] = value;
    unawaited(appdata.saveData());
  }

  /// Everything lands on page 1: the feed is sorted globally, so a partial page
  /// would be sorted wrong.
  Future<Res<List<Comic>>> _loadChunk(int page) async {
    if (page > 1) return const Res(<Comic>[]);

    // The undated switch flipped: ComicList was rebuilt with a new key, so it
    // asks for page 1 again. Answer from the cache instead of walking every
    // artist a second time.
    final cached = _hits;
    if (cached != null) {
      _found = _countVisible(cached);
      return Res(_visibleFrom(cached), subData: 1);
    }

    // A retry after an error starts the scan over.
    _done = 0;
    _found = 0;
    _hidden = 0;
    _undated = 0;
    _consecutiveFailures = 0;
    _finished = false;
    _seen.clear();

    final cutoff = widget.rangeDays > 0
        ? DateTime.now().subtract(Duration(days: widget.rangeDays))
        : null;

    final hits = <_Hit>[];
    String? lastError;

    for (final artist in widget.artists) {
      if (_disposed) return const Res(<Comic>[]);
      if (hits.length >= _kMaxResults) break;

      final res = await _searchOne(artist);
      if (_disposed) return const Res(<Comic>[]);

      if (res != null && res.error) {
        lastError = res.errorMessage ?? 'error';
        if (++_consecutiveFailures >= _kMaxConsecutiveFailures) {
          _finished = true;
          if (mounted) setState(() {});
          return Res.error(lastError);
        }
      } else if (res != null) {
        _consecutiveFailures = 0;
        final aliases = _aliases[artist] ?? [artist];
        var processed = 0;
        for (final c in res.data) {
          // Strict author check: a keyword inside a title must not pull in
          // someone else's work.
          if (!comicMatchesAnyAuthor(c, aliases)) {
            _hidden++;
            continue;
          }
          final d = _comicDate(c);
          if (d == null) {
            // No upload date: it can't be proven recent. Always collected —
            // the header switch decides whether it is listed, so flipping it
            // never needs another network pass.
            _undated++;
          } else if (cutoff != null && d.isBefore(cutoff)) {
            continue;
          }
          final key = '${c.sourceKey}\u0000${c.id}';
          if (!_seen.add(key)) continue;
          hits.add(_Hit(c, d));
          if (hits.length >= _kMaxResults) break;
          // A page of results resumes on the UI isolate alongside whatever the
          // home screen's cover refreshes are doing. Hand the isolate back
          // every few items so the heartbeat timer and frames can run.
          if (++processed % 8 == 0) {
            await Future.delayed(Duration.zero);
            if (_disposed) return const Res(<Comic>[]);
          }
        }
      }

      _done++;
      _found = _countVisible(hits);
      // Keeps the progress bar moving; a 20-artist scan otherwise looks hung.
      if (mounted) setState(() {});
      await Future.delayed(const Duration(milliseconds: 60));
    }

    _finished = true;

    if (hits.isEmpty) {
      if (mounted) setState(() {});
      return Res.error(lastError ?? 'No recent works'.tl);
    }

    // Newest first, undated last.
    hits.sort((a, b) {
      final da = a.date;
      final db = b.date;
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return db.compareTo(da);
    });

    _hits = hits;
    _found = _countVisible(hits);
    if (mounted) setState(() {});
    // subData pins maxPage to 1: there is no page 2.
    return Res(_visibleFrom(hits), subData: 1);
  }

  String get _rangeLabel {
    final days = widget.rangeDays;
    if (days <= 0) return 'All time'.tl;
    return '@n days'.tlParams({'n': '$days'});
  }

  /// Header above the grid: scan progress, what got filtered out, and the
  /// switch that reveals the works the source gave no date for.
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
    ].join(' · ');

    // Only offered once the scan is over (the count is final) and a window is
    // set — with "All time" nothing is hidden, so there would be nothing to
    // reveal.
    final canToggleUndated = _finished && widget.rangeDays > 0 && _undated > 0;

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
          if (canToggleUndated) ...[
            const SizedBox(height: 6),
            _UndatedSwitch(value: _showUndated, onChanged: _setShowUndated),
          ],
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(value: _finished ? 1 : ratio),
          ),
        ],
      ),
    );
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
      body: ComicList(
        // Flipping the switch asks for page 1 again; the scan result is cached,
        // so this only re-filters what is already collected.
        key: ValueKey(_showUndated),
        loadPage: _loadChunk,
        // While the first page is loading ComicList renders a bare spinner and
        // skips leadingSliver entirely — which is why the progress used to be
        // hidden behind the spinner. errorLeading is the one slot drawn above
        // that spinner, so the header goes there as well.
        errorLeading: _buildHeader(),
        leadingSliver: SliverToBoxAdapter(child: _buildHeader()),
        scrollbarTopPadding: context.padding.top + 56,
      ),
    );
  }
}

/// Compact checkbox for the header — a full CheckboxListTile would push the
/// grid down more than it is worth.
class _UndatedSwitch extends StatelessWidget {
  const _UndatedSwitch({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(6),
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
            child: Text(
              'Show works without a date'.tl,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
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

const _kRangeOptions = <int>[3, 7, 14, 30, 0];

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
                      runSpacing: 8,
                      children: [
                        for (final s in candidates)
                          ChoiceChip(
                            label: Text(s.name),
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
                      runSpacing: 8,
                      children: [
                        for (final days in _kRangeOptions)
                          ChoiceChip(
                            label: Text(
                              days == 0
                                  ? 'All time'.tl
                                  : '@n days'.tlParams({'n': '$days'}),
                            ),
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
                      'All @n authors are searched one by one on the selected '
                              'source, then merged into one list sorted by '
                              'upload date.'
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
    ),
  );
}

double mathMin(BuildContext ctx) {
  final h = MediaQuery.sizeOf(ctx).height;
  return h > 120 ? h * 0.55 : 360;
}
