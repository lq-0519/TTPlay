import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart' show ValueNotifier;

import '../database/app_database.dart';
import '../storage/mount_manager.dart';
import '../storage/storage_driver.dart';
import '../storage/storage_path.dart';
import 'library_repository.dart';
import 'library_scan_service.dart';
import 'library_scraper.dart';
import 'library_settings.dart';
import 'scrapers/server_metadata_provider.dart';

typedef MetadataEndpointResolver = Future<({String serverUrl, String? accessToken, bool isOfficial})?> Function();

class PosterHydrationProgress {
  const PosterHydrationProgress({this.completed = 0, this.total = 0, this.active = false});

  final int completed;
  final int total;
  final bool active;
}

/// Builds a [LibraryScraper] routed through `media_server` public metadata
/// endpoints and runs library/manual matching and lazy detail hydration.
class LibraryScrapeRunner {
  LibraryScrapeRunner({
    required AppDatabase database,
    required LibraryRepository repository,
    required this.settings,
    this.mounts,
    this.resolveMetadataEndpoint,
    this.onImageBaseUpdated,
  }) : _db = database,
       _repo = repository;

  final AppDatabase _db;
  final LibraryRepository _repo;
  final LibrarySettingsStore settings;
  final MountManager? mounts;
  final MetadataEndpointResolver? resolveMetadataEndpoint;
  final void Function(String imageBase)? onImageBaseUpdated;
  final Map<int, Future<bool>> _inFlightHydrations = {};
  final Map<int, Future<bool>> _loadingPosters = <int, Future<bool>>{};
  final Set<String> _unresolvableWorkKeys = <String>{};
  final Set<String> _attemptedContinueWatchingKeys = <String>{};
  final ValueNotifier<PosterHydrationProgress> hydrationProgress = ValueNotifier(const PosterHydrationProgress());
  Future<bool>? _catalogHydrationInFlight;
  Future<bool>? _continueWatchingHydrationInFlight;

  Future<bool> hydrateContinueWatchingDetails(List<LibraryItemView> views) {
    if (views.isEmpty) return Future.value(false);
    final existing = _continueWatchingHydrationInFlight;
    if (existing != null) return existing;
    final future =
        withScraper(
          (scraper, _) => scraper.hydrateContinueWatchingDetails(views, attemptedKeys: _attemptedContinueWatchingKeys),
        ).whenComplete(() {
          _continueWatchingHydrationInFlight = null;
        });
    return _continueWatchingHydrationInFlight = future;
  }

  Future<bool> _runPosterHydrationBatch(List<LibraryItemRow> roots) async {
    if (roots.isEmpty) return false;
    final changed = await withScraper((scraper, _) => scraper.hydrateRestoredPosters(roots));
    final keys = [
      for (final r in roots)
        if (r.workKey != null) r.workKey!,
    ];
    if (keys.isNotEmpty) {
      final hydratedRows = await (_db.select(_db.libraryItems)..where((t) => t.workKey.isIn(keys))).get();
      final hydratedKeys = {
        for (final row in hydratedRows)
          if (row.workKey != null && row.title != row.workKey) row.workKey!,
      };
      for (final key in keys) {
        if (!hydratedKeys.contains(key)) {
          _unresolvableWorkKeys.add(key);
        }
      }
    }
    return changed;
  }

  Future<bool> hydrateRestoredPosters(Iterable<LibraryItemRow> visible) async {
    final roots = visible
        .where(
          (r) =>
              r.title == r.workKey &&
              r.workKey != null &&
              !r.workKey!.startsWith('nfo:') &&
              !_unresolvableWorkKeys.contains(r.workKey) &&
              (r.kind == 'show' || r.kind == 'movie') &&
              !_loadingPosters.containsKey(r.id),
        )
        .take(40)
        .toList();
    if (roots.isEmpty) return false;
    final ids = [for (final r in roots) r.id];
    final future = _runPosterHydrationBatch(roots);
    for (final id in ids) {
      _loadingPosters[id] = future;
    }
    try {
      return await future;
    } finally {
      for (final id in ids) {
        if (identical(_loadingPosters[id], future)) {
          unawaited(_loadingPosters.remove(id));
        }
      }
    }
  }

  /// Proactively hydrates titles/posters for restored cloud documents that have
  /// not yet been anchored into [LibraryItems], updating [hydrationProgress] so
  /// the Discover UI can show progress instead of leaving placeholders unpopulated.
  Future<bool> hydratePendingRestoredCatalog({int maxItems = 200, void Function()? onBatchApplied}) {
    final existing = _catalogHydrationInFlight;
    if (existing != null) return existing;
    late final Future<bool> future;
    future = () async {
      try {
        final rows = await _db
            .customSelect(
              '''SELECT d.media_id FROM library_items d
                 LEFT JOIN library_catalog_entries c ON c.work_key=d.media_id
                 WHERE d.scope=COALESCE((SELECT scope FROM member_sync_active WHERE singleton=1),'guest')
                   AND d.source_count>0
                   AND (d.media_id GLOB 'tmdb:*' OR d.media_id GLOB 'douban:*' OR d.media_id GLOB 'bangumi:*')
                   AND (c.id IS NULL OR c.title=c.work_key)
                 ORDER BY COALESCE(
                   NULLIF(json_extract(d.overlay,'\$.source_added_at'),0),
                   NULLIF(json_extract(d.snapshot,'\$.source_added_at'),0),
                   NULLIF(d.changed_at,0),
                   d.rowid
                 ) DESC
                 LIMIT ?''',
              variables: [Variable.withInt(maxItems)],
            )
            .get();
        final pendingKeys = [
          for (final r in rows)
            if (r.read<String>('media_id') case final wk when !_unresolvableWorkKeys.contains(wk)) wk,
        ];
        if (pendingKeys.isEmpty) return false;

        var anyChanged = false;
        var completed = 0;
        final total = pendingKeys.length;
        hydrationProgress.value = PosterHydrationProgress(completed: 0, total: total, active: true);
        for (var i = 0; i < pendingKeys.length; i += 40) {
          final slice = pendingKeys.sublist(i, (i + 40).clamp(0, pendingKeys.length));
          final batch = <LibraryItemRow>[];
          final awaitedInFlight = <Future<bool>>{};
          for (final wk in slice) {
            final view = await _repo.documents.byKey(wk);
            final item = view?.item;
            if (item == null || item.title != item.workKey) continue;
            final inFlight = _loadingPosters[item.id];
            if (inFlight != null) {
              awaitedInFlight.add(inFlight);
            } else {
              batch.add(item);
            }
          }
          if (batch.isNotEmpty) {
            final batchIds = [for (final r in batch) r.id];
            final batchFuture = _runPosterHydrationBatch(batch);
            for (final id in batchIds) {
              _loadingPosters[id] = batchFuture;
            }
            try {
              final changed = await batchFuture;
              if (changed) {
                anyChanged = true;
                onBatchApplied?.call();
              }
            } finally {
              for (final id in batchIds) {
                if (identical(_loadingPosters[id], batchFuture)) {
                  unawaited(_loadingPosters.remove(id));
                }
              }
            }
          }
          for (final inFlight in awaitedInFlight) {
            try {
              if (await inFlight) {
                anyChanged = true;
                onBatchApplied?.call();
              }
            } catch (_) {}
          }
          completed += slice.length;
          hydrationProgress.value = PosterHydrationProgress(completed: completed, total: total, active: true);
        }
        return anyChanged;
      } finally {
        hydrationProgress.value = const PosterHydrationProgress(active: false);
        if (identical(_catalogHydrationInFlight, future)) {
          _catalogHydrationInFlight = null;
        }
      }
    }();
    return _catalogHydrationInFlight = future;
  }

  /// Returned by [scrapePending] when titles were left waiting because no
  /// TMDB key is configured on the server.
  static const String noTmdbKey = 'no-tmdb-key';

  Future<({String serverUrl, String? accessToken, bool isOfficial})> resolveActiveMetadataEndpoint() async {
    final resolved = await resolveMetadataEndpoint?.call();
    if (resolved != null && resolved.serverUrl.trim().isNotEmpty) {
      return resolved;
    }
    return ServerMetadataProvider.officialEndpoint(null);
  }

  Future<({String serverUrl, bool isOfficial, ServerMetadataConfig config})> checkMetadataServerConnection() async {
    final endpoint = await resolveActiveMetadataEndpoint();
    final cfg = await ServerMetadataProvider.fetchConfig(
      serverUrl: endpoint.serverUrl,
      accessToken: endpoint.accessToken,
    );
    if (cfg.tmdbImageBase.isNotEmpty) {
      onImageBaseUpdated?.call(cfg.tmdbImageBase);
    }
    return (serverUrl: endpoint.serverUrl, isOfficial: endpoint.isOfficial, config: cfg);
  }

  /// Lazily fills heavy details (`summary`, `tagline`, `credits`, episode
  /// overviews) for an item, deduplicating concurrent requests for the same
  /// work or season.
  Future<bool> hydrateItemDetailsIfNeeded(int itemId) async {
    final initial = (await _repo.getItem(itemId))?.item;
    if (initial == null) return false;
    final detailId = initial.kind == LibraryKinds.episode ? (initial.parentId ?? initial.id) : initial.id;
    final existing = _inFlightHydrations[detailId];
    if (existing != null) return existing;

    final future = withScraper((scraper, _) async {
      await _repo.documents.anchor(initial.showId ?? detailId);
      return scraper.hydrateWorkDetailsById(detailId);
    });
    _inFlightHydrations[detailId] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightHydrations[detailId], future)) {
        unawaited(_inFlightHydrations.remove(detailId));
      }
    }
  }

  /// Uses the same metadata service for scans, manual matching and detail hydration.
  Future<T> withScraper<T>(
    Future<T> Function(LibraryScraper scraper, ScraperSettings settings) action, {
    bool Function()? isCancelled,
  }) async {
    final current = await settings.loadScraper();
    final endpoint = await resolveActiveMetadataEndpoint();
    final provider = ServerMetadataProvider(
      serverUrl: endpoint.serverUrl,
      source: 'all',
      language: current.language,
      accessToken: endpoint.accessToken,
      onImageBaseDiscovered: onImageBaseUpdated,
    );

    final watch = isCancelled == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 200), (timer) {
            if (!isCancelled()) return;
            timer.cancel();
            provider.close();
          });

    Future<String?> readText(String mountId, String path) async {
      final manager = mounts;
      if (manager == null || !manager.isMountOnline(mountId)) return null;
      try {
        final mount = await manager.registry.get(mountId);
        if (mount == null) return null;
        final driver = manager.driverFor(mount);
        final entry = StorageEntry(path: path, name: StoragePath.name(path), isDirectory: false);
        const maxBytes = 512 * 1024;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in driver.openRead(entry, start: 0, end: maxBytes - 1)) {
          bytes.add(chunk);
          if (bytes.length >= maxBytes) break;
        }
        return utf8.decode(bytes.takeBytes(), allowMalformed: true);
      } catch (_) {
        return null;
      }
    }

    try {
      return await action(
        LibraryScraper(_db, _repo, providers: [provider], readText: mounts == null ? null : readText),
        current,
      );
    } finally {
      watch?.cancel();
      provider.close();
    }
  }

  /// Scrapes everything queued. Returns the outcome including any early-stop
  /// note (or [noTmdbKey]) and whether any titles changed match state.
  Future<LibraryScrapeOutcome> scrapePending({
    bool retryUnmatched = false,
    Set<String>? mountIds,
    bool refreshMatched = false,
    bool allowKindChange = true,
    int? refreshBeforeMs,
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
  }) async {
    return withScraper((scraper, _) async {
      if (retryUnmatched) await scraper.requeueUnmatched();
      final summary = await scraper.scrapePending(
        mountIds: mountIds,
        refreshMatched: refreshMatched,
        retryMissingEpisodes: retryUnmatched,
        allowKindChange: allowKindChange,
        refreshBeforeMs: refreshBeforeMs,
        isCancelled: isCancelled,
        onProgress: onProgress,
      );
      final note = summary.stoppedByMissingKey ? noTmdbKey : summary.stoppedBy;
      return LibraryScrapeOutcome(note: note, hasChanges: summary.hasChanges);
    }, isCancelled: isCancelled);
  }
}
