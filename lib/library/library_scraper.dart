import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:string_similarity/string_similarity.dart';

import '../database/app_database.dart';
import '../storage/storage_path.dart';
import '../utils/app_logger.dart';
import 'deterministic_keys.dart';
import 'library_repository.dart';
import 'scrapers/nfo_reader.dart';
import 'scrapers/scraped_metadata.dart';
import 'scrapers/server_metadata_provider.dart';

typedef MountTextReader = Future<String?> Function(String mountId, String path);

class ScrapeSummary {
  const ScrapeSummary({
    this.matched = 0,
    this.unmatched = 0,
    this.merged = 0,
    this.skipped = 0,
    this.stoppedBy,
    this.stoppedByMissingKey = false,
  });

  final int matched;
  final int unmatched;

  /// Titles folded into one that was already in the library.
  final int merged;

  /// Titles left queued because no source that could look them up is
  /// configured. They are tried again once one is.
  final int skipped;

  /// Set when scraping stopped early: a missing or rejected API key, or the
  /// network being down. The titles not reached stay queued.
  final String? stoppedBy;

  /// True when scraping stopped specifically because TMDB credentials are not configured.
  final bool stoppedByMissingKey;

  bool get hasChanges => matched > 0 || unmatched > 0 || merged > 0;
}

/// Identifies the library's provisional titles and puts them on a shelf.
///
/// For each movie or show the scanner created from a file name: search the
/// online providers, pick a confident match, write its details, and file the
/// title under the shelf its metadata calls for (anime, variety, ...). A
/// title nothing matches stays off every shelf until the user matches it by
/// hand. Titles the user matched by hand are never touched.
///
/// Scraping works from the database alone; it never reads from a mount.
class LibraryScraper {
  LibraryScraper(this._db, this._repo, {required List<MetadataProvider> providers, this._readText})
    : _metadataProviders = providers;

  final AppDatabase _db;
  final LibraryRepository _repo;
  final List<MetadataProvider> _metadataProviders;
  final MountTextReader? _readText;
  bool _bangumiUnreachable = false;

  ServerMetadataProvider? get _serverProvider => _metadataProviders.whereType<ServerMetadataProvider>().firstOrNull;

  bool _usesDynamicArtwork(String? workKey) =>
      _serverProvider != null && DeterministicKeys.isPublicArtworkWorkKey(workKey);

  bool get _hasNonBangumiProvider => _metadataProviders.any((p) => p.source != 'bangumi');

  bool _shouldFallbackFrom(MetadataProvider provider) => provider.source == 'bangumi' && _hasNonBangumiProvider;

  ({String provider, String id})? _providerAndIdFor(LibraryItemRow item) {
    final src = (item.metadataSource ?? '').toLowerCase();
    if (src == 'tmdb' && item.tmdbId != null && item.tmdbId!.isNotEmpty) {
      return (provider: 'tmdb', id: item.tmdbId!);
    }
    if (src == 'bangumi' && item.bangumiId != null && item.bangumiId!.isNotEmpty) {
      return (provider: 'bangumi', id: item.bangumiId!);
    }
    if (src == 'douban' && item.doubanId != null && item.doubanId!.isNotEmpty) {
      return (provider: 'douban', id: item.doubanId!);
    }
    if (item.tmdbId != null && item.tmdbId!.isNotEmpty) return (provider: 'tmdb', id: item.tmdbId!);
    if (item.bangumiId != null && item.bangumiId!.isNotEmpty) return (provider: 'bangumi', id: item.bangumiId!);
    if (item.doubanId != null && item.doubanId!.isNotEmpty) return (provider: 'douban', id: item.doubanId!);
    return null;
  }

  ({String provider, String id})? _seasonProviderAndIdForWork(ScrapedTitle work) {
    if (work.tmdbId != null && work.tmdbId!.isNotEmpty) return (provider: 'tmdb', id: work.tmdbId!);
    final primary = work.primaryId;
    if (primary != null && primary.isNotEmpty) return (provider: work.source, id: primary);
    return null;
  }

  /// Below this a search hit is not trusted and the title stays unmatched.
  static const double _acceptScore = 0.72;

  static const List<String> _posterNames = ['poster', 'folder', 'cover', 'movie'];
  static const List<String> _backdropNames = ['fanart', 'backdrop', 'background'];

  static int _now() => clock.now().millisecondsSinceEpoch;

  static String _mountSource(String mountId, String path) => 'mount:$mountId:$path';

  static final RegExp _animeFolder = RegExp(
    r'动漫|動漫|动画|動畫|番剧|番劇|国漫|國漫|日漫|美漫|卡通|anime|bangumi|cartoon',
    caseSensitive: false,
  );
  static final RegExp _varietyFolder = RegExp(r'综艺|綜藝|真人秀|脱口秀|脫口秀|variety|reality', caseSensitive: false);
  static final RegExp _documentaryFolder = RegExp(r'纪录|紀錄|documentar', caseSensitive: false);

  /// One video of [item], or null when it has none.
  Future<LibraryFileRow?> _videoOf(LibraryItemRow item) async {
    final leaves = await _leafIds(item);
    if (leaves.isEmpty) return null;
    return (_db.select(_db.libraryFiles)
          ..where((t) => t.itemId.isIn(leaves) & t.role.equals(LibraryFileRoles.video))
          ..limit(1))
        .getSingleOrNull();
  }

  /// The shelf the folders holding [item] name, if any: libraries are often
  /// laid out as `电视剧/综艺/...` or `电影/动画电影/...`. Only the folders
  /// above the title's own folder count, so a title named "动画..." does not
  /// put itself on the anime shelf.
  Future<String?> _folderCategory(LibraryItemRow item) async {
    final video = await _videoOf(item);
    if (video == null) return null;
    final folders = StoragePath.segments(StoragePath.parent(video.path));
    // Drop the title folder (and a season folder below it for shows).
    var keep = folders.length - 1;
    if (keep > 0 && _looksLikeSeasonFolder(folders.last)) keep--;
    final above = folders.take(keep < 0 ? 0 : keep).join('/');
    if (_animeFolder.hasMatch(above)) return LibraryTypes.anime;
    if (_varietyFolder.hasMatch(above)) return LibraryTypes.variety;
    if (_documentaryFolder.hasMatch(above)) return LibraryTypes.documentary;
    return null;
  }

  /// Whether the files of [item] look like anime: fansub-style names, or a
  /// folder that says so.
  Future<bool> _looksLikeAnime(LibraryItemRow item) async {
    final video = await _videoOf(item);
    if (video == null) return false;
    if (_animeFolder.hasMatch(StoragePath.parent(video.path))) return true;
    return video.parsed?.contains('"fansubStyle":true') ?? false;
  }

  /// Providers in the order to try them for [item]. Bangumi only knows
  /// anime, and would answer for a live-action title with its animated
  /// namesake, so it is asked only when the files look like anime. It goes
  /// first for series, where its episode lists are the better source; for
  /// films TMDB goes first, since an animation folder holds Pixar as much
  /// as Ghibli and TMDB knows both.
  Future<List<MetadataProvider>> _providersFor(LibraryItemRow item) async {
    final general = _metadataProviders.where((p) => p.source != 'bangumi').toList();
    if (!await _looksLikeAnime(item)) return general;
    final bangumi = _metadataProviders.where((p) => p.source == 'bangumi' && !_bangumiUnreachable).toList();
    return item.kind == LibraryKinds.show ? [...bangumi, ...general] : [...general, ...bangumi];
  }

  /// The shelf for [item] once [details] are known. The source decides when
  /// it is specific (TMDB's animation, reality and documentary genres;
  /// everything from Bangumi). When it only says "a movie" or "a show", the
  /// folders the user filed it under decide: variety shows are often tagged
  /// as plain drama, and the folder knows better.
  Future<String> _shelfFor(LibraryItemRow item, ScrapedTitle details) async {
    final fromSource = details.category;
    final generic = fromSource == null || fromSource == LibraryTypes.movie || fromSource == LibraryTypes.show;
    if (!generic) return fromSource;
    final fromFolder = await _folderCategory(item);
    if (fromFolder != null) return fromFolder;
    return item.kind == LibraryKinds.show ? LibraryTypes.show : LibraryTypes.movie;
  }

  // ─── Queue ─────────────────────────────────────────────────────────────

  /// Scrapes every movie and show that has not been looked up yet.
  Future<ScrapeSummary> scrapePending({
    Set<String>? mountIds,
    bool refreshMatched = false,
    bool retryMissingEpisodes = false,
    bool allowKindChange = true,
    int? refreshBeforeMs,
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
  }) async {
    final recoveredShows = await _recoverMatchedShowEpisodes(mountIds: mountIds);
    final items = _db.libraryItems;
    final files = _db.libraryFiles;
    final pending = items.metadataSource.isNull() & items.scrapedAt.isNull();

    JoinedSelectStatement<HasResultSet, dynamic> mountedTitlesQuery({required bool pendingOnly}) {
      final parents = _db.alias(items, pendingOnly ? 'scrape_parent_pending' : 'scrape_parent_all');
      return _db.selectOnly(files).join([innerJoin(parents, parents.id.equalsExp(files.itemId))])
        ..addColumns([
          coalesce([parents.showId, parents.id]),
        ])
        ..where(
          (mountIds == null ? const Constant(true) : files.mountId.isIn(mountIds)) &
              files.role.equals(LibraryFileRoles.video) &
              (pendingOnly ? files.matchState.equals(LibraryMatchStates.pending) : const Constant(true)),
        );
    }

    JoinedSelectStatement<HasResultSet, dynamic> missingEpisodeShowsQuery() {
      final eps = _db.alias(items, 'scrape_ep_missing');
      return _db.selectOnly(files).join([innerJoin(eps, eps.id.equalsExp(files.itemId))])
        ..addColumns([eps.showId])
        ..where(
          (mountIds == null ? const Constant(true) : files.mountId.isIn(mountIds)) &
              files.role.equals(LibraryFileRoles.video) &
              files.matchState.equals(LibraryMatchStates.matched) &
              eps.kind.equals(LibraryKinds.episode) &
              eps.showId.isNotNull() &
              eps.scrapedAt.isNull() &
              eps.locked.equals(false),
        );
    }

    final pendingMountedTitles = mountedTitlesQuery(pendingOnly: true);
    final allMountedTitles = refreshMatched ? mountedTitlesQuery(pendingOnly: false) : null;
    final missingEpisodeShows = retryMissingEpisodes ? missingEpisodeShowsQuery() : null;
    Expression<bool> hasMissingEpisodes(dynamic t) =>
        missingEpisodeShows == null ? const Constant(false) : (t.id.isInQuery(missingEpisodeShows) as Expression<bool>);
    final queue =
        await (_db.select(items)
              ..where((t) {
                final isTitle = t.kind.isIn([LibraryKinds.movie, LibraryKinds.show]);
                if (mountIds == null) {
                  if (!refreshMatched) {
                    return isTitle &
                        ((pending & t.locked.equals(false)) |
                            (t.metadataSource.isNotNull() &
                                (t.id.isInQuery(pendingMountedTitles) | hasMissingEpisodes(t))));
                  }
                  final refreshAge = refreshBeforeMs == null
                      ? const Constant(true)
                      : (t.scrapedAt.isNull() | t.scrapedAt.isSmallerThanValue(refreshBeforeMs));
                  return isTitle &
                      ((pending & t.locked.equals(false)) |
                          (t.metadataSource.isNotNull() &
                              (t.id.isInQuery(pendingMountedTitles) |
                                  hasMissingEpisodes(t) |
                                  (t.id.isInQuery(allMountedTitles!) & t.locked.equals(false) & refreshAge))));
                }
                if (!refreshMatched) {
                  return isTitle &
                      (t.id.isInQuery(pendingMountedTitles) | (t.metadataSource.isNotNull() & hasMissingEpisodes(t)));
                }
                if (refreshBeforeMs == null) {
                  return isTitle & t.id.isInQuery(allMountedTitles!) & t.locked.equals(false);
                }
                return isTitle &
                    (((t.locked.equals(false) | t.metadataSource.isNotNull()) &
                            (t.id.isInQuery(pendingMountedTitles) | hasMissingEpisodes(t))) |
                        (t.locked.equals(false) &
                            t.id.isInQuery(allMountedTitles!) &
                            (t.scrapedAt.isNull() | t.scrapedAt.isSmallerThanValue(refreshBeforeMs))));
              })
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();

    var matched = recoveredShows;
    var unmatched = 0;
    var merged = 0;
    var skipped = 0;
    for (final (index, item) in queue.indexed) {
      if (isCancelled?.call() ?? false) break;
      onProgress?.call(index, queue.length);
      try {
        final latest = await (_db.select(_db.libraryItems)..where((t) => t.id.equals(item.id))).getSingleOrNull();
        if (latest == null) {
          skipped++;
          continue;
        }
        if (!refreshMatched && item.metadataSource == null && (latest.locked || latest.metadataSource != null)) {
          skipped++;
          continue;
        }
        final shouldRefreshItem =
            refreshMatched &&
            !latest.locked &&
            (refreshBeforeMs == null || latest.scrapedAt == null || latest.scrapedAt! < refreshBeforeMs);
        if (refreshMatched && item.metadataSource == null && latest.metadataSource != null && !shouldRefreshItem) {
          skipped++;
          continue;
        }
        final outcome = latest.metadataSource != null
            ? await _refreshKnown(latest, refreshMatched: shouldRefreshItem)
            : await scrapeItem(latest.id, allowKindChange: allowKindChange);
        switch (outcome) {
          case ScrapeOutcome.matched:
            matched++;
          case ScrapeOutcome.merged:
            merged++;
          case ScrapeOutcome.unmatched:
            unmatched++;
          case ScrapeOutcome.skipped:
            skipped++;
        }
      } on ScrapeException catch (e) {
        appLogger.w('Scraping "${item.title}" failed: ${e.message}');
        // The item keeps its place in the queue; nothing was decided about it.
        return ScrapeSummary(
          matched: matched,
          unmatched: unmatched,
          merged: merged,
          skipped: skipped,
          stoppedBy: e.message,
          stoppedByMissingKey: e.isMissingKey,
        );
      }
    }
    onProgress?.call(queue.length, queue.length);
    return ScrapeSummary(matched: matched, unmatched: unmatched, merged: merged, skipped: skipped);
  }

  Future<ScrapeOutcome> _refreshKnown(LibraryItemRow item, {required bool refreshMatched}) async {
    final isShow = item.kind == LibraryKinds.show;
    if (item.metadataSource == 'nfo') {
      final candidatePendingFiles = isShow ? await _pendingVideoFileIds(item) : const <int>{};
      if (isShow) {
        await _fillEpisodesFromNfo(item, pendingOnly: !refreshMatched);
      }
      await _setFilesState(item, LibraryMatchStates.matched, locked: true);
      if (isShow && candidatePendingFiles.isNotEmpty) {
        await _markRemainingPendingFilesUnmatched(item, onlyFileIds: candidatePendingFiles);
      }
      return ScrapeOutcome.matched;
    }
    final server = _serverProvider;
    final target = _providerAndIdFor(item);
    final MetadataProvider? provider;
    final String? id;
    String? seasonProvider;
    if (server != null && target != null) {
      provider = server;
      id = target.id;
      seasonProvider = target.provider;
    } else {
      provider = _metadataProviders.where((p) => p.source == item.metadataSource).firstOrNull;
      id = provider?.source == 'tmdb' ? item.tmdbId : item.bangumiId;
    }
    if (provider == null || id == null) return ScrapeOutcome.skipped;
    if (provider.source == 'bangumi' && _bangumiUnreachable && _hasNonBangumiProvider) {
      return ScrapeOutcome.skipped;
    }
    var title = item.title;
    final candidatePendingFiles = isShow ? await _pendingVideoFileIds(item) : const <int>{};
    var filledEpisodes = 0;
    try {
      if (refreshMatched) {
        final details = provider is ServerMetadataProvider
            ? await provider.workFor(provider: seasonProvider!, kind: isShow ? 'show' : 'movie', id: id)
            : (isShow ? await provider.show(id) : await provider.movie(id));
        await _apply(item, details, folder: await _folderOf(item));
        title = details.title;
        if (provider is ServerMetadataProvider) {
          final updatedTarget = _seasonProviderAndIdForWork(details);
          if (updatedTarget != null) {
            seasonProvider = updatedTarget.provider;
          }
        }
      }
      if (isShow) {
        filledEpisodes = await _fillSeasons(
          item,
          provider,
          id,
          title,
          seasonProvider: seasonProvider,
          pendingOnly: !refreshMatched,
        );
        if (filledEpisodes > 0) {
          final latestType = (await (_db.select(
            _db.libraryItems,
          )..where((t) => t.id.equals(item.id))).getSingleOrNull())?.libraryType;
          if (latestType != null) await _repo.setLibraryType(item.id, latestType);
        }
      }
    } on ScrapeException catch (e) {
      if (_shouldFallbackFrom(provider)) {
        _bangumiUnreachable = true;
        appLogger.w('Bangumi refresh failed for "${item.title}", skipping: ${e.message}');
        return ScrapeOutcome.skipped;
      }
      rethrow;
    }
    final newlyMatchedFiles = await _setFilesState(item, LibraryMatchStates.matched);
    final markedUnmatched = isShow
        ? await _markRemainingPendingFilesUnmatched(item, onlyFileIds: candidatePendingFiles)
        : 0;
    if (!refreshMatched && filledEpisodes == 0 && newlyMatchedFiles == 0) {
      return markedUnmatched > 0 ? ScrapeOutcome.unmatched : ScrapeOutcome.skipped;
    }
    return ScrapeOutcome.matched;
  }

  /// Puts every title whose lookup found nothing back in the queue.
  Future<void> requeueUnmatched() async {
    await (_db.update(_db.libraryItems)..where((t) => t.metadataSource.isNull() & t.locked.equals(false))).write(
      const LibraryItemsCompanion(scrapedAt: Value(null)),
    );
    await (_db.update(_db.libraryFiles)..where(
          (t) =>
              t.role.equals(LibraryFileRoles.video) &
              t.matchState.equals(LibraryMatchStates.unmatched) &
              t.matchLocked.equals(false),
        ))
        .write(const LibraryFilesCompanion(matchState: Value(LibraryMatchStates.pending)));
  }

  // ─── One title ─────────────────────────────────────────────────────────

  /// Looks one movie or show up, applies what is found and files the title
  /// on its shelf. Exposed so a single title can be refreshed.
  Future<ScrapeOutcome> scrapeItem(int itemId, {bool allowKindChange = true}) async {
    var item = await (_db.select(_db.libraryItems)..where((t) => t.id.equals(itemId))).getSingleOrNull();
    if (item == null || item.locked) return ScrapeOutcome.unmatched;

    final nfoOutcome = await _tryScrapeFromNfo(item);
    if (nfoOutcome != null) return nfoOutcome;

    final server = _serverProvider;
    if (server != null) {
      return _matchWithOfficialMetadata(item, server, allowKindChange: allowKindChange);
    }

    // With nothing to ask, the title stays queued rather than being written
    // off as unmatched.
    final providers = await _providersFor(item);
    if (providers.isEmpty) return ScrapeOutcome.skipped;

    final guessedShow = item.kind == LibraryKinds.show;
    var match = await _findMatch(providers, item, isShow: guessedShow);
    if (match == null && await canChangeKind(item.id)) {
      if (!allowKindChange) return ScrapeOutcome.skipped;
      // Names alone can mistake a film for an episode and the reverse.
      match = await _findMatch(providers, item, isShow: !guessedShow);
      if (match != null) item = await _changeKind(item);
    }
    if (match == null) {
      await (_db.update(
        _db.libraryItems,
      )..where((t) => t.id.equals(itemId))).write(LibraryItemsCompanion(scrapedAt: Value(_now())));
      await _setFilesState(item, LibraryMatchStates.unmatched);
      return ScrapeOutcome.unmatched;
    }

    final (provider, candidate) = match;
    try {
      return await _applyMatchedCandidate(item, provider, candidate);
    } on ScrapeException catch (e) {
      if (!_shouldFallbackFrom(provider)) rethrow;
      _bangumiUnreachable = true;
      appLogger.w('Bangumi detail lookup failed for "${item.title}", falling back: ${e.message}');
      final fallbackProviders = providers.where((p) => p.source != 'bangumi').toList();
      final isShow = item.kind == LibraryKinds.show;
      var fallbackMatch = await _findMatch(fallbackProviders, item, isShow: isShow);
      if (fallbackMatch == null && await canChangeKind(item.id)) {
        if (!allowKindChange) {
          await (_db.update(_db.libraryItems)..where((t) => t.id.equals(itemId))).write(
            const LibraryItemsCompanion(metadataSource: Value(null), bangumiId: Value(null)),
          );
          await _repo.setLibraryType(item.id, LibraryTypes.pending);
          return ScrapeOutcome.skipped;
        }
        fallbackMatch = await _findMatch(fallbackProviders, item, isShow: !isShow);
        if (fallbackMatch != null) item = await _changeKind(item);
      }
      if (fallbackMatch == null) {
        await (_db.update(_db.libraryItems)..where((t) => t.id.equals(itemId))).write(
          LibraryItemsCompanion(
            metadataSource: const Value(null),
            bangumiId: const Value(null),
            scrapedAt: Value(_now()),
          ),
        );
        await _repo.setLibraryType(item.id, LibraryTypes.pending);
        await _setFilesState(item, LibraryMatchStates.unmatched);
        return ScrapeOutcome.unmatched;
      }
      return _applyMatchedCandidate(item, fallbackMatch.$1, fallbackMatch.$2);
    }
  }

  // Prefer explicit identifiers in the file or its nearest parent. Only the
  // identifier or the parsed title/year leaves this device.
  static final _taggedId = RegExp(
    r'(?:^|[\s({\[._-])(tmdb|tvdb|douban|bangumi|bgm|anilist)(?:id)?[-=: ]+(\d{1,12})(?!\d)|\b(tt\d{5,12})\b',
    caseSensitive: false,
  );

  Future<({String provider, String id})?> _localMatchId(LibraryItemRow item) async {
    final known = _providerAndIdFor(item);
    if (known != null) return known;
    final video = await _videoOf(item);
    for (final part in [if (video != null) ...StoragePath.segments(video.path).reversed, item.title]) {
      final tag = _taggedId.firstMatch(part);
      if (tag == null) continue;
      if (tag[3] != null) return (provider: 'imdb', id: tag[3]!.toLowerCase());
      final provider = tag[1]!.toLowerCase();
      return (provider: provider == 'bgm' ? 'bangumi' : provider, id: tag[2]!);
    }
    return null;
  }

  Future<ScrapeOutcome> _matchWithOfficialMetadata(
    LibraryItemRow item,
    ServerMetadataProvider server, {
    required bool allowKindChange,
  }) async {
    final explicit = await _localMatchId(item);
    final anime = await _looksLikeAnime(item);
    Future<ScrapedTitle?> lookup(String kind) async {
      if (explicit != null) {
        try {
          return await server.workFor(provider: explicit.provider, kind: kind, id: explicit.id);
        } on ServerMetadataException catch (error) {
          if (error.statusCode != 404) rethrow;
        }
      }
      final candidate = await _bestCandidate(server, item, isShow: kind == LibraryKinds.show, allowAnimeSources: anime);
      if (candidate == null) return null;
      return server.workFor(provider: candidate.source, kind: kind, id: candidate.id);
    }

    var details = await lookup(item.kind);
    if (details == null && await canChangeKind(item.id)) {
      if (!allowKindChange) return ScrapeOutcome.skipped;
      final otherKind = item.kind == LibraryKinds.movie ? LibraryKinds.show : LibraryKinds.movie;
      details = await lookup(otherKind);
      if (details != null) item = await _changeKind(item);
    }
    if (details == null) {
      await (_db.update(
        _db.libraryItems,
      )..where((t) => t.id.equals(item.id))).write(LibraryItemsCompanion(scrapedAt: Value(_now())));
      await _setFilesState(item, LibraryMatchStates.unmatched);
      return ScrapeOutcome.unmatched;
    }

    final target = await _existingWithIds(
      item,
      tmdbId: details.tmdbId,
      imdbId: details.imdbId,
      bangumiId: details.bangumiId,
      doubanId: details.doubanId,
    );
    if (target != null) return _mergeInto(item, target);

    final isShow = item.kind == LibraryKinds.show;
    final candidatePendingFiles = isShow ? await _pendingVideoFileIds(item) : const <int>{};
    await _apply(item, details, folder: await _folderOf(item));
    if (isShow) {
      final seasonTarget = _seasonProviderAndIdForWork(details);
      if (seasonTarget != null) {
        await _fillSeasons(item, server, seasonTarget.id, details.title, seasonProvider: seasonTarget.provider);
      }
    }
    await _setFilesState(item, LibraryMatchStates.matched);
    if (isShow) await _markRemainingPendingFilesUnmatched(item, onlyFileIds: candidatePendingFiles);
    return ScrapeOutcome.matched;
  }

  Future<ScrapeOutcome> _applyMatchedCandidate(
    LibraryItemRow item,
    MetadataProvider provider,
    ScrapedCandidate candidate,
  ) async {
    final isShow = item.kind == LibraryKinds.show;
    final target = await _existingWithIds(
      item,
      tmdbId: provider.source == 'tmdb' ? candidate.id : null,
      bangumiId: provider.source == 'bangumi' ? candidate.id : null,
    );
    if (target != null) return _mergeInto(item, target);

    final details = isShow ? await provider.show(candidate.id) : await provider.movie(candidate.id);
    final candidatePendingFiles = isShow ? await _pendingVideoFileIds(item) : const <int>{};
    await _apply(item, details, folder: await _folderOf(item));
    if (isShow) await _fillSeasons(item, provider, candidate.id, details.title);
    await _setFilesState(item, LibraryMatchStates.matched);
    if (isShow) await _markRemainingPendingFilesUnmatched(item, onlyFileIds: candidatePendingFiles);
    return ScrapeOutcome.matched;
  }

  Future<(MetadataProvider, ScrapedCandidate)?> _findMatch(
    List<MetadataProvider> providers,
    LibraryItemRow item, {
    required bool isShow,
  }) async {
    for (final provider in providers) {
      try {
        final candidate = await _bestCandidate(provider, item, isShow: isShow);
        if (candidate != null) return (provider, candidate);
      } on ScrapeException catch (e) {
        if (_shouldFallbackFrom(provider)) {
          _bangumiUnreachable = true;
          appLogger.w('Bangumi lookup failed for "${item.title}", falling back: ${e.message}');
          continue;
        }
        rethrow;
      }
    }
    return null;
  }

  // ─── Movie or show ─────────────────────────────────────────────────────

  /// Whether a title can be turned from a movie into a show or back. A show
  /// can only become a movie while it has a single episode: several episodes
  /// are not versions of one film.
  Future<bool> canChangeKind(int itemId) async {
    final item = await (_db.select(_db.libraryItems)..where((t) => t.id.equals(itemId))).getSingleOrNull();
    if (item == null) return false;
    if (item.kind == LibraryKinds.movie) return true;
    return item.kind == LibraryKinds.show && (await _repo.scannedEpisodes(itemId, withDetails: false)).length == 1;
  }

  /// Turns a movie into a show whose first episode holds its files, or a
  /// one-episode show into a movie. Returns the changed row.
  Future<LibraryItemRow> _changeKind(LibraryItemRow item) async {
    final items = _db.libraryItems;
    await _db.transaction(() async {
      if (item.kind == LibraryKinds.movie) {
        final now = _now();
        Future<int> child(String kind, String title, int parentId, {int? episode}) => _repo.insertItem(
          LibraryItemsCompanion.insert(
            kind: kind,
            libraryType: item.libraryType,
            title: title,
            sortTitle: LibraryRepository.sortTitleFor(title),
            parentId: Value(parentId),
            showId: Value(item.id),
            seasonNumber: const Value(1),
            episodeNumber: Value(episode),
            addedAt: now,
            updatedAt: now,
          ),
        );
        final season = await child(LibraryKinds.season, 'Season 1', item.id);
        final episode = await child(LibraryKinds.episode, 'Episode 1', season, episode: 1);
        await _moveFiles(item.id, episode);
        // Progress belongs to what is played: now the episode.
        await _repo.mergeUserState(item.id, episode);
        await _repo.updateItem(item.id, const LibraryItemsCompanion(kind: Value(LibraryKinds.show)));
      } else {
        for (final episode in await _repo.scannedEpisodes(item.id, withDetails: false)) {
          await _moveFiles(episode.item.id, item.id);
          await _repo.mergeUserState(episode.item.id, item.id);
        }
        await (_db.delete(items)..where((t) => t.showId.equals(item.id))).go();
        await _repo.updateItem(item.id, const LibraryItemsCompanion(kind: Value(LibraryKinds.movie)));
      }
    });
    return (_db.select(items)..where((t) => t.id.equals(item.id))).getSingle();
  }

  // ─── Manual matching ───────────────────────────────────────────────────

  /// Search results for the user to pick from when the automatic match was
  /// wrong or missing, from every source.
  Future<List<ScrapedCandidate>> searchCandidates({required String title, required bool asShow, int? year}) async {
    final server = _serverProvider;
    if (server != null) {
      return server.searchAll(kind: asShow ? 'show' : 'movie', title: title, year: year);
    }
    final results = <ScrapedCandidate>[];
    for (final provider in _metadataProviders) {
      if (provider.source == 'bangumi' && _bangumiUnreachable && _hasNonBangumiProvider) continue;
      try {
        results.addAll(
          asShow ? await provider.searchShow(title, year: year) : await provider.searchMovie(title, year: year),
        );
      } on ScrapeException catch (e) {
        if (_shouldFallbackFrom(provider)) {
          _bangumiUnreachable = true;
          appLogger.w('Bangumi candidate search failed for "$title", skipping: ${e.message}');
          continue;
        }
        rethrow;
      }
    }
    return results;
  }

  /// Applies the match the user chose and locks the title against rescans
  /// and automatic scraping. [asShow] says what the user searched for; the
  /// title is turned into that first when it was filed as the other kind.
  /// [libraryType] overrides the shelf the match's metadata calls for.
  Future<void> applyManualMatch(
    int itemId,
    ScrapedCandidate candidate, {
    required bool asShow,
    String? libraryType,
  }) async {
    await _repo.documents.anchor(itemId);
    final previous = (await _repo.getItem(itemId))?.item.workKey;
    final target = await _applyManualSelection(itemId, candidate, asShow, libraryType);
    if (previous != null && target != null) await _repo.documents.moveRestoredSources(previous, target);
  }

  Future<String?> _applyManualSelection(
    int itemId,
    ScrapedCandidate candidate,
    bool asShow,
    String? libraryType,
  ) async {
    var item = await (_db.select(_db.libraryItems)..where((t) => t.id.equals(itemId))).getSingle();
    if ((item.kind == LibraryKinds.show) != asShow && await canChangeKind(itemId)) item = await _changeKind(item);
    final isShow = item.kind == LibraryKinds.show;

    final server = _serverProvider;
    final MetadataProvider provider;
    final ScrapedTitle details;
    if (server != null) {
      provider = server;
      details = await server.workFor(provider: candidate.source, kind: isShow ? 'show' : 'movie', id: candidate.id);
    } else {
      provider = _metadataProviders.firstWhere((p) => p.source == candidate.source);
      details = isShow ? await provider.show(candidate.id) : await provider.movie(candidate.id);
    }

    final target = await _existingWithIds(
      item,
      tmdbId: details.tmdbId,
      imdbId: details.imdbId,
      bangumiId: details.bangumiId,
      doubanId: details.doubanId,
    );
    final seasonTarget = _seasonProviderAndIdForWork(details) ?? (provider: candidate.source, id: candidate.id);
    if (target != null) {
      await _mergeInto(item, target);
      await _apply(target, details, folder: await _folderOf(target), locked: true, libraryType: libraryType);
      final latestTarget = await (_db.select(_db.libraryItems)..where((t) => t.id.equals(target.id))).getSingle();
      if (isShow) {
        await _fillSeasons(
          latestTarget,
          provider,
          seasonTarget.id,
          details.title,
          seasonProvider: seasonTarget.provider,
        );
      }
      await _setFilesState(latestTarget, LibraryMatchStates.matched, locked: true);
      return latestTarget.workKey;
    }
    await _apply(item, details, folder: await _folderOf(item), locked: true, libraryType: libraryType);
    if (isShow) {
      await _fillSeasons(item, provider, seasonTarget.id, details.title, seasonProvider: seasonTarget.provider);
    }
    await _setFilesState(item, LibraryMatchStates.matched, locked: true);
    return (await (_db.select(_db.libraryItems)..where((r) => r.id.equals(item.id))).getSingleOrNull())?.workKey;
  }

  // ─── Matching ──────────────────────────────────────────────────────────

  Future<ScrapedCandidate?> _bestCandidate(
    MetadataProvider provider,
    LibraryItemRow item, {
    required bool isShow,
    bool allowAnimeSources = true,
  }) async {
    Future<List<ScrapedCandidate>> search(int? year) =>
        isShow ? provider.searchShow(item.title, year: year) : provider.searchMovie(item.title, year: year);

    var candidates = await search(item.year);
    // A wrong year in the file name should not hide the right title.
    if (candidates.isEmpty && item.year != null) candidates = await search(null);

    ScrapedCandidate? best;
    var bestScore = 0.0;
    for (final (rank, candidate) in candidates.indexed) {
      if (!allowAnimeSources && (candidate.source == 'bangumi' || candidate.source == 'anilist')) continue;
      // Providers already rank by relevance; break ties in their favour.
      final score = matchScore(item.title, item.year, candidate) - rank * 0.001;
      if (score > bestScore) {
        best = candidate;
        bestScore = score;
      }
    }
    return bestScore >= _acceptScore ? best : null;
  }

  /// How well [candidate] fits a title parsed from a file name, from 0 to
  /// about 1.15. Name similarity decides; the year confirms or vetoes.
  static double matchScore(String title, int? year, ScrapedCandidate candidate) {
    final wanted = _normalize(title);
    var similarity = 0.0;
    for (final name in [candidate.title, candidate.originalTitle]) {
      if (name == null) continue;
      final other = _normalize(name);
      if (other.isEmpty) continue;
      final score = other == wanted ? 1.0 : wanted.similarityTo(other);
      if (score > similarity) similarity = score;
    }
    if (year != null && candidate.year != null) {
      final gap = (year - candidate.year!).abs();
      // Release years drift by one between regions; more than that is a
      // different film with the same name.
      similarity += gap == 0 ? 0.15 : (gap == 1 ? 0.05 : -0.35);
    }
    return similarity;
  }

  static String _normalize(String text) =>
      text.toLowerCase().replaceAll(RegExp(r'''[\s\-_.:：,，!！?？'"“”‘’·•/\\()（）\[\]【】]+'''), '');

  Future<LibraryItemRow?> _existingWithIds(
    LibraryItemRow item, {
    String? tmdbId,
    String? imdbId,
    String? bangumiId,
    String? doubanId,
  }) async {
    LibraryItemRow? existing;
    if (tmdbId != null) {
      existing = await _repo.findByExternalId(kind: item.kind, tmdbId: tmdbId);
    }
    if (existing == null && imdbId != null) {
      existing = await _repo.findByExternalId(kind: item.kind, imdbId: imdbId);
    }
    if (existing == null && bangumiId != null) {
      existing = await _repo.findByExternalId(kind: item.kind, bangumiId: bangumiId);
    }
    if (existing == null && doubanId != null) {
      existing = await _repo.findByExternalId(kind: item.kind, doubanId: doubanId);
    }
    return existing == null || existing.id == item.id ? null : existing;
  }

  Future<ScrapeOutcome?> _tryScrapeFromNfo(LibraryItemRow item) async {
    final readText = _readText;
    if (readText == null) return null;

    if (item.kind == LibraryKinds.movie) {
      final video = await _videoOf(item);
      if (video == null) return null;
      final dir = StoragePath.parent(video.path);
      final nfos = await _filesIn(video.mountId, dir, LibraryFileRoles.nfo);
      if (nfos.isEmpty) return null;

      final videoBase = _baseName(StoragePath.name(video.path)).toLowerCase();
      LibraryFileRow? nfoFile = nfos
          .where((f) => _baseName(StoragePath.name(f.path)).toLowerCase() == videoBase)
          .firstOrNull;
      if (nfoFile == null) {
        final videosInFolder = (await _filesIn(video.mountId, dir, LibraryFileRoles.video)).length;
        final versions = (await _repo.scannedVersions(item.id)).length;
        if (videosInFolder == versions) {
          nfoFile = nfos.where((f) => StoragePath.name(f.path).toLowerCase() == 'movie.nfo').firstOrNull;
        }
      }
      if (nfoFile == null) return null;

      final raw = await readText(nfoFile.mountId, nfoFile.path);
      final details = raw == null ? null : NfoReader.readTitle(raw, expectedRoot: 'movie');
      if (details == null) return null;

      final target = await _existingWithIds(
        item,
        tmdbId: details.tmdbId,
        imdbId: details.imdbId,
        bangumiId: details.bangumiId,
      );
      if (target != null) {
        final outcome = await _mergeInto(item, target);
        await _repo.updateItem(target.id, const LibraryItemsCompanion(locked: Value(true)));
        await _setFilesState(target, LibraryMatchStates.matched, locked: true);
        return outcome;
      }

      await _apply(item, details, folder: await _folderOf(item), locked: true);
      await _setFilesState(item, LibraryMatchStates.matched, locked: true);
      return ScrapeOutcome.matched;
    }

    if (item.kind == LibraryKinds.show) {
      final folder = await _folderOf(item);
      if (folder == null) return null;
      final [mountId, directory] = folder.split('\u0000');
      final nfos = await _filesIn(mountId, directory, LibraryFileRoles.nfo);
      final nfoFile = nfos.where((f) => StoragePath.name(f.path).toLowerCase() == 'tvshow.nfo').firstOrNull;
      if (nfoFile == null) return null;

      final raw = await readText(nfoFile.mountId, nfoFile.path);
      final details = raw == null ? null : NfoReader.readTitle(raw, expectedRoot: 'tvshow');
      if (details == null) return null;

      final target = await _existingWithIds(
        item,
        tmdbId: details.tmdbId,
        imdbId: details.imdbId,
        bangumiId: details.bangumiId,
      );
      if (target != null) {
        final outcome = await _mergeInto(item, target);
        await _repo.updateItem(target.id, const LibraryItemsCompanion(locked: Value(true)));
        await _fillEpisodesFromNfo(target, pendingOnly: true);
        await _setFilesState(target, LibraryMatchStates.matched, locked: true);
        return outcome;
      }

      await _apply(item, details, folder: folder, locked: true);
      await _fillEpisodesFromNfo(item);
      await _setFilesState(item, LibraryMatchStates.matched, locked: true);
      return ScrapeOutcome.matched;
    }

    return null;
  }

  Future<void> _fillEpisodesFromNfo(LibraryItemRow show, {bool pendingOnly = false}) async {
    final readText = _readText;
    if (readText == null) return;
    for (final epView in await _repo.scannedEpisodes(show.id)) {
      if (pendingOnly && epView.item.scrapedAt != null) continue;
      final video = await _videoOf(epView.item);
      if (video == null) continue;
      final dir = StoragePath.parent(video.path);
      final nfos = await _filesIn(video.mountId, dir, LibraryFileRoles.nfo);
      if (nfos.isEmpty) continue;
      final videoBase = _baseName(StoragePath.name(video.path)).toLowerCase();
      final epNfo = nfos.where((f) => _baseName(StoragePath.name(f.path)).toLowerCase() == videoBase).firstOrNull;
      if (epNfo == null) continue;
      final raw = await readText(epNfo.mountId, epNfo.path);
      final epDetails = raw == null ? null : NfoReader.readEpisode(raw);
      if (epDetails != null) {
        await _repo.updateItem(epView.item.id, _episodeChanges(epView.item, epDetails, 'nfo'));
      }
    }
  }

  // ─── Applying ──────────────────────────────────────────────────────────

  Future<void> _apply(
    LibraryItemRow item,
    ScrapedTitle details, {
    String? folder,
    bool locked = false,
    String? libraryType,
  }) async {
    final art = folder == null ? const <String, String>{} : await _localArt(item, folder);
    // The parsed name stays searchable after the title is replaced.
    final aliases = <String>{
      if (item.title.toLowerCase() != details.title.toLowerCase()) item.title,
      ...?item.aliases?.split('\n').where((a) => a.trim().isNotEmpty),
      ...details.aliases,
    };
    final title = details.title.isEmpty ? item.title : details.title;
    final effectiveLibraryType = libraryType ?? await _shelfFor(item, details);
    final effectiveWorkKey = DeterministicKeys.workKeyForMatchedItem(
      kind: item.kind,
      tmdbId: details.tmdbId,
      bangumiId: details.bangumiId,
      doubanId: details.doubanId,
      imdbId: details.imdbId,
      tvdbId: details.tvdbId,
      metadataSource: details.source,
      libraryType: effectiveLibraryType,
      sortTitle: LibraryRepository.sortTitleFor(title),
      year: details.year ?? item.year,
    );
    final dynamicArt = _usesDynamicArtwork(effectiveWorkKey ?? item.workKey);
    await _repo.updateItem(
      item.id,
      LibraryItemsCompanion(
        title: Value(title),
        sortTitle: Value(LibraryRepository.sortTitleFor(title)),
        originalTitle: Value(details.originalTitle),
        aliases: Value(aliases.isEmpty ? null : aliases.join('\n')),
        year: Value(details.year ?? item.year),
        releaseDate: Value(details.releaseDate),
        summary: Value(details.summary),
        tagline: Value(details.tagline),
        contentRating: Value(details.contentRating),
        studio: Value(details.studio),
        rating: Value(details.rating),
        runtimeMs: Value(details.runtimeMs),
        totalEpisodes: Value(details.totalEpisodes),
        // Art beside the media is the user's own choice and wins.
        // Remote URLs for public work_keys are resolved dynamically instead of stored.
        posterSource: Value(dynamicArt ? art['poster'] : (art['poster'] ?? details.posterSource)),
        backdropSource: Value(dynamicArt ? art['backdrop'] : (art['backdrop'] ?? details.backdropSource)),
        logoSource: dynamicArt ? const Value(null) : Value(details.logoSource),
        tmdbId: Value(details.tmdbId),
        imdbId: Value(details.imdbId),
        tvdbId: Value(details.tvdbId),
        bangumiId: Value(details.bangumiId),
        doubanId: Value(details.doubanId),
        metadataSource: Value(details.source),
        locked: locked ? const Value(true) : const Value.absent(),
        scrapedAt: Value(_now()),
      ),
    );
    await _repo.setGenres(item.id, details.genres);
    await _repo.setCredits(item.id, [
      for (final credit in details.credits)
        (
          name: credit.name,
          job: credit.job,
          character: credit.character,
          tmdbId: credit.tmdbId,
          photoSource: credit.photoUrl,
        ),
    ]);
    await _repo.setLibraryType(item.id, effectiveLibraryType);
    if (details.collectionTitle case final String collectionTitle when item.kind == LibraryKinds.movie) {
      await _addToCollection(item.id, collectionTitle, details.collectionId);
    }
  }

  Future<void> _addToCollection(int itemId, String title, String? tmdbId) async {
    final lists = _db.libraryLists;
    final existing =
        await (_db.select(lists)
              ..where(
                (t) =>
                    t.kind.equals(LibraryListKinds.collection) &
                    (tmdbId != null ? t.tmdbId.equals(tmdbId) : t.title.equals(title)),
              )
              ..limit(1))
            .getSingleOrNull();
    final listId =
        existing?.id ?? await _repo.createList(kind: LibraryListKinds.collection, title: title, tmdbId: tmdbId);
    await _repo.addToList(listId, itemId);
  }

  /// Season and episode details for every season the library has files for.
  Future<int> _fillSeasons(
    LibraryItemRow show,
    MetadataProvider provider,
    String showId,
    String showTitle, {
    String? seasonProvider,
    bool pendingOnly = false,
    bool missingSummaryOnly = false,
    bool preserveUpdatedAt = false,
    int? onlySeasonId,
  }) async {
    var applied = 0;
    final seasons = onlySeasonId == null ? await _repo.scannedChildren(show.id) : [?await _repo.getItem(onlySeasonId)];
    for (final seasonView in seasons) {
      final seasonRow = seasonView.item;
      final number = seasonRow.seasonNumber;
      if (number == null) continue;
      final episodes = onlySeasonId == null
          ? await _repo.scannedChildren(seasonRow.id, withDetails: missingSummaryOnly)
          : await _repo.children(seasonRow.id);
      if (pendingOnly && episodes.every((episode) => episode.item.scrapedAt != null)) continue;
      if (missingSummaryOnly &&
          episodes.every(
            (episode) =>
                episode.item.summary != null &&
                episode.item.summary!.isNotEmpty &&
                episode.item.metadataSource != null &&
                episode.item.title != 'Episode ${episode.item.episodeNumber}',
          )) {
        continue;
      }

      var season = provider is ServerMetadataProvider
          ? await provider.seasonFor(provider: seasonProvider ?? 'tmdb', id: showId, season: number)
          : await provider.season(showId, number);
      if (season == null && provider.source == 'bangumi' && number > 1) {
        // Bangumi files each season as its own subject.
        final sequel = (await provider.searchShow('$showTitle 第$number季')).firstOrNull;
        if (sequel != null) season = await provider.season(sequel.id, 1);
      }
      if (season == null) continue;

      final appliedSource = seasonProvider ?? provider.source;
      final skipRemoteArtwork = _usesDynamicArtwork(show.workKey);
      await _applySeasonMetadata(
        seasonRow: seasonRow,
        episodes: episodes,
        season: season,
        source: appliedSource,
        seasonNumber: number,
        pendingOnly: pendingOnly,
        missingSummaryOnly: missingSummaryOnly,
        preserveUpdatedAt: preserveUpdatedAt,
        skipRemoteArtwork: skipRemoteArtwork,
      );
      applied++;
    }
    return applied;
  }

  Future<bool> _applySeasonMetadata({
    required LibraryItemRow seasonRow,
    required List<LibraryItemView> episodes,
    required ScrapedSeason season,
    required String source,
    required int seasonNumber,
    bool pendingOnly = false,
    bool missingSummaryOnly = false,
    bool preserveUpdatedAt = false,
    bool skipRemoteArtwork = false,
  }) async {
    var applied = false;
    final seasonTotal = (season.totalEpisodes ?? 0) > 0
        ? season.totalEpisodes
        : (season.episodes.isNotEmpty ? season.episodes.length : null);
    final keepSeasonPoster =
        skipRemoteArtwork ||
        (seasonRow.posterSource != null && (missingSummaryOnly || seasonRow.posterSource!.startsWith('mount:')));

    await _repo.updateItem(
      seasonRow.id,
      LibraryItemsCompanion(
        title: (season.title == null || (missingSummaryOnly && seasonRow.title != 'Season $seasonNumber'))
            ? const Value.absent()
            : Value(season.title!),
        summary: (seasonRow.summary != null && seasonRow.summary!.isNotEmpty && missingSummaryOnly)
            ? const Value.absent()
            : Value(season.summary),
        totalEpisodes:
            (missingSummaryOnly &&
                seasonRow.totalEpisodes != null &&
                (seasonTotal == null || seasonTotal <= seasonRow.totalEpisodes!))
            ? const Value.absent()
            : Value(seasonTotal),
        posterSource: keepSeasonPoster ? const Value.absent() : Value(season.posterSource),
        metadataSource: (missingSummaryOnly && seasonRow.metadataSource != null) ? const Value.absent() : Value(source),
        scrapedAt: missingSummaryOnly ? const Value.absent() : Value(_now()),
        updatedAt: preserveUpdatedAt ? Value(seasonRow.updatedAt) : const Value.absent(),
      ),
      preserveUpdatedAt: preserveUpdatedAt,
    );
    applied = true;

    final byNumber = {for (final episode in season.episodes) episode.number: episode};
    final updates = <int, LibraryItemsCompanion>{};
    for (final episodeView in episodes) {
      if (episodeView.item.locked || episodeView.item.metadataSource == 'nfo') continue;
      if (pendingOnly && episodeView.item.scrapedAt != null) continue;
      if (missingSummaryOnly && !episodeView.needsPublicEpisodeDetails) continue;
      final scraped = byNumber[episodeView.item.episodeNumber];
      if (scraped == null) continue;
      updates[episodeView.item.id] = _episodeChanges(
        episodeView.item,
        scraped,
        source,
        missingSummaryOnly: missingSummaryOnly,
        preserveUpdatedAt: preserveUpdatedAt,
        skipRemoteArtwork: skipRemoteArtwork,
      );
    }
    if (await _repo.updateSeasonEpisodes(seasonRow.id, updates) > 0) {
      applied = true;
    }
    return applied;
  }

  LibraryItemsCompanion _episodeChanges(
    LibraryItemRow episode,
    ScrapedEpisode scraped,
    String source, {
    bool missingSummaryOnly = false,
    bool preserveUpdatedAt = false,
    bool skipRemoteArtwork = false,
  }) {
    final hasGenericTitle = episode.title.isEmpty || episode.title == 'Episode ${episode.episodeNumber}';
    final keepExistingTitle = missingSummaryOnly && !hasGenericTitle && episode.metadataSource != null;
    final keepPoster =
        skipRemoteArtwork ||
        (missingSummaryOnly && episode.posterSource != null) ||
        (episode.posterSource?.startsWith('mount:') == true);
    return LibraryItemsCompanion(
      title: (scraped.title == null || keepExistingTitle) ? const Value.absent() : Value(scraped.title!),
      sortTitle: (scraped.title == null || keepExistingTitle)
          ? const Value.absent()
          : Value(LibraryRepository.sortTitleFor(scraped.title!)),
      summary:
          (scraped.summary == null || (missingSummaryOnly && episode.summary != null && episode.summary!.isNotEmpty))
          ? const Value.absent()
          : Value(scraped.summary),
      releaseDate: (missingSummaryOnly && episode.releaseDate != null) ? const Value.absent() : Value(scraped.airDate),
      runtimeMs: (missingSummaryOnly && episode.runtimeMs != null) ? const Value.absent() : Value(scraped.runtimeMs),
      rating: (missingSummaryOnly && episode.rating != null) ? const Value.absent() : Value(scraped.rating),
      posterSource: keepPoster ? const Value.absent() : Value(scraped.stillSource),
      metadataSource: (missingSummaryOnly && episode.metadataSource != null) ? const Value.absent() : Value(source),
      scrapedAt: missingSummaryOnly ? const Value.absent() : Value(_now()),
      updatedAt: preserveUpdatedAt ? Value(episode.updatedAt) : const Value.absent(),
    );
  }

  Future<bool> hydrateRestoredPosters(List<LibraryItemRow> roots) async {
    final server = _serverProvider;
    if (server == null) return false;
    final works = [
      for (final row in roots)
        if (_providerAndIdFor(row) case final target?)
          (provider: target.provider, kind: row.kind, id: target.id, lang: null),
    ];
    if (works.isEmpty) return false;
    final batch = await server.fetchBatch(works: works);
    var changed = false;
    for (final row in roots) {
      final details = batch.works[row.workKey];
      if (details == null) continue;
      await _repo.documents.anchor(row.id);
      final title = details.title.isEmpty ? row.title : details.title;
      // A manual re-match or a detail hydration may have completed during the fetch.
      final written =
          await (_db.update(_db.libraryItems)..where(
                (item) => item.id.equals(row.id) & item.title.equals(row.workKey!) & item.workKey.equals(row.workKey!),
              ))
              .write(
                LibraryItemsCompanion(
                  title: Value(title),
                  sortTitle: Value(LibraryRepository.sortTitleFor(title)),
                  originalTitle: details.originalTitle != null ? Value(details.originalTitle) : const Value.absent(),
                  year: details.year != null ? Value(details.year) : const Value.absent(),
                  releaseDate: details.releaseDate != null ? Value(details.releaseDate) : const Value.absent(),
                  summary: details.summary != null ? Value(details.summary) : const Value.absent(),
                  tagline: details.tagline != null ? Value(details.tagline) : const Value.absent(),
                  contentRating: details.contentRating != null ? Value(details.contentRating) : const Value.absent(),
                  studio: details.studio != null ? Value(details.studio) : const Value.absent(),
                  rating: details.rating != null ? Value(details.rating) : const Value.absent(),
                  runtimeMs: details.runtimeMs != null ? Value(details.runtimeMs) : const Value.absent(),
                  totalEpisodes: details.totalEpisodes != null ? Value(details.totalEpisodes) : const Value.absent(),
                  posterSource: _usesDynamicArtwork(row.workKey) ? const Value.absent() : Value(details.posterSource),
                  metadataSource: Value(details.source),
                  scrapedAt: Value(_now()),
                ),
              );
      changed |= written > 0;
    }
    return changed;
  }

  /// Lazily fills lightweight work text and current-season episode titles/summaries
  /// for items surfaced in Hero / Continue Watching via one deduplicated batch request.
  Future<bool> hydrateContinueWatchingDetails(List<LibraryItemView> views, {Set<String>? attemptedKeys}) async {
    final server = _serverProvider;
    if (server == null || views.isEmpty) return false;

    final works = <({String provider, String kind, String id, String? lang})>[];
    final workTargets = <String, LibraryItemRow>{};
    final seasons = <({String provider, String id, int season, String? lang})>[];
    final seasonTargets =
        <String, (LibraryItemRow show, LibraryItemRow season, List<LibraryItemView> episodes, String source)>{};

    for (final view in views) {
      final initial = view.item;
      final rootId = (initial.kind == LibraryKinds.season || initial.kind == LibraryKinds.episode)
          ? (initial.showId ?? initial.parentId ?? initial.id)
          : initial.id;
      final root = (await _repo.getItem(rootId))?.item;
      if (root == null || root.metadataSource == 'nfo') continue;
      if (root.id >= 0 &&
          root.locked &&
          await _db
                  .customSelect(
                    'SELECT 1 FROM cloud_catalog_items WHERE item_id=?',
                    variables: [Variable.withInt(root.id)],
                  )
                  .getSingleOrNull() ==
              null) {
        continue;
      }

      final target = _providerAndIdFor(root);
      if (target == null) continue;

      final workKey = '${target.provider}:${root.kind}:${target.id}';
      final needsRootText =
          root.title == root.workKey ||
          root.summary == null ||
          root.summary!.isEmpty ||
          root.rating == null ||
          (root.kind == LibraryKinds.show && root.totalEpisodes == null);
      if (needsRootText &&
          !workTargets.containsKey(workKey) &&
          works.length < ServerMetadataProvider.maxBatchItems &&
          (attemptedKeys == null || attemptedKeys.add('work:$workKey'))) {
        workTargets[workKey] = root;
        works.add((provider: target.provider, kind: root.kind, id: target.id, lang: null));
      }

      if (initial.kind == LibraryKinds.episode && view.needsPublicEpisodeDetails && initial.parentId != null) {
        final seasonRow = (await _repo.getItem(initial.parentId!))?.item;
        final seasonNum = seasonRow?.seasonNumber;
        if (seasonRow == null || seasonNum == null) continue;
        if (target.provider == 'bangumi' && seasonNum != 1) continue;
        final seasonKey = '${target.provider}:${target.id}:$seasonNum';
        if (!seasonTargets.containsKey(seasonKey) &&
            seasons.length < ServerMetadataProvider.maxBatchItems &&
            (attemptedKeys == null || attemptedKeys.add('season:$seasonKey'))) {
          final episodes = await _repo.children(seasonRow.id);
          if (episodes.any((ep) => ep.needsPublicEpisodeDetails)) {
            seasonTargets[seasonKey] = (root, seasonRow, episodes, target.provider);
            seasons.add((provider: target.provider, id: target.id, season: seasonNum, lang: null));
          }
        }
      }
    }

    if (works.isEmpty && seasons.isEmpty) return false;

    final batch = await server.fetchBatch(works: works, seasons: seasons);
    var hydrated = false;

    for (final entry in workTargets.entries) {
      final details = batch.works[entry.key];
      if (details == null) continue;
      final root = entry.value;
      await _repo.documents.anchor(root.id);
      if (await _applyHydratedWork(root, details, needsCredits: false)) {
        hydrated = true;
      }
    }

    for (final entry in seasonTargets.entries) {
      final season = batch.seasons[entry.key];
      if (season == null) continue;
      final (root, seasonRow, episodes, provider) = entry.value;
      await _repo.documents.anchor(seasonRow.id);
      if (await _applySeasonMetadata(
        seasonRow: seasonRow,
        episodes: episodes,
        season: season,
        source: provider,
        seasonNumber: seasonRow.seasonNumber!,
        missingSummaryOnly: true,
        preserveUpdatedAt: true,
        skipRemoteArtwork: _usesDynamicArtwork(root.workKey),
      )) {
        hydrated = true;
      }
    }

    return hydrated;
  }

  /// Lazily fills heavy detail fields (`summary`, `tagline`, `credits`,
  /// artwork paths, and episode metadata) by external ID (`tmdbId` / `bangumiId` / `doubanId`).
  Future<bool> hydrateWorkDetailsById(int itemId) async {
    final initial = (await _repo.getItem(itemId))?.item;
    if (initial == null) return false;
    final rootId = (initial.kind == LibraryKinds.season || initial.kind == LibraryKinds.episode)
        ? (initial.showId ?? initial.parentId ?? initial.id)
        : initial.id;
    final root = rootId == initial.id ? initial : (await _repo.getItem(rootId))?.item;
    if (root == null || root.metadataSource == 'nfo') return false;
    if (root.locked &&
        await _db
                .customSelect(
                  'SELECT 1 FROM cloud_catalog_items WHERE item_id=?',
                  variables: [Variable.withInt(root.id)],
                )
                .getSingleOrNull() ==
            null) {
      return false;
    }

    final needsSummary = root.summary == null || root.summary!.isEmpty;
    final needsCredits = (await _repo.creditsOf(root.id)).isEmpty;
    final needsTotalEpisodes = root.kind == LibraryKinds.show && root.totalEpisodes == null;
    final dynamicArt = _usesDynamicArtwork(root.workKey);
    final needsWorkMeta =
        needsSummary ||
        needsCredits ||
        needsTotalEpisodes ||
        (!dynamicArt &&
            (root.backdropSource == null ||
                root.backdropSource!.isEmpty ||
                root.logoSource == null ||
                root.logoSource!.isEmpty));
    final seasonId = initial.kind == LibraryKinds.season
        ? initial.id
        : initial.kind == LibraryKinds.episode
        ? initial.parentId
        : null;
    final episodes = seasonId == null ? const <LibraryItemView>[] : await _repo.children(seasonId);
    final needsEpisodes = episodes.any((episode) => episode.needsPublicEpisodeDetails);
    if (!needsWorkMeta && !needsEpisodes) return false;

    final target = _providerAndIdFor(root);
    if (target == null) return false;

    var hydrated = false;
    final server = _serverProvider;
    if (server != null) {
      try {
        final seasonsToFetch = <({String provider, String id, int season, String? lang})>[];
        final seasonRowsByNum = <int, (LibraryItemRow, List<LibraryItemView>)>{};
        if (needsEpisodes && seasonId != null) {
          final selected = initial.id == seasonId ? initial : (await _repo.getItem(seasonId))?.item;
          final num = selected?.seasonNumber;
          if (selected != null && num != null && (target.provider != 'bangumi' || num == 1)) {
            seasonRowsByNum[num] = (selected, episodes);
            seasonsToFetch.add((provider: target.provider, id: target.id, season: num, lang: null));
          }
        }

        final batch = await server.fetchBatch(
          works: needsWorkMeta ? [(provider: target.provider, kind: root.kind, id: target.id, lang: null)] : const [],
          seasons: seasonsToFetch,
        );

        final workKey = '${target.provider}:${root.kind}:${target.id}';
        final details = batch.works[workKey];
        if (details != null) {
          if (await _applyHydratedWork(root, details, needsCredits: needsCredits)) {
            hydrated = true;
          }
        }

        for (final entry in seasonRowsByNum.entries) {
          final season = batch.seasons['${target.provider}:${target.id}:${entry.key}'];
          if (season == null) continue;
          final (seasonRow, eps) = entry.value;
          if (await _applySeasonMetadata(
            seasonRow: seasonRow,
            episodes: eps,
            season: season,
            source: target.provider,
            seasonNumber: entry.key,
            missingSummaryOnly: true,
            preserveUpdatedAt: true,
            skipRemoteArtwork: dynamicArt,
          )) {
            hydrated = true;
          }
        }
      } catch (e) {
        appLogger.d('Lazy batch hydration skipped for "${root.title}": $e');
      }
      return hydrated;
    }

    final provider = _metadataProviders.where((p) => p.source == target.provider).firstOrNull;
    if (provider == null) return false;

    try {
      if (needsWorkMeta) {
        final details = root.kind == LibraryKinds.movie
            ? await provider.movie(target.id)
            : await provider.show(target.id);
        if (await _applyHydratedWork(root, details, needsCredits: needsCredits)) {
          hydrated = true;
        }
      }
      if (needsEpisodes) {
        final epApplied = await _fillSeasons(
          root,
          provider,
          target.id,
          root.title,
          missingSummaryOnly: true,
          preserveUpdatedAt: true,
          onlySeasonId: seasonId,
        );
        if (epApplied > 0) hydrated = true;
      }
    } catch (e) {
      appLogger.d('Lazy detail hydration skipped for "${root.title}": $e');
    }
    return hydrated;
  }

  Future<bool> _applyHydratedWork(LibraryItemRow root, ScrapedTitle details, {required bool needsCredits}) async {
    var hydrated = false;
    final nextTitle = root.title == root.workKey ? details.title : null;
    final nextSummary = (root.summary == null || root.summary!.isEmpty) ? details.summary : null;
    final nextTagline = (root.tagline == null || root.tagline!.isEmpty) ? details.tagline : null;
    final nextOrigTitle = (root.originalTitle == null || root.originalTitle!.isEmpty) ? details.originalTitle : null;
    final nextAliases = (root.aliases == null || root.aliases!.isEmpty) && details.aliases.isNotEmpty
        ? details.aliases.join('\n')
        : null;
    final nextReleaseDate = (root.releaseDate == null || root.releaseDate!.isEmpty) ? details.releaseDate : null;
    final nextContentRating = (root.contentRating == null || root.contentRating!.isEmpty)
        ? details.contentRating
        : null;
    final nextStudio = (root.studio == null || root.studio!.isEmpty) ? details.studio : null;
    final nextRating = root.rating == null ? details.rating : null;
    final nextRuntimeMs = root.runtimeMs == null ? details.runtimeMs : null;
    final nextTotalEpisodes =
        (details.totalEpisodes ?? 0) > 0 && (root.totalEpisodes == null || details.totalEpisodes! > root.totalEpisodes!)
        ? details.totalEpisodes
        : null;
    final skipRemoteArtwork = _usesDynamicArtwork(root.workKey);
    final nextPoster = (!skipRemoteArtwork && (root.posterSource == null || root.posterSource!.isEmpty))
        ? details.posterSource
        : null;
    final nextBackdrop = (!skipRemoteArtwork && (root.backdropSource == null || root.backdropSource!.isEmpty))
        ? details.backdropSource
        : null;
    final nextLogo = (!skipRemoteArtwork && (root.logoSource == null || root.logoSource!.isEmpty))
        ? details.logoSource
        : null;
    final nextImdb = (root.imdbId == null || root.imdbId!.isEmpty) ? details.imdbId : null;
    final nextTvdb = (root.tvdbId == null || root.tvdbId!.isEmpty) ? details.tvdbId : null;
    final nextSource = (root.metadataSource == null || root.metadataSource!.isEmpty) ? details.source : null;

    if (nextTitle != null ||
        nextSummary != null ||
        nextTagline != null ||
        nextOrigTitle != null ||
        nextAliases != null ||
        nextReleaseDate != null ||
        nextContentRating != null ||
        nextStudio != null ||
        nextRating != null ||
        nextRuntimeMs != null ||
        nextTotalEpisodes != null ||
        nextPoster != null ||
        nextBackdrop != null ||
        nextLogo != null ||
        nextImdb != null ||
        nextTvdb != null ||
        nextSource != null) {
      await _repo.updateItem(
        root.id,
        LibraryItemsCompanion(
          title: nextTitle == null ? const Value.absent() : Value(nextTitle),
          sortTitle: nextTitle == null ? const Value.absent() : Value(nextTitle.toLowerCase()),
          summary: nextSummary != null ? Value(nextSummary) : const Value.absent(),
          tagline: nextTagline != null ? Value(nextTagline) : const Value.absent(),
          originalTitle: nextOrigTitle != null ? Value(nextOrigTitle) : const Value.absent(),
          aliases: nextAliases != null ? Value(nextAliases) : const Value.absent(),
          releaseDate: nextReleaseDate != null ? Value(nextReleaseDate) : const Value.absent(),
          contentRating: nextContentRating != null ? Value(nextContentRating) : const Value.absent(),
          studio: nextStudio != null ? Value(nextStudio) : const Value.absent(),
          rating: nextRating != null ? Value(nextRating) : const Value.absent(),
          runtimeMs: nextRuntimeMs != null ? Value(nextRuntimeMs) : const Value.absent(),
          totalEpisodes: nextTotalEpisodes != null ? Value(nextTotalEpisodes) : const Value.absent(),
          posterSource: nextPoster != null ? Value(nextPoster) : const Value.absent(),
          backdropSource: nextBackdrop != null ? Value(nextBackdrop) : const Value.absent(),
          logoSource: nextLogo != null ? Value(nextLogo) : const Value.absent(),
          imdbId: nextImdb != null ? Value(nextImdb) : const Value.absent(),
          tvdbId: nextTvdb != null ? Value(nextTvdb) : const Value.absent(),
          metadataSource: nextSource != null ? Value(nextSource) : const Value.absent(),
          scrapedAt: Value(_now()),
          updatedAt: Value(root.updatedAt),
        ),
        preserveUpdatedAt: true,
      );
      hydrated = true;
    }
    if (needsCredits && details.credits.isNotEmpty) {
      await _repo.setCredits(root.id, [
        for (final credit in details.credits)
          (
            name: credit.name,
            job: credit.job,
            character: credit.character,
            tmdbId: credit.tmdbId,
            photoSource: credit.photoUrl,
          ),
      ]);
      hydrated = true;
    }
    return hydrated;
  }

  // ─── Files beside the media ────────────────────────────────────────────

  /// The folder that represents a title on disk: a movie's own folder, or
  /// the show folder above its season folders. Null when the title has no
  /// files, or when a movie shares its folder with other titles.
  Future<String?> _folderOf(LibraryItemRow item) async {
    final files = _db.libraryFiles;
    if (item.kind == LibraryKinds.movie) {
      final video =
          await (_db.select(files)
                ..where((t) => t.itemId.equals(item.id) & t.role.equals(LibraryFileRoles.video))
                ..limit(1))
              .getSingleOrNull();
      return video == null ? null : '${video.mountId}\u0000${StoragePath.parent(video.path)}';
    }
    final items = _db.libraryItems;
    final video =
        await (_db.select(files).join([innerJoin(items, items.id.equalsExp(files.itemId))])
              ..where(items.showId.equals(item.id) & files.role.equals(LibraryFileRoles.video))
              ..limit(1))
            .map((row) => row.readTable(files))
            .getSingleOrNull();
    if (video == null) return null;
    // Walk up to the folder holding tvshow.nfo, at most two levels: the
    // episode may sit in the show folder or in a season folder inside it.
    var directory = StoragePath.parent(video.path);
    for (var level = 0; level < 2; level++) {
      if (await _hasFile(video.mountId, StoragePath.join(directory, 'tvshow.nfo'))) break;
      final parent = StoragePath.parent(directory);
      if (level == 0 && parent != StoragePath.root && _looksLikeSeasonFolder(StoragePath.name(directory))) {
        directory = parent;
      } else {
        break;
      }
    }
    return '${video.mountId}\u0000$directory';
  }

  static bool _looksLikeSeasonFolder(String name) => RegExp(
    r'^\s*(season|series|s)[\s._-]*\d+\s*$|^\s*第.+季\s*$|^\s*specials?\s*$',
    caseSensitive: false,
  ).hasMatch(name);

  Future<bool> _hasFile(String mountId, String path) async {
    final files = _db.libraryFiles;
    final row =
        await (_db.select(files)
              ..where((t) => t.mountId.equals(mountId) & t.path.equals(path))
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  Future<List<LibraryFileRow>> _filesIn(String mountId, String directory, String role) async {
    final files = _db.libraryFiles;
    final prefix = directory == StoragePath.root ? '/' : '$directory/';
    final rows = await (_db.select(files)..where((t) => t.mountId.equals(mountId) & t.role.equals(role))).get();
    return rows.where((f) => f.path.startsWith(prefix) && !f.path.substring(prefix.length).contains('/')).toList();
  }

  static String _baseName(String fileName) {
    final dot = fileName.lastIndexOf('.');
    return dot <= 0 ? fileName : fileName.substring(0, dot);
  }

  /// Poster and backdrop images lying next to the media, as `mount:` sources.
  Future<Map<String, String>> _localArt(LibraryItemRow item, String folder) async {
    final [mountId, directory] = folder.split('\u0000');
    final images = await _filesIn(mountId, directory, LibraryFileRoles.artwork);
    if (images.isEmpty) return const {};

    // A movie sharing its folder with others only owns art named after it.
    final videoBases = item.kind == LibraryKinds.movie
        ? [
            for (final video in await _repo.scannedVersions(item.id))
              _baseName(StoragePath.name(video.path)).toLowerCase(),
          ]
        : const <String>[];
    final videosInFolder = (await _filesIn(mountId, directory, LibraryFileRoles.video)).length;
    final ownsFolder = item.kind == LibraryKinds.show || videosInFolder == videoBases.length;

    String? find(List<String> names) {
      for (final image in images) {
        final base = _baseName(StoragePath.name(image.path)).toLowerCase();
        final suffixed = videoBases.any((video) => names.any((n) => base == '$video-$n'));
        if (suffixed || (ownsFolder && names.contains(base))) return _mountSource(mountId, image.path);
      }
      return null;
    }

    return {'poster': ?find(_posterNames), 'backdrop': ?find(_backdropNames)};
  }

  // ─── Files and merging ─────────────────────────────────────────────────

  Future<int> _recoverMatchedShowEpisodes({Set<String>? mountIds}) async {
    if (mountIds != null && mountIds.isEmpty) return 0;
    final items = _db.libraryItems;
    final files = _db.libraryFiles;
    final eps = _db.alias(items, 'recover_ep');
    final shows = _db.alias(items, 'recover_show');
    final rows =
        await (_db.selectOnly(files).join([
                innerJoin(eps, eps.id.equalsExp(files.itemId)),
                innerJoin(shows, shows.id.equalsExp(eps.showId)),
              ])
              ..addColumns([files.id, shows.id, shows.workKey, eps.seasonNumber, eps.episodeNumber])
              ..where(
                (mountIds == null ? const Constant(true) : files.mountId.isIn(mountIds)) &
                    files.role.equals(LibraryFileRoles.video) &
                    files.matchState.equals(LibraryMatchStates.unmatched) &
                    files.matchLocked.equals(false) &
                    eps.kind.equals(LibraryKinds.episode) &
                    eps.episodeNumber.isNotNull() &
                    eps.libraryType.isNotValue(LibraryTypes.pending) &
                    shows.kind.equals(LibraryKinds.show) &
                    shows.libraryType.isNotValue(LibraryTypes.pending) &
                    shows.metadataSource.isNotNull() &
                    shows.workKey.isNotNull(),
              ))
            .get();
    if (rows.isEmpty) return 0;

    final recoveredShows = <int>{};
    await _db.transaction(() async {
      for (final row in rows) {
        final fileId = row.read(files.id)!;
        final showId = row.read(shows.id)!;
        final workKey = row.read(shows.workKey)!;
        final seasonNumber = row.read(eps.seasonNumber);
        final episodeNumber = row.read(eps.episodeNumber)!;
        recoveredShows.add(showId);
        await (_db.update(files)..where((t) => t.id.equals(fileId))).write(
          LibraryFilesCompanion(
            matchState: const Value(LibraryMatchStates.matched),
            workKey: Value(workKey),
            syncSeasonNumber: Value(seasonNumber),
            syncEpisodeNumber: Value(episodeNumber),
          ),
        );
      }
    });
    appLogger.i('Recovered ${rows.length} numbered episode file(s) across ${recoveredShows.length} matched show(s)');
    return recoveredShows.length;
  }

  Future<List<int>> _leafIds(LibraryItemRow item, {bool withEpisodeNumberOnly = false}) async {
    if (item.kind != LibraryKinds.show) return [item.id];
    return [
      for (final episode in await _repo.scannedEpisodes(item.id, withDetails: false))
        if (!withEpisodeNumberOnly || episode.item.episodeNumber != null) episode.item.id,
    ];
  }

  Future<int> _setFilesState(LibraryItemRow item, String state, {bool locked = false}) async {
    final leaves = await _leafIds(item, withEpisodeNumberOnly: !locked && state == LibraryMatchStates.matched);
    if (leaves.isEmpty) return 0;
    return (_db.update(_db.libraryFiles)..where(
          (t) =>
              t.itemId.isIn(leaves) &
              t.role.equals(LibraryFileRoles.video) &
              // A lookup that found nothing must not undo a manual match.
              (locked ? const Constant(true) : t.matchLocked.equals(false) & t.matchState.isNotValue(state)),
        ))
        .write(
          LibraryFilesCompanion(
            matchState: Value(state),
            matchLocked: locked ? const Value(true) : const Value.absent(),
          ),
        );
  }

  Future<Set<int>> _pendingVideoFileIds(LibraryItemRow item) async {
    final leaves = await _leafIds(item);
    if (leaves.isEmpty) return const {};
    final files = _db.libraryFiles;
    final rows =
        await (_db.selectOnly(files)
              ..addColumns([files.id])
              ..where(
                files.itemId.isIn(leaves) &
                    files.role.equals(LibraryFileRoles.video) &
                    files.matchLocked.equals(false) &
                    files.matchState.equals(LibraryMatchStates.pending),
              ))
            .get();
    return {for (final row in rows) row.read(files.id)!};
  }

  Future<int> _markRemainingPendingFilesUnmatched(LibraryItemRow item, {Set<int>? onlyFileIds}) async {
    if (onlyFileIds != null && onlyFileIds.isEmpty) return 0;
    final leaves = await _leafIds(item);
    if (leaves.isEmpty) return 0;
    return (_db.update(_db.libraryFiles)..where(
          (t) =>
              t.itemId.isIn(leaves) &
              t.role.equals(LibraryFileRoles.video) &
              t.matchLocked.equals(false) &
              t.matchState.equals(LibraryMatchStates.pending) &
              (onlyFileIds == null ? const Constant(true) : t.id.isIn(onlyFileIds)),
        ))
        .write(const LibraryFilesCompanion(matchState: Value(LibraryMatchStates.unmatched)));
  }

  /// Folds [duplicate] into [target]: two file names that turned out to be
  /// the same title. Files move over; for shows, seasons and episodes are
  /// re-parented or merged by number.
  Future<ScrapeOutcome> _mergeInto(LibraryItemRow duplicate, LibraryItemRow target) async {
    await _db.transaction(() async {
      if (duplicate.kind == LibraryKinds.movie) {
        await _moveFiles(duplicate.id, target.id);
        await _repo.mergeUserState(duplicate.id, target.id);
      } else {
        await _repo.mergeUserState(duplicate.id, target.id);
        for (final seasonView in await _repo.scannedChildren(duplicate.id)) {
          final season = seasonView.item;
          final targetSeason = await _repo.findChild(target.id, seasonNumber: season.seasonNumber);
          if (targetSeason == null) {
            await (_db.update(_db.libraryItems)..where((t) => t.id.equals(season.id))).write(
              LibraryItemsCompanion(parentId: Value(target.id), showId: Value(target.id)),
            );
            await (_db.update(
              _db.libraryItems,
            )..where((t) => t.parentId.equals(season.id))).write(LibraryItemsCompanion(showId: Value(target.id)));
            continue;
          }
          for (final episodeView in await _repo.scannedChildren(season.id)) {
            final episode = episodeView.item;
            final targetEpisode = await _repo.findChild(targetSeason.id, episodeNumber: episode.episodeNumber);
            if (targetEpisode == null) {
              await (_db.update(_db.libraryItems)..where((t) => t.id.equals(episode.id))).write(
                LibraryItemsCompanion(parentId: Value(targetSeason.id), showId: Value(target.id)),
              );
            } else {
              await _moveFiles(episode.id, targetEpisode.id);
              await _repo.mergeUserState(episode.id, targetEpisode.id);
            }
          }
        }
      }
      // The duplicate's name is how its files will be recognised next scan.
      final aliases = <String>{
        ...?target.aliases?.split('\n').where((a) => a.trim().isNotEmpty),
        if (duplicate.title.toLowerCase() != target.title.toLowerCase()) duplicate.title,
      };
      final Value<int?> mergedSourceAdded = switch ((target.sourceAddedAt, duplicate.sourceAddedAt)) {
        (final int a, final int b) => Value(math.max(a, b)),
        (null, final int b) => Value(b),
        _ => const Value<int?>.absent(),
      };
      await _repo.updateItem(
        target.id,
        LibraryItemsCompanion(
          aliases: Value(aliases.isEmpty ? null : aliases.join('\n')),
          sourceAddedAt: mergedSourceAdded,
        ),
      );
      await _repo.deleteItem(duplicate.id);
    });
    await _repo.pruneEmptyTitles();
    await _repo.refreshSourceAddedTimesForItems([target.id]);
    // What moved over was still unplaced; it belongs where the target is.
    await _repo.setLibraryType(target.id, target.libraryType);
    final merged = await (_db.select(_db.libraryItems)..where((t) => t.id.equals(target.id))).getSingle();
    final candidatePendingFiles = merged.kind == LibraryKinds.show ? await _pendingVideoFileIds(merged) : const <int>{};
    var checkedShowSeasons = false;
    if (merged.kind == LibraryKinds.show) {
      final server = _serverProvider;
      final target = _providerAndIdFor(merged);
      if (server != null && target != null) {
        await _fillSeasons(merged, server, target.id, merged.title, seasonProvider: target.provider, pendingOnly: true);
        checkedShowSeasons = true;
      } else {
        final provider = _metadataProviders.where((p) => p.source == merged.metadataSource).firstOrNull;
        final id = provider?.source == 'tmdb' ? merged.tmdbId : merged.bangumiId;
        if (provider != null &&
            id != null &&
            !(provider.source == 'bangumi' && _bangumiUnreachable && _hasNonBangumiProvider)) {
          try {
            await _fillSeasons(merged, provider, id, merged.title, pendingOnly: true);
            checkedShowSeasons = true;
          } on ScrapeException catch (e) {
            if (!_shouldFallbackFrom(provider)) rethrow;
            _bangumiUnreachable = true;
            appLogger.w('Bangumi merge season lookup failed for "${merged.title}", skipping: ${e.message}');
          }
        }
      }
    }
    await _setFilesState(merged, LibraryMatchStates.matched);
    if (checkedShowSeasons) {
      await _markRemainingPendingFilesUnmatched(merged, onlyFileIds: candidatePendingFiles);
    }
    return ScrapeOutcome.merged;
  }

  Future<void> _moveFiles(int fromItemId, int toItemId) async {
    await (_db.update(
      _db.libraryFiles,
    )..where((t) => t.itemId.equals(fromItemId))).write(LibraryFilesCompanion(itemId: Value(toItemId)));
  }
}

/// What scraping one title came to.
enum ScrapeOutcome { matched, merged, unmatched, skipped }
