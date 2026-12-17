part of 'library_repository.dart';

/// UI ids for document nodes are local and never appear on the wire. A scanner or
/// metadata cache row, when present, keeps its original id. Virtual ids locate
/// the work by rowid and the season/episode directly within its JSON.
class LibraryDocumentCatalog {
  LibraryDocumentCatalog(this.db);
  final AppDatabase db;
  late final _details = _SeasonEpisodeDetails(db);
  static const scopeSql = "COALESCE((SELECT scope FROM member_sync_active WHERE singleton=1),'guest')";
  static final _coordinates = RegExp(r'^(.*?)(?::s(\d+)(?::e(\d+))?)?$');
  static const _episodeBits = 20;
  static int _id(int root, int? season, int? episode) =>
      -((root << 32) | (((season ?? -1) + 1) << _episodeBits) | ((episode ?? -1) + 1));

  Future<List<QueryRow>> _rows(String sql, [List<Object> args = const []]) => db
      .customSelect(
        sql,
        variables: [
          for (final value in args)
            if (value is int) Variable.withInt(value) else Variable.withString(value as String),
        ],
      )
      .get();

  Future<bool> contains(int id) async => await _lookup(id, headerOnly: true) != null;

  Future<({QueryRow row, int? season, int? episode})?> _lookup(int id, {bool headerOnly = false}) async {
    final columns = headerOnly
        ? 'rowid AS rid'
        : 'rowid AS rid,media_id,media_type,library_type,document,local_details';
    // A sparse metadata row may keep its id after a manual re-identification.
    if (id < 0 && (await _rows('SELECT 1 FROM library_catalog_entries WHERE id=?', [id])).isEmpty) {
      final value = -id, season = ((value >> _episodeBits) & 4095) - 1, ep = (value & 0xfffff) - 1;
      final row = (await _rows('SELECT $columns FROM library_items WHERE rowid=? AND scope=$scopeSql', [
        value >> 32,
      ])).firstOrNull;
      return row == null ? null : (row: row, season: season < 0 ? null : season, episode: ep < 0 ? null : ep);
    }
    final item = (await _rows(
      'SELECT i.kind,i.season_number,i.episode_number,COALESCE(s.work_key,i.work_key) AS wk '
      'FROM library_catalog_entries i LEFT JOIN library_catalog_entries p ON p.id=i.parent_id '
      'LEFT JOIN library_catalog_entries s ON s.id=COALESCE(i.show_id,p.show_id,p.parent_id) WHERE i.id=?',
      [id],
    )).firstOrNull;
    if (item == null || item.data['wk'] == null) return null;
    final m = _coordinates.firstMatch(item.read<String>('wk'))!;
    final row = (await _rows('SELECT $columns FROM library_items WHERE scope=$scopeSql AND media_id=?', [
      m[1]!,
    ])).firstOrNull;
    return row == null
        ? null
        : (
            row: row,
            season: item.readNullable<int>('season_number'),
            episode: item.readNullable<int>('episode_number'),
          );
  }

  Future<Map<String, LibraryItemRow>> _metadata(Iterable<String> keys, {bool withDetails = true}) async {
    if (keys.isEmpty) return {};
    final rows = <LibraryItemRow>[];
    for (final chunk in keys.toSet().toList().slices(500)) {
      rows.addAll(await (db.select(db.libraryItems)..where((t) => t.workKey.isIn(chunk))).get());
    }
    return {for (final r in withDetails ? await _details.expand(rows) : rows) r.workKey!: r};
  }

  static String _key(String wk, int? season, int? ep) => season == null
      ? wk
      : ep == null
      ? '$wk:s$season'
      : '$wk:s$season:e$ep';

  static int? _mergeSourceAddedAt(int? local, int? doc) {
    if (local != null && local > 0 && doc != null && doc > 0) {
      return local > doc ? local : doc;
    }
    if (doc != null && doc > 0) return doc;
    if (local != null && local > 0) return local;
    return local ?? doc;
  }

  LibraryItemRow _node(
    int rid,
    String wk,
    String type,
    int? season,
    int? ep,
    Map<String, LibraryItemRow> cache,
    String shelf, {
    int? changedAt,
    int? sourceAddedAt,
  }) {
    final key = _key(wk, season, ep);
    final known = cache[key];
    if (known != null) {
      final mergedSourceAdded = (season == null && ep == null)
          ? _mergeSourceAddedAt(known.sourceAddedAt, sourceAddedAt)
          : known.sourceAddedAt;
      if (known.libraryType == shelf && known.sourceAddedAt == mergedSourceAdded) return known;
      return known.copyWith(libraryType: shelf, sourceAddedAt: Value(mergedSourceAdded));
    }
    final root = cache[wk], parts = wk.split(':'), provider = parts.first, external = parts.last;
    final parsedNfo = (season == null && ep == null) ? DeterministicKeys.parseNfoWorkKey(wk) : null;
    final title = ep != null
        ? 'Episode $ep'
        : season != null
        ? 'Season $season'
        : (parsedNfo?.title ?? wk);
    final rootId = root?.id ?? _id(rid, null, null);
    final timestamp = (changedAt != null && changedAt > 0) ? changedAt : 0;
    return LibraryItemRow(
      id: _id(rid, season, ep),
      workKey: key,
      kind: ep != null
          ? 'episode'
          : season != null
          ? 'season'
          : type,
      libraryType: shelf,
      title: title,
      sortTitle: title.toLowerCase(),
      year: season == null && ep == null ? parsedNfo?.year : null,
      seasonNumber: season,
      episodeNumber: ep,
      parentId: ep != null
          ? (cache[_key(wk, season, null)]?.id ?? _id(rid, season, null))
          : season != null
          ? rootId
          : null,
      showId: season == null ? null : rootId,
      tmdbId: season == null && provider == 'tmdb' ? external : null,
      imdbId: season == null && provider == 'imdb' ? external : null,
      tvdbId: season == null && provider == 'tvdb' ? external : null,
      bangumiId: season == null && provider == 'bangumi' ? external : null,
      doubanId: season == null && provider == 'douban' ? external : null,
      metadataSource: provider,
      locked: false,
      addedAt: timestamp,
      sourceAddedAt: season == null && ep == null ? sourceAddedAt : null,
      updatedAt: timestamp,
      scrapedAt: 0,
    );
  }

  static Map<String, dynamic> _body(QueryRow row) => jsonDecode(row.read<String>('document')) as Map<String, dynamic>;
  static Map _seasons(Map body) => body['seasons'] as Map? ?? const {};
  static Map _sources(Map body, int? s, int? e) =>
      (s == null ? body['sources'] : _seasons(body)['$s']?['$e']) as Map? ?? const {};
  static int _epCount(Map body, int? season) {
    final s = _seasons(body);
    if (season != null) return (s['$season'] as Map?)?.values.where((e) => (e as Map).isNotEmpty).length ?? 0;
    return s.values.fold<int>(0, (n, v) => n + (v as Map).values.where((e) => (e as Map).isNotEmpty).length);
  }

  Future<LibraryItemView?> _view(QueryRow row, int? season, int? episode) async {
    final wk = row.read<String>('media_id'), type = row.read<String>('media_type'), body = _body(row);
    if (season != null && (episode != null ? _sources(body, season, episode).isEmpty : _epCount(body, season) == 0)) {
      return null;
    }
    final cache = await _metadata({wk, _key(wk, season, null), _key(wk, season, episode)});
    var item = _node(
      row.read<int>('rid'),
      wk,
      type,
      season,
      episode,
      cache,
      row.read<String>('library_type'),
      changedAt: body['changed_at'] as int?,
      sourceAddedAt: (body['source_added_at'] as num?)?.toInt(),
    );
    if (!item.locked &&
        (item.kind == 'movie' || episode != null) &&
        _sources(body, season, episode).values.any((source) => source['locked'] == true || source['locked'] == 1)) {
      item = item.copyWith(locked: true);
    }
    final state = await (db.select(db.libraryUserStates)..where((t) => t.itemId.equals(item.id))).getSingleOrNull();
    return LibraryItemView(item: item, state: state, episodeCount: episode == null ? _epCount(body, season) : 0);
  }

  Future<LibraryItemView?> view(int id) async {
    final found = await _lookup(id);
    return found == null ? null : _view(found.row, found.season, found.episode);
  }

  Future<LibraryItemView?> byKey(String key) async {
    final m = _coordinates.firstMatch(key)!;
    final row = (await _rows(
      'SELECT rowid AS rid,media_id,media_type,library_type,document,local_details FROM library_items WHERE scope=$scopeSql AND media_id=?',
      [m[1]!],
    )).firstOrNull;
    return row == null ? null : _view(row, int.tryParse(m[2] ?? ''), int.tryParse(m[3] ?? ''));
  }

  /// Move remote-only versions when a user corrects a restored work without scanning its mount.
  Future<void> moveRestoredSources(String before, String after) async {
    final row = (await _rows(
      'SELECT rowid AS rid,media_id,media_type,library_type,document,local_details FROM library_items WHERE scope=$scopeSql AND media_id=?',
      [before],
    )).firstOrNull;
    if (row == null) return;
    final doc = _body(row);
    await db.transaction(() async {
      Future<void> move(Map sources, int? season, int? episode) async {
        for (final e in sources.entries) {
          final fid = e.key as String, src = e.value as Map;
          if (src['range'] == null || fid.startsWith('local:')) continue;
          if ((await _rows('SELECT 1 FROM member_media_observed WHERE scope=$scopeSql AND fid=? LIMIT 1', [
            fid,
          ])).isNotEmpty) {
            continue;
          }
          final path = season == null ? '\$.sources."$fid"' : '\$.seasons."$season"."$episode"."$fid"';
          final raw = {
            ...src,
            'mount': 'member:${src['range']}',
            'file_key': 'member:$fid',
            'locked': 1,
            'season': season,
            'episode': episode,
            'previous_media': before,
            'previous_locked': src['locked'] == true,
          };
          final updated = {...src, 'locked': true};
          if (before != after) {
            await db.customStatement(
              "UPDATE library_items SET overlay=json_set(overlay,?,NULL,'\$.changed_at',?) WHERE scope=$scopeSql AND media_id=?",
              [path, DateTime.now().millisecondsSinceEpoch, before],
            );
          }
          final mtime = (src['mtime'] as num?)?.toInt();
          final hasMtime = mtime != null && mtime > 0;
          await db.customStatement(
            '''INSERT INTO library_items(scope,media_id,pending,overlay,sync_mark)
            VALUES($scopeSql,?,json_object(?,json_object('edit',json(?))),json_set(json_object('media_id',?,'changed_at',?${hasMtime ? ",'source_added_at',?" : ''}),?,json(?)),hex(randomblob(16)))
            ON CONFLICT(scope,media_id) DO UPDATE SET pending=json_patch(pending,excluded.pending),
            overlay=json_set(json_patch(overlay,excluded.overlay),'\$.source_added_at',CASE
              WHEN COALESCE(json_extract(library_items.overlay,'\$.source_added_at'),0)>COALESCE(json_extract(excluded.overlay,'\$.source_added_at'),0)
              THEN json_extract(library_items.overlay,'\$.source_added_at')
              ELSE json_extract(excluded.overlay,'\$.source_added_at') END),
            sync_mark=excluded.sync_mark''',
            [
              after,
              'remote:$fid',
              jsonEncode(raw),
              after,
              DateTime.now().millisecondsSinceEpoch,
              if (hasMtime) mtime,
              path,
              jsonEncode(updated),
            ],
          );
        }
      }

      await move(doc['sources'] as Map? ?? const {}, null, null);
      for (final s in _seasons(doc).entries) {
        for (final e in (s.value as Map).entries) {
          await move(e.value as Map, int.parse(s.key), int.parse(e.key));
        }
      }
    });
  }

  // State, lists and presentation metadata use sparse catalog anchors. They
  // are created only when an operation actually requires a foreign key.
  Future<void> anchor(int id) async {
    if (id >= 0) return;
    if ((await _rows('SELECT 1 FROM library_catalog_entries WHERE id=?', [id])).isNotEmpty) return;
    final item = (await view(id))?.item;
    if (item == null) return;
    if (item.parentId case final parent?) await anchor(parent);
    await db.into(db.libraryItems).insert(item, mode: InsertMode.insertOrIgnore);
    await db.customStatement('INSERT OR IGNORE INTO cloud_catalog_items VALUES(?)', [id]);
    await LibraryWatchStateStore(db).restoreItemAndChildren(id);
  }

  Future<List<LibraryItemView>?> children(
    int id, {
    required bool episodesOnly,
    required Set<String> hidden,
    bool withDetails = true,
  }) async {
    final found = await _lookup(id);
    if (found == null) return null;
    final row = found.row, body = _body(row), wk = row.read<String>('media_id');
    final coords = <({int season, int? episode})>[];
    final mounts = hidden.isEmpty ? const <String, String>{} : await _mounts();
    bool visible(Map sources) =>
        sources.values.any((v) => !hidden.contains(v['mount'] ?? mounts[v['range']] ?? 'member:${v['range']}'));
    for (final s in _seasons(body).entries) {
      final season = int.parse(s.key as String);
      if (found.season != null && season != found.season) continue;
      final episodes = [
        for (final e in (s.value as Map).entries)
          if ((e.value as Map).isNotEmpty && visible(e.value as Map)) int.parse(e.key as String),
      ];
      if (episodes.isEmpty) continue;
      if (found.season == null && !episodesOnly) {
        coords.add((season: season, episode: null));
      } else {
        for (final ep in episodes) {
          coords.add((season: season, episode: ep));
        }
      }
    }
    coords.sort((a, b) {
      final sn = episodesOnly && (a.season == 0) != (b.season == 0)
          ? (a.season == 0 ? 1 : -1)
          : a.season.compareTo(b.season);
      return sn != 0 ? sn : (a.episode ?? 0).compareTo(b.episode ?? 0);
    });
    final keys = {
      wk,
      for (final c in coords) ...[_key(wk, c.season, null), _key(wk, c.season, c.episode)],
    };
    final cache = await _metadata(keys, withDetails: withDetails);
    final nodes = [
      for (final c in coords)
        _node(
          row.read<int>('rid'),
          wk,
          row.read<String>('media_type'),
          c.season,
          c.episode,
          cache,
          row.read<String>('library_type'),
        ),
    ];
    final stateById = <int, LibraryUserStateRow>{};
    for (final chunk in nodes.slices(500)) {
      final states = await (db.select(db.libraryUserStates)..where((s) => s.itemId.isIn(chunk.map((n) => n.id)))).get();
      for (final s in states) {
        stateById[s.itemId] = s;
      }
    }
    return [
      for (final n in nodes)
        LibraryItemView(
          item: n,
          state: stateById[n.id],
          episodeCount: n.kind == 'season' ? _epCount(body, n.seasonNumber) : 0,
        ),
    ];
  }

  Future<Map<String, String>> _mounts() async {
    final rows = await _rows(
      "SELECT range_key,local_id FROM member_mount_owners WHERE scope=$scopeSql AND range_key IS NOT NULL ORDER BY local_id NOT GLOB 'member:*'",
    );
    return {for (final r in rows) r.read<String>('range_key'): r.read<String>('local_id')};
  }

  static int _fileId(String key) =>
      -sha256.convert(utf8.encode(key)).bytes.take(7).fold<int>(1, (v, b) => (v << 8) | b);

  Future<List<LibraryFileRow>?> subtitlesFor(LibraryFileRow file) async {
    if (file.workKey == null) return null;
    final row = (await _rows('SELECT local_details FROM library_items WHERE scope=$scopeSql AND media_id=?', [
      file.workKey!,
    ])).firstOrNull;
    if (row == null) return null;
    final values = (jsonDecode(row.read<String>('local_details')) as Map)['${file.id}']?['subtitles'] as List?;
    final cached =
        values ??
        (file.parsed == null ? const [] : (jsonDecode(file.parsed!) as Map)['subtitles'] as List? ?? const []);
    return [
      for (final sub in cached)
        LibraryFileRow(
          id: sub['id'] as int? ?? _fileId('${file.id}/${sub['path']}'),
          mountId: file.mountId,
          path: sub['path'],
          remoteId: sub['remote'],
          size: sub['size'],
          language: sub['language'],
          ownerFileId: file.id,
          role: 'subtitle',
          matchState: 'matched',
          matchLocked: false,
          seenInScan: 0,
          addedAt: 0,
        ),
    ];
  }

  Future<void> setLocalDetail(LibraryFileRow file, String key, Object value) => db.customStatement(
    'UPDATE library_items SET local_details=json_set(local_details,?,json(?)) WHERE scope=$scopeSql AND media_id=?',
    ['\$."${file.id}".$key', jsonEncode(value), file.workKey],
  );

  Future<LibraryFileRow> saveProbe(LibraryFileRow file, ProbedMedia probe) async {
    final v = probe.firstVideo, now = DateTime.now().millisecondsSinceEpoch;
    await setLocalDetail(file, 'probe', {
      'size': file.size,
      'duration': probe.durationMs,
      'container': probe.container,
      'codec': v?.codec,
      'width': v?.width,
      'height': v?.height,
      'hdr': v?.hdr,
      'streams': probe.encodeStreams(),
      'probed': now,
    });
    return file.copyWith(
      durationMs: Value(probe.durationMs),
      container: Value(probe.container),
      videoCodec: Value(v?.codec),
      width: Value(v?.width),
      height: Value(v?.height),
      hdrFormat: Value(v?.hdr),
      streams: Value(probe.encodeStreams()),
      probedAt: Value(now),
    );
  }

  Future<List<LibraryFileRow>?> versions(int id) async {
    final found = await _lookup(id);
    if (found == null) return null;
    final body = _body(found.row), sources = _sources(body, found.season, found.episode);
    if (sources.isEmpty) return [];
    final local = await _rows(
      'SELECT fid,origin FROM member_media_observed WHERE scope=$scopeSql AND origin IS NOT NULL AND fid IN (SELECT value FROM json_each(?))',
      [jsonEncode(sources.keys.toList())],
    );
    final originals = {for (final r in local) r.read<String>('fid'): jsonDecode(r.read<String>('origin')) as Map};
    final mounts = await _mounts(), wk = found.row.read<String>('media_id');
    final result = <LibraryFileRow>[];
    final details = jsonDecode(found.row.read<String>('local_details')) as Map;
    for (final entry in sources.entries) {
      final fid = entry.key as String, src = entry.value as Map, physical = src['mount'] != null ? src : originals[fid];
      final mount = physical?['mount'] ?? mounts[src['range']] ?? 'member:${src['range']}';
      final sourceId = physical?['local_id'] as int? ?? _fileId(fid);
      final saved = details['$sourceId']?['probe'] as Map?;
      final tech = saved != null && saved['size'] == src['size'] ? saved : physical;
      result.add(
        LibraryFileRow(
          id: sourceId,
          itemId: id,
          fileKey: physical?['file_key'] as String? ?? 'member:$fid',
          workKey: wk,
          role: 'video',
          matchState: 'matched',
          matchLocked: src['locked'] == true || src['locked'] == 1,
          syncSeasonNumber: found.season,
          syncEpisodeNumber: found.episode,
          mountId: mount as String,
          path: (physical?['path'] ?? src['path']) as String,
          remoteId: (physical?['remote'] ?? src['remote']) as String?,
          size: src['size'] as int?,
          modifiedAt: (src['mtime'] as num?)?.toInt(),
          versionLabel: src['version'] as String?,
          durationMs: tech?['duration'] as int?,
          width: tech?['width'] as int?,
          height: tech?['height'] as int?,
          container: tech?['container'] as String?,
          videoCodec: tech?['codec'] as String?,
          streams: tech?['streams'] as String?,
          probedAt: tech?['probed'] as int?,
          hdrFormat: tech?['hdr'] as String?,
          parsed: physical?['subtitles'] == null ? null : jsonEncode({'subtitles': physical!['subtitles']}),
          addedAt: 0,
          seenInScan: 0,
        ),
      );
    }
    return result..sort((a, b) => (b.size ?? 0).compareTo(a.size ?? 0));
  }

  // The document half uses the type index even before presentation metadata
  // is cached. Unmatched scanner entries and other local catalog-only items
  // are included without duplicating identified works.
  String _roots(String? kind, [String? shelf]) {
    final docType = [if (kind != null) 'AND d.media_type=?', if (shelf != null) 'AND d.library_type=?'].join(' ');
    final localType = [if (kind != null) 'AND c.kind=?', if (shelf != null) 'AND c.library_type=?'].join(' ');
    return """WITH roots AS (
      SELECT d.rowid rid,d.media_id wk,d.media_type kind,COALESCE(c.id,-(d.rowid<<32)) node,
        d.library_type shelf,d.changed_at doc_changed_at,
        COALESCE(NULLIF(json_extract(d.overlay,'\$.source_added_at'),0),json_extract(d.snapshot,'\$.source_added_at')) doc_source_added_at,
        CASE WHEN d.overlay='{}' THEN d.episode_count
          ELSE (SELECT COUNT(*) FROM json_each(d.document,'\$.seasons') s,json_each(s.value) e WHERE e.value<>'{}') END episodes
      FROM library_items d LEFT JOIN library_catalog_entries c ON c.work_key=d.media_id
      WHERE d.scope=$scopeSql $docType AND (CASE WHEN d.overlay='{}' THEN d.source_count>0 ELSE EXISTS(SELECT 1 FROM json_tree(d.document) WHERE key='path') END)
      UNION ALL SELECT NULL,c.work_key,c.kind,c.id,c.library_type,NULL,NULL,0
      FROM library_catalog_entries c WHERE c.kind IN ('movie','show') AND c.id>0 $localType
        AND NOT EXISTS(SELECT 1 FROM library_items d WHERE d.media_id=c.work_key AND d.scope=$scopeSql)
    )""";
  }

  Future<Set<String>> shelves(Set<String> hidden) async {
    if (hidden.isNotEmpty) {
      final out = <String>{};
      for (final shelf in [...LibraryTypes.shelves, LibraryTypes.pending]) {
        if ((await titles(LibraryQuery(libraryType: shelf, limit: 1), hidden, includePending: true)).total > 0) {
          out.add(shelf);
        }
      }
      return out;
    }
    return (await _rows(
      '${_roots(null)} SELECT DISTINCT shelf FROM roots',
    )).map((r) => r.read<String>('shelf')).toSet();
  }

  Future<LibraryPage> titles(LibraryQuery q, Set<String> hidden, {bool includePending = false}) async {
    final kind = q.kind, shelf = q.libraryType.isEmpty ? null : q.libraryType;
    final args = <Object>[?kind, ?shelf, ?kind, ?shelf];
    final filters = <String>[];
    if (shelf == null && !includePending) {
      filters.add("r.shelf<>'pending'");
    }
    if (q.year != null) {
      filters.add('c.year=?');
      args.add(q.year!);
    }
    if (q.genreId != null) {
      filters.add('EXISTS(SELECT 1 FROM library_item_genres g WHERE g.item_id=r.node AND g.genre_id=?)');
      args.add(q.genreId!);
    }
    if (q.favoritesOnly) filters.add('u.favorite=1');
    const watched = """(CASE WHEN r.kind='show' THEN
      (SELECT COUNT(*) FROM library_catalog_entries e JOIN library_user_states w ON w.item_id=e.id AND w.watched=1
       WHERE e.show_id=r.node AND e.kind='episode') >=
       MAX(1, CASE WHEN r.rid IS NULL THEN (SELECT COUNT(*) FROM library_catalog_entries e WHERE e.show_id=r.node AND e.kind='episode')
          ELSE r.episodes END)
       ELSE COALESCE(u.watched,0) END)""";
    if (q.watched != null) {
      filters.add('$watched=?');
      args.add(q.watched! ? 1 : 0);
    }
    final rawSearch = q.search?.trim() ?? '';
    final usePinyinTitleScan = rawSearch.isNotEmpty && isAsciiAlnumSearchQuery(normalizeSearchText(rawSearch));
    if (rawSearch.isNotEmpty && !usePinyinTitleScan) {
      filters.add(
        "(COALESCE(c.title,r.wk) LIKE ? ESCAPE '\\' OR c.aliases LIKE ? ESCAPE '\\' OR c.original_title LIKE ? ESCAPE '\\')",
      );
      args.addAll(List.filled(3, LibraryRepository._likePattern(rawSearch)));
    }
    if (hidden.isNotEmpty) {
      final hiddenJson = jsonEncode(hidden.toList());
      filters.add(
        """(EXISTS(SELECT 1 FROM library_items d,json_tree(d.document) j
        WHERE d.rowid=r.rid AND j.key IN ('mount','range') AND
        (CASE WHEN j.key='range' THEN COALESCE((SELECT local_id FROM member_mount_owners WHERE range_key=j.value AND scope=d.scope ORDER BY local_id GLOB 'member:*' LIMIT 1),'member:'||j.value) ELSE j.value END)
        NOT IN (SELECT value FROM json_each(?))) OR EXISTS(SELECT 1 FROM library_catalog_entries e JOIN library_files f ON f.item_id=e.id
        WHERE r.rid IS NULL AND (e.id=r.node OR e.show_id=r.node) AND f.role='video' AND f.mount_id NOT IN (SELECT value FROM json_each(?)))
        OR EXISTS(SELECT 1 FROM downloaded_media x JOIN library_catalog_entries e ON CAST(e.id AS TEXT)=x.rating_key
           WHERE x.server_id='local-library' AND x.video_file_path IS NOT NULL AND (e.id=r.node OR e.show_id=r.node)))""",
      );
      args.addAll([hiddenJson, hiddenJson]);
    }
    final from =
        'FROM roots r LEFT JOIN library_catalog_entries c ON c.id=r.node LEFT JOIN library_user_states u ON u.item_id=r.node ${filters.isEmpty ? '' : 'WHERE ${filters.join(' AND ')}'}';
    const effectiveSourceAddedAt = '''CASE
      WHEN COALESCE(c.source_added_at,0)>0 AND COALESCE(r.doc_source_added_at,0)>0
        THEN MAX(c.source_added_at,r.doc_source_added_at)
      WHEN COALESCE(r.doc_source_added_at,0)>0
        THEN r.doc_source_added_at
      WHEN COALESCE(c.source_added_at,0)>0
        THEN c.source_added_at
      ELSE COALESCE(c.source_added_at,r.doc_source_added_at)
    END''';
    final order = switch (q.sort) {
      LibrarySort.title => 'COALESCE(c.sort_title,r.wk)',
      LibrarySort.year => 'c.year',
      LibrarySort.releaseDate => 'c.release_date',
      LibrarySort.rating => 'c.rating',
      LibrarySort.addedAt => 'COALESCE($effectiveSourceAddedAt,NULLIF(c.added_at,0),NULLIF(r.doc_changed_at,0),r.rid)',
      LibrarySort.lastPlayed => 'u.last_played_at',
    };
    final cte = _roots(kind, shelf);
    final int total;
    final List<QueryRow> selected;
    if (usePinyinTitleScan) {
      final allRows = await _rows(
        '$cte SELECT r.*, c.title AS _c_title, c.original_title AS _c_orig, c.aliases AS _c_aliases $from ORDER BY $order ${q.descending ? 'DESC' : 'ASC'} NULLS LAST,COALESCE(c.sort_title,r.wk),r.node',
        args,
      );
      final matched = <({QueryRow row, double score, int index})>[];
      for (var i = 0; i < allRows.length; i++) {
        final r = allRows[i];
        final wk = r.readNullable<String>('wk');
        final title =
            r.readNullable<String>('_c_title') ?? (wk == null ? null : DeterministicKeys.parseNfoWorkKey(wk)?.title) ?? wk ?? '';
        final score = scoreCatalogEntryForSearch(
          rawSearch,
          title: title,
          originalTitle: r.readNullable<String>('_c_orig'),
          aliases: r.readNullable<String>('_c_aliases'),
        );
        if (score > 0) {
          matched.add((row: r, score: score, index: i));
        }
      }
      matched.sort((a, b) {
        final cmp = b.score.compareTo(a.score);
        return cmp != 0 ? cmp : a.index.compareTo(b.index);
      });
      total = matched.length;
      final startOffset = q.offset.clamp(0, matched.length);
      final endOffset = (q.offset + q.limit).clamp(startOffset, matched.length);
      selected = [for (var i = startOffset; i < endOffset; i++) matched[i].row];
    } else {
      total = (await _rows('$cte SELECT COUNT(*) n $from', args)).single.read<int>('n');
      selected = await _rows(
        '$cte SELECT r.* $from ORDER BY $order ${q.descending ? 'DESC' : 'ASC'} NULLS LAST,COALESCE(c.sort_title,r.wk),r.node LIMIT ? OFFSET ?',
        [...args, q.limit, q.offset],
      );
    }
    final result = <LibraryItemView>[];
    final physical = selected.map((r) => r.read<int>('node')).toList();
    final existing = await (db.select(db.libraryItems)..where((t) => t.id.isIn(physical))).get();
    final state = await (db.select(db.libraryUserStates)..where((t) => t.itemId.isIn(physical))).get();
    final cache = {for (final r in existing) r.id: r}, states = {for (final r in state) r.itemId: r};
    final countsByShow = <int, QueryRow>{};
    final showIds = selected
        .where(
          (r) =>
              r.read<String>('kind') == 'show' &&
              (cache.containsKey(r.read<int>('node')) || r.read<int>('episodes') == 0),
        )
        .map((r) => r.read<int>('node'))
        .toList();
    for (final chunk in showIds.slices(500)) {
      final rows = await _rows(
        """SELECT i.show_id,COUNT(*) n,COUNT(CASE WHEN u.watched=1 THEN 1 END) w FROM library_catalog_entries i
          LEFT JOIN library_user_states u ON u.item_id=i.id WHERE i.kind='episode'
          AND i.show_id IN (${List.filled(chunk.length, '?').join(',')}) GROUP BY i.show_id""",
        chunk,
      );
      for (final row in rows) {
        countsByShow[row.read<int>('show_id')] = row;
      }
    }
    for (final r in selected) {
      final id = r.read<int>('node'), kind = r.read<String>('kind');
      final docSourceAddedAt = r.readNullable<int>('doc_source_added_at');
      final cached = cache[id];
      final node =
          cached?.copyWith(
            libraryType: r.read<String>('shelf'),
            sourceAddedAt: Value(_mergeSourceAddedAt(cached.sourceAddedAt, docSourceAddedAt)),
          ) ??
          _node(
            r.read<int>('rid'),
            r.read<String>('wk'),
            kind,
            null,
            null,
            {},
            r.read<String>('shelf'),
            changedAt: r.readNullable<int>('doc_changed_at'),
            sourceAddedAt: docSourceAddedAt,
          );
      var count = r.read<int>('episodes'), watchedCount = 0;
      if (countsByShow[id] case final counts?) {
        if (count == 0) count = counts.read<int>('n');
        watchedCount = counts.read<int>('w');
      }
      result.add(
        LibraryItemView(item: node, state: states[id], episodeCount: count, watchedEpisodeCount: watchedCount),
      );
    }
    return LibraryPage(items: result, total: total);
  }
}
