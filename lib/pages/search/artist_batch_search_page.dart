
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/log.dart';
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

  /// Whether works the source gave no upload date for are kept. They can't be
  /// proven recent, so they sort to the very end; off by default.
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

  DateTime? _parseDate(String raw) {
    final m = RegExp(r'^(\d{4})[-/.年](\d{1,2})(?:[-/.月](\d{1,2}))?')
        .firstMatch(raw.trim());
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
    for (final part in c.description.split(RegExp(r'[|/\n]'))) {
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

  /// Everything lands on page 1: the feed is sorted globally, so a partial page
  /// would be sorted wrong.
  Future<Res<List<Comic>>> _loadChunk(int page) async {
    if (page > 1) return const Res(<Comic>[]);

    // A retry after an error starts the scan over.
    if (_finished) {
      _finished = false;
      _done = 0;
      _found = 0;
      _hidden = 0;
      _undated = 0;
      _consecutiveFailures = 0;
      _seen.clear();
    }

    final cutoff = widget.rangeDays > 0
        ? DateTime.now().subtract(Duration(days: widget.rangeDays))
        : null;

    Log.info(
      'ArtistBatch',
      'scan start: ${widget.artists.length} artists, source=${widget.source.key}, '
              'range=${widget.rangeDays}, showUndated=${widget.showUndated}',
    );

    final dated = <({Comic comic, DateTime? date})>[];
    String? lastError;

    for (final artist in widget.artists) {
      if (_disposed) return const Res(<Comic>[]);
      if (dated.length >= _kMaxResults) break;

      Log.info('ArtistBatch', 'query $artist');
      final res = await _searchOne(artist);
      Log.info(
        'ArtistBatch',
        'query done: $artist error=${res?.errorMessage ?? 'none'} '
                'count=${res?.dataOrNull?.length ?? 0}',
      );
      if (_disposed) return const Res(<Comic>[]);

      if (res != null && res.error) {
        lastError = res.errorMessage ?? 'error';
        _consecutiveFailures++;
        if (_consecutiveFailures >= _kMaxConsecutiveFailures) {
          _finished = true;
          if (mounted) setState(() {});
          return Res.error(lastError);
        }
      } else if (res != null) {
        _consecutiveFailures = 0;
        final aliases = _aliases[artist] ?? [artist];
        for (final c in res.data) {
          // Strict author check: a keyword inside a title must not pull in
          // someone else's work.
          if (!comicMatchesAnyAuthor(c, aliases)) {
            _hidden++;
            continue;
          }
          final d = _comicDate(c);
          if (d == null) {
            // No upload date: it can't be proven recent. Always counted (the
            // header reports it); only dropped when a window is set and the
            // user did not opt into undated works. Kept ones sort last.
            _undated++;
            if (cutoff != null && !widget.showUndated) continue;
          } else if (cutoff != null && d.isBefore(cutoff)) {
            continue;
          }
          final key = '${c.sourceKey}\u0000${c.id}';
          if (!_seen.add(key)) continue;
          dated.add((comic: c, date: d));
          if (dated.length >= _kMaxResults) break;
        }
      }

      _done++;
      // Keeps the progress bar moving; a 20-artist scan otherwise looks hung.
      if (mounted) setState(() {});
      await Future.delayed(const Duration(milliseconds: 60));
    }

    _finished = true;

    if (dated.isEmpty) {
      if (mounted) setState(() {});
      if (cutoff != null &&
          !widget.showUndated &&
          _undated > 0 &&
          lastError == null) {
        return Res.error(
          'The source returned no upload dates, so nothing could be filtered '
                  'by recency.'
              .tl,
        );
      }
      return Res.error(lastError ?? 'No recent works'.tl);
    }

    // Newest first, undated last.
    dated.sort((a, b) {
      final da = a.date;
      final db = b.date;
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return db.compareTo(da);
    });

    _found = dated.length;
    Log.info(
      'ArtistBatch',
      'scan done: kept=$_found hidden=$_hidden undated=$_undated',
    );
    if (mounted) setState(() {});
    // subData pins maxPage to 1: there is no page 2.
    return Res([for (final e in dated) e.comic], subData: 1);
  }

  String get _rangeLabel {
    final days = widget.rangeDays;
    if (days <= 0) return 'All time'.tl;
    return '@n days'.tlParams({'n': '$days'});
  }

  /// The progress sliver is not rendered while ComicList shows its first-page
  /// spinner, so mirror the same counters into the app bar - that is the only
  /// place the user can see whether the scan is actually advancing.
  String get _statusLine {
    final parts = <String>[
      widget.source.name,
      _rangeLabel,
      '${_done}/${widget.artists.length} ${'authors'.tl}',
      if (_found > 0) '$_found ${'works'.tl}',
      if (_hidden > 0) '$_hidden ${'filtered out'.tl}',
      if (_undated > 0) '$_undated ${'no date'.tl}',
    ];
    return parts.join(' · ');
  }

  Widget _buildProgress() {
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

    return SliverToBoxAdapter(
      child: Padding(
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
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: _finished ? 1 : ratio),
            ),
          ],
        ),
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
              _statusLine,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      body: ComicList(
        loadPage: _loadChunk,
        leadingSliver: _buildProgress(),
        scrollbarTopPadding: context.padding.top + 56,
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

  final savedUndated = appdata.settings['artistFollowShowUndated'];
  var showUndated = savedUndated is bool && savedUndated;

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
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      value: showUndated,
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      // Pointless while "All time" is selected — everything is
                      // kept anyway.
                      onChanged: rangeDays == 0
                          ? null
                          : (v) => setLocalState(
                                () => showUndated = v ?? false,
                              ),
                      title: Text(
                        'Show works without a date'.tl,
                        style: Theme.of(ctx).textTheme.bodyMedium,
                      ),
                      subtitle: Text(
                        rangeDays == 0
                            ? 'Everything is kept when no time limit is set.'
                                      .tl
                            : 'Listed after the dated ones; they may be older '
                                      'than the selected range.'
                                  .tl,
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ),
                    const SizedBox(height: 8),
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
  appdata.settings['artistFollowShowUndated'] = showUndated;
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
