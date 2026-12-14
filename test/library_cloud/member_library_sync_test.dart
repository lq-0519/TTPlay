import 'document_test_views.dart';
import 'dart:convert';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ttplay/database/app_database.dart';
import 'package:ttplay/library/library_account_state.dart';
import 'package:ttplay/library/deterministic_keys.dart';
import 'package:ttplay/library/library_repository.dart';
import 'package:ttplay/library/local_library_client.dart';
import 'package:ttplay/library_cloud/cloud_api_client.dart';
import 'package:ttplay/library_cloud/cloud_keyring.dart';
import 'package:ttplay/library_cloud/member_library_sync.dart';
import 'package:ttplay/library_cloud/member_sync_outbox.dart';
import 'package:ttplay/services/credential_vault.dart';
import 'package:ttplay/storage/drivers/oauth_drive_grant.dart';
import 'package:ttplay/storage/drivers/quark_pc_session.dart';
import 'package:ttplay/storage/mount_manager.dart';
import 'package:ttplay/storage/mount_registry.dart';
import 'package:ttplay/storage/storage_mount.dart';
import '../test_helpers/prefs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('SMB source identity includes share and login while fallback routes can change', () {
    const smb = StorageMount(
      id: 'a',
      kind: StorageKind.smb,
      displayName: 'NAS',
      config: {
        MountKeys.host: 'NAS',
        MountKeys.share: 'Films',
        MountKeys.username: 'alice',
        MountKeys.domain: 'office',
      },
    );
    String source(Map<String, Object?> changes) =>
        DeterministicKeys.deterministicSourceId(smb.copyWith(config: {...smb.config, ...changes}));
    expect(
      source({
        MountKeys.host: 'nas',
        MountKeys.fallbackUrls: ['route-b', 'route-c'],
        MountKeys.includePaths: ['/TV'],
      }),
      source({}),
    );
    for (final field in [MountKeys.host, MountKeys.share, MountKeys.username, MountKeys.domain]) {
      expect(source({field: 'other'}), isNot(source({})));
    }
  });
  test('Two devices restore encrypted sources, one movie with two files, and a single progress retry', () async {
    resetSharedPreferencesForTest();
    CredentialVault.resetKeyForTesting();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final server = <String, Map<String, dynamic>>{};
    var revision = 0, uploads = 0, filePosts = 0, offline = false;
    final methods = <String>[];
    final posted = <Map<String, dynamic>>[];
    final transport = MockClient((req) async {
      methods.add(req.method);
      Object result;
      if (req.url.path == '/api/v1/progress') {
        if (offline) return http.Response('{"code":1}', 503);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        posted.add(body);
        result = {
          'progress': {...body, 'updated_at': 50000, 'last_played_at': 40000},
        };
      } else if (req.method == 'GET') {
        final after = int.parse(req.url.queryParameters['after']!);
        result = {
          'items': server.values.where((r) => (r['revision'] as int) > after).toList()
            ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int)),
        };
      } else {
        expect(req.body, isNot(contains('private-password')));
        expect(req.body, isNot(contains('personal-folder')));
        expect(req.body, isNot(contains('pc-ticket-')));
        final acks = <Map<String, dynamic>>[];
        for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
          final id = '${record['kind']}:${record['key']}';
          final old = server[id];
          if (record['kind'] == 'media') filePosts++;
          if (record['kind'] == 'media') {
            expect(record['deleted'], isNot(true));
          }
          if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
            server[id] = {...record, 'revision': ++revision};
            uploads++;
          }
          acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
        }
        result = {'acks': acks};
      }
      return http.Response(jsonEncode({'code': 0, ...result as Map}), 200);
    });
    final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
    final key = Uint8List.fromList(List.filled(32, 12));
    Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> device(String id) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final mounts = MountManager(MountRegistry(db));
      await db.customStatement("INSERT INTO member_sync_active VALUES(1,'alice')");
      final sync = MemberLibrarySync(db, mounts, api, 'alice', id, key);
      addTearDown(() async {
        await sync.close();
        await mounts.dispose();
        await db.close();
      });
      return (db: db, mounts: mounts, sync: sync);
    }

    final a = await device('a'), b = await device('b');
    await a.mounts.registry.upsert(
      const StorageMount(
        id: 'dav',
        kind: StorageKind.webdav,
        displayName: 'NAS',
        config: {
          MountKeys.baseUrl: 'https://example.invalid/library',
          MountKeys.includePaths: ['/Films'],
        },
        secrets: {MountKeys.secretPassword: 'private-password'},
      ),
    );
    await a.mounts.registry.upsert(
      const StorageMount(
        id: 'disk',
        kind: StorageKind.local,
        displayName: 'Disk',
        config: {MountKeys.rootPath: 'C:/personal-folder'},
      ),
    );
    final repo = LibraryRepository(a.db);
    final movie = await repo.insertItem(
      LibraryItemsCompanion.insert(
        workKey: const Value('tmdb:movie:7'),
        kind: 'movie',
        libraryType: 'movie',
        tmdbId: const Value('7'),
        scrapedAt: const Value(1),
        locked: const Value(true),
        title: 'Test movie',
        sortTitle: 'test movie',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    for (final mount in ['dav', 'disk']) {
      final file = await repo.upsertFile(mountId: mount, path: '/Films/test.mkv', role: 'video', scanId: 1);
      await repo.assignFile(file, movie, locked: true);
    }
    final pendingFile = await repo.upsertFile(mountId: 'dav', path: '/Unmatched.mkv', role: 'video', scanId: 1);
    await repo.linkFile(pendingFile, movie);
    await a.sync.run();
    expect(methods.first, 'GET');
    expect(server.values.where((r) => r['kind'] == 'media'), hasLength(1));
    final initial = uploads;
    await a.sync.run();
    expect(uploads, initial);
    await b.sync.run();
    expect(uploads, initial);
    final remote = await b.mounts.registry.list();
    expect(remote, hasLength(2));
    expect(remote.firstWhere((m) => m.kind == StorageKind.webdav).secret(MountKeys.secretPassword), 'private-password');
    expect(remote.firstWhere((m) => m.kind == StorageKind.local).configString(MountKeys.rootPath), isNull);
    expect((await LibraryRepository(b.db).findByWorkKey('tmdb:movie:7'))!.locked, isTrue);
    expect(await documentFiles(b.db), hasLength(2));
    expect(await b.db.select(b.db.libraryFiles).get(), isEmpty);
    expect((await documentFiles(b.db)).every((f) => f.matchLocked), isTrue);
    final clientB = LocalLibraryClient(repository: LibraryRepository(b.db), mounts: b.mounts);
    final detail = await clientB.fetchItem('${(await LibraryRepository(b.db).findByWorkKey('tmdb:movie:7'))!.id}');
    expect(detail!.mediaVersions!.first.name, contains('NAS'));
    expect(detail.mediaVersions!.last.name, contains('其他设备'));
    clientB.close();
    final repoB = LibraryRepository(b.db);
    for (final shelf in [LibraryTypes.documentary, LibraryTypes.variety]) {
      await repo.setLibraryType(movie, shelf);
      final before = uploads;
      await a.sync.run();
      await b.sync.run();
      expect(uploads, before + 1);
      final page = await repoB.queryTitles(LibraryQuery(libraryType: shelf));
      expect(page.items.single.item.libraryType, shelf);
      expect(page.items.single.item.kind, LibraryKinds.movie);
      expect(await b.db.select(b.db.libraryFiles).get(), isEmpty);
    }
    final outbox = MemberSyncOutbox(a.db, api, 'alice');
    offline = true;
    await repo.setProgress(movie, positionMs: 20000);
    await repo.setProgress(movie, positionMs: 35000);
    await expectLater(outbox.drain(), throwsA(isA<CloudApiException>()));
    expect(await a.db.customSelect('SELECT * FROM member_sync_outbox').get(), hasLength(1));
    offline = false;
    await outbox.drain();
    await outbox.drain();
    expect(posted.single['position_ms'], 35000);
    expect(posted.single['mutation_id'], isNotEmpty);
    await b.db.transaction(() => LibraryAccountState(b.db).removeCloudCatalog());
    expect(await b.mounts.registry.list(), isEmpty);
    expect(await b.db.select(b.db.libraryItems).get(), isEmpty);
    await b.sync.run();
    expect(await documentFiles(b.db), hasLength(2));
    await repo.assignFile(pendingFile, movie);
    await a.sync.run();
    await b.sync.run();
    expect(await documentFiles(b.db), hasLength(3));
    await repo.setFileMatchState(pendingFile, 'unmatched');
    await a.sync.run();
    await b.sync.run();
    expect(await documentFiles(b.db), hasLength(3));
    final priorMounts = server.values.where((r) => r['kind'] == 'mount').length;
    for (final (client, localId, dirs) in [
      (a, 'qa', ['/Movies']),
      (b, 'qb', ['/Movies', '/TV']),
    ]) {
      final sessionJson = QuarkPcSession(
        ticket: 'pc-ticket-$localId',
        uid: 'verified-by-provider',
        nickname: 'Alice',
        device: QuarkPcDevice(utdid: 'utdid-$localId', machine: 'DESKTOP-${localId.toUpperCase()}'),
      ).serialize();
      await client.mounts.registry.upsert(
        StorageMount(
          id: localId,
          kind: StorageKind.quark,
          displayName: '夸克',
          config: {MountKeys.quarkMode: 'pc', MountKeys.includePaths: dirs},
          secrets: {'verifiedAccountUid': 'verified-by-provider', MountKeys.secretCookie: sessionJson},
        ),
      );
      final library = LibraryRepository(client.db);
      final video = await library.upsertFile(
        mountId: localId,
        path: '/Movies/same.mkv',
        remoteId: 'one-fid',
        role: 'video',
        scanId: 1,
      );
      await library.assignFile(video, (await LibraryRepository(client.db).findByWorkKey('tmdb:movie:7'))!.id);
      await client.sync.run();
    }
    final c = await device('c');
    await c.sync.run();
    expect(server.values.where((r) => r['kind'] == 'mount'), hasLength(priorMounts + 1));
    final drive = (await c.mounts.registry.list()).singleWhere((m) => m.kind == StorageKind.quark);
    expect(drive.configStringList(MountKeys.includePaths), ['/Movies', '/TV']);
    expect(drive.configString(MountKeys.quarkMode), 'pc');
    expect(drive.configString('linkedQuarkUid'), 'verified-by-provider');
    expect(drive.secret('verifiedAccountUid'), 'verified-by-provider');
    expect(QuarkPcSession.parse(drive.secret(MountKeys.secretCookie)!).uid, 'verified-by-provider');
    expect(QuarkPcSession.parse(drive.secret(MountKeys.secretCookie)!).ticket, isNotEmpty);
    expect((await documentFiles(c.db)).where((f) => f.remoteId == 'one-fid'), hasLength(1));
    // Even an unexpected media deletion in an incoming page cannot erase a previously seen file.
    final quarkFile = (await documentFiles(c.db)).singleWhere((f) => f.remoteId == 'one-fid');
    final serverKey = server.keys.singleWhere((k) => k.startsWith('media:'));
    final live = server[serverKey]!;
    server[serverKey] = {...live, 'revision': ++revision, 'deleted': true, 'ciphertext': null};
    await c.sync.run();
    expect((await documentFiles(c.db)).where((f) => f.remoteId == 'one-fid'), hasLength(1));
    expect((await c.db.customSelect('SELECT rev FROM member_sync_cursor').getSingle()).read<int>('rev'), revision);
    server[serverKey] = {...live, 'revision': ++revision};

    // Identical local mount IDs and file names on different devices remain separate copies.
    await b.mounts.registry.upsert(
      const StorageMount(
        id: 'disk',
        kind: StorageKind.local,
        displayName: 'Disk',
        config: {MountKeys.rootPath: 'C:/personal-folder'},
      ),
    );
    final bRepo = LibraryRepository(b.db);
    final secondDiskFile = await bRepo.upsertFile(mountId: 'disk', path: '/Films/test.mkv', role: 'video', scanId: 1);
    await bRepo.assignFile(secondDiskFile, (await LibraryRepository(b.db).findByWorkKey('tmdb:movie:7'))!.id);
    await b.sync.run();
    await c.sync.run();
    final copies = (await c.mounts.registry.list()).where((m) => m.kind == StorageKind.local);
    expect(copies.map((m) => m.configString('originDevice')).toSet(), {'a', 'b'});
    final ids = copies.map((m) => m.id).toSet();
    final aliases = (await documentFiles(c.db)).where((f) => ids.contains(f.mountId)).map((f) => f.path).toSet();
    expect(aliases, hasLength(2));
    expect(aliases.every((p) => RegExp(r'^/device-file-[0-9a-f]{64}$').hasMatch(p)), isTrue);

    // An independently added mount finds the same file after its account copy was already visible.
    await c.mounts.registry.upsert(
      StorageMount(
        id: 'qc',
        kind: StorageKind.quark,
        displayName: '夸克',
        config: {
          MountKeys.includePaths: ['/Movies'],
        },
        secrets: {'verifiedAccountUid': 'verified-by-provider'},
      ),
    );
    final cRepo = LibraryRepository(c.db);
    final observed = await cRepo.upsertFile(
      mountId: 'qc',
      path: quarkFile.path,
      remoteId: 'one-fid',
      role: 'video',
      scanId: 1,
    );
    await cRepo.assignFile(observed, quarkFile.itemId!);
    final beforeObservation = filePosts;
    await c.sync.run();
    expect(filePosts, beforeObservation);
    final onlyCopy = (await documentFiles(c.db)).singleWhere((f) => f.remoteId == 'one-fid');
    expect((onlyCopy.mountId, onlyCopy.id), ('qc', observed));
    // Two overlapping local mounts discover the same fid before either has synced.
    final automatic = await cRepo.insertItem(
      LibraryItemsCompanion.insert(
        kind: 'movie',
        libraryType: 'movie',
        workKey: const Value('tmdb:movie:77'),
        tmdbId: const Value('77'),
        title: 'Automatic',
        sortTitle: 'automatic',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final alternate = await cRepo.insertItem(
      LibraryItemsCompanion.insert(
        kind: 'movie',
        libraryType: 'movie',
        workKey: const Value('tmdb:movie:88'),
        tmdbId: const Value('88'),
        title: 'Other',
        sortTitle: 'other',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final secondMount = (await c.mounts.registry.get('qc'))!;
    await c.mounts.registry.upsert(
      StorageMount(
        id: 'qc2',
        kind: StorageKind.quark,
        displayName: 'Other root',
        config: {MountKeys.rootFolderId: 'nested'},
        secrets: secondMount.secrets,
      ),
    );
    for (final (mount, target, manual) in [('qc', automatic, false), ('qc2', alternate, true)]) {
      final f = await cRepo.upsertFile(
        mountId: mount,
        path: '/two-roots.mkv',
        remoteId: 'two-roots',
        role: 'video',
        scanId: 2,
      );
      await cRepo.assignFile(f, target, locked: manual);
    }
    await c.sync.run();
    await a.sync.run();
    final copy = (await documentFiles(a.db)).singleWhere((f) => f.remoteId == 'two-roots');
    expect((copy.workKey, copy.matchLocked), ('tmdb:movie:88', true));
    final docs = await a.db.customSelect("SELECT document FROM library_items WHERE server_revision>0").get();
    expect(docs.where((r) => r.read<String>('document').contains('two-roots')), hasLength(1));
  });

  test('Upgrading a synced nfo: work to douban: clears the old cloud record even when unlocked', () async {
    resetSharedPreferencesForTest();
    CredentialVault.resetKeyForTesting();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final server = <String, Map<String, dynamic>>{};
    var revision = 0;
    final transport = MockClient((req) async {
      if (req.method == 'GET') {
        final after = int.parse(req.url.queryParameters['after']!);
        return http.Response(
          jsonEncode({
            'code': 0,
            'items': server.values.where((r) => (r['revision'] as int) > after).toList()
              ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int)),
          }),
          200,
        );
      }
      final acks = <Map<String, dynamic>>[];
      for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
        final id = '${record['kind']}:${record['key']}';
        final old = server[id];
        if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
          server[id] = {...record, 'revision': ++revision};
        }
        acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
      }
      return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
    });
    final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
    final key = Uint8List.fromList(List.filled(32, 15));

    Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> openDevice(String devId) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final mounts = MountManager(MountRegistry(db));
      await db.customStatement("INSERT INTO member_sync_active VALUES(1,'alice')");
      final sync = MemberLibrarySync(db, mounts, api, 'alice', devId, key);
      addTearDown(() async {
        await sync.close();
        await mounts.dispose();
        await db.close();
      });
      return (db: db, mounts: mounts, sync: sync);
    }

    final a = await openDevice('dev-a');
    final b = await openDevice('dev-b');
    await a.mounts.registry.upsert(const StorageMount(id: 'disk', kind: StorageKind.local, displayName: 'Disk'));
    final repoA = LibraryRepository(a.db);
    final movieId = await repoA.insertItem(
      LibraryItemsCompanion.insert(
        kind: 'movie',
        libraryType: 'movie',
        workKey: const Value('nfo:movie:空枪:2026'),
        doubanId: const Value('37508847'),
        metadataSource: const Value('douban'),
        title: '空枪',
        sortTitle: '空枪',
        locked: const Value(false),
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final fileId = await repoA.upsertFile(mountId: 'disk', path: '/kongqiang.mkv', role: 'video', scanId: 1);
    await repoA.assignFile(fileId, movieId, locked: false);
    await a.sync.run();
    await b.sync.run();
    expect(await LibraryRepository(b.db).documents.byKey('nfo:movie:空枪:2026'), isNotNull);

    // Migrate work_key from nfo: to douban: (mimicking repair_douban_work_keys.py).
    await repoA.updateItem(movieId, const LibraryItemsCompanion(workKey: Value('douban:movie:37508847')));
    await (a.db.update(
      a.db.libraryFiles,
    )..where((t) => t.id.equals(fileId))).write(const LibraryFilesCompanion(workKey: Value('douban:movie:37508847')));
    await a.sync.run();
    await b.sync.run();

    final repoB = LibraryRepository(b.db);
    final migratedDocs = await repoB.documents.titles(const LibraryQuery(libraryType: 'movie'), const {});
    expect(migratedDocs.items.map((e) => e.item.workKey).toList(), ['douban:movie:37508847']);
    final serverMediaRecords = server.values.where((r) => r['kind'] == 'media').toList();
    expect(serverMediaRecords.where((r) => (r['source_count'] as int) > 0), hasLength(1));
  });

  test(
    'Quark PC credentials sync across devices, refresh bidirectionally, keep distinct UIDs separate, and clear on logout',
    () async {
      resetSharedPreferencesForTest();
      CredentialVault.resetKeyForTesting();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final server = <String, Map<String, dynamic>>{};
      var revision = 0;
      final transport = MockClient((req) async {
        if (req.method == 'GET') {
          final after = int.parse(req.url.queryParameters['after']!);
          return http.Response(
            jsonEncode({
              'code': 0,
              'items': server.values.where((r) => (r['revision'] as int) > after).toList()
                ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int)),
            }),
            200,
          );
        }
        expect(req.body, isNot(contains('pc-ticket-')));
        final acks = <Map<String, dynamic>>[];
        for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
          final id = '${record['kind']}:${record['key']}';
          final old = server[id];
          if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
            server[id] = {...record, 'revision': ++revision};
          }
          acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
        }
        return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
      });
      final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
      final key = Uint8List.fromList(List.filled(32, 19));

      Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> openDevice(String devId) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final mounts = MountManager(MountRegistry(db));
        await db.customStatement("INSERT INTO member_sync_active VALUES(1,'alice')");
        final sync = MemberLibrarySync(db, mounts, api, 'alice', devId, key);
        addTearDown(() async {
          await sync.close();
          await mounts.dispose();
          await db.close();
        });
        return (db: db, mounts: mounts, sync: sync);
      }

      final a = await openDevice('dev-a');
      final b = await openDevice('dev-b');

      final sessionA1 = QuarkPcSession(
        ticket: 'pc-ticket-a1',
        uid: 'uid-111',
        nickname: 'UserOne',
        device: const QuarkPcDevice(utdid: 'utdid-1', machine: 'DESKTOP-ONE111'),
      ).serialize();
      await a.mounts.registry.upsert(
        StorageMount(
          id: 'quark_uid-111',
          kind: StorageKind.quark,
          displayName: '夸克一号',
          config: const {
            MountKeys.quarkMode: 'pc',
            MountKeys.includePaths: ['/Movies'],
          },
          secrets: {MountKeys.secretCookie: sessionA1},
        ),
      );
      await a.sync.run();
      await b.sync.run();

      final syncedB = (await b.mounts.registry.list()).single;
      expect(syncedB.id, startsWith('member:'));
      expect(syncedB.configString(MountKeys.quarkMode), 'pc');
      expect(syncedB.configString('linkedQuarkUid'), 'uid-111');
      expect(syncedB.secret('verifiedAccountUid'), 'uid-111');
      expect(QuarkPcSession.parse(syncedB.secret(MountKeys.secretCookie)!).ticket, 'pc-ticket-a1');

      // Refresh credential on device B and sync back to device A.
      final refreshedSession = QuarkPcSession(
        ticket: 'pc-ticket-refreshed',
        uid: 'uid-111',
        nickname: 'UserOne',
        device: const QuarkPcDevice(utdid: 'utdid-1', machine: 'DESKTOP-ONE111'),
      ).serialize();
      await b.mounts.registry.saveUserEdit(
        syncedB.copyWith(secrets: {MountKeys.secretCookie: refreshedSession, 'verifiedAccountUid': 'uid-111'}),
      );
      await b.sync.run();
      await a.sync.run();

      final updatedA = (await a.mounts.registry.get('quark_uid-111'))!;
      expect(QuarkPcSession.parse(updatedA.secret(MountKeys.secretCookie)!).ticket, 'pc-ticket-refreshed');

      // A second mount with a different Quark UID syncs independently.
      final sessionA2 = QuarkPcSession(
        ticket: 'pc-ticket-a2',
        uid: 'uid-222',
        nickname: 'UserTwo',
        device: const QuarkPcDevice(utdid: 'utdid-2', machine: 'DESKTOP-TWO222'),
      ).serialize();
      await a.mounts.registry.upsert(
        StorageMount(
          id: 'quark_uid-222',
          kind: StorageKind.quark,
          displayName: '夸克二号',
          config: const {
            MountKeys.quarkMode: 'pc',
            MountKeys.includePaths: ['/Anime'],
          },
          secrets: {MountKeys.secretCookie: sessionA2, 'verifiedAccountUid': 'uid-222'},
        ),
      );
      await a.sync.run();
      await b.sync.run();

      final mountsB = await b.mounts.registry.list();
      expect(mountsB, hasLength(2));
      expect(mountsB.map((m) => m.configString('linkedQuarkUid')), unorderedEquals(['uid-111', 'uid-222']));

      // Logout clears synced Quark credentials on device B.
      await b.db.transaction(() => LibraryAccountState(b.db).removeCloudCatalog());
      expect(await b.mounts.registry.list(), isEmpty);
    },
  );

  test(
    'Two devices E2EE-sync OAuth drive credentials without leaking tokens and propagate rotated refresh tokens',
    () async {
      resetSharedPreferencesForTest();
      CredentialVault.resetKeyForTesting();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final server = <String, Map<String, dynamic>>{};
      var revision = 0;
      final transport = MockClient((req) async {
        if (req.method == 'GET') {
          final after = int.parse(req.url.queryParameters['after']!);
          final items = server.values.where((r) => (r['revision'] as int) > after).toList()
            ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int));
          return http.Response(jsonEncode({'code': 0, 'items': items}), 200);
        }
        expect(req.body, isNot(contains('oauth-secret-access')));
        expect(req.body, isNot(contains('oauth-secret-refresh')));
        expect(req.body, isNot(contains('oauth-rotated-refresh')));
        final acks = <Map<String, dynamic>>[];
        for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
          final id = '${record['kind']}:${record['key']}';
          final old = server[id];
          if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
            server[id] = {...record, 'revision': ++revision};
          }
          acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
        }
        return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
      });

      final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
      final key = Uint8List.fromList(List.filled(32, 24));
      Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> device(String id) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final mounts = MountManager(MountRegistry(db));
        await db.customStatement("INSERT INTO member_sync_active VALUES(1,'bob')");
        final sync = MemberLibrarySync(db, mounts, api, 'bob', id, key);
        addTearDown(() async {
          await sync.close();
          await mounts.dispose();
          await db.close();
        });
        return (db: db, mounts: mounts, sync: sync);
      }

      final a = await device('dev-a'), b = await device('dev-b');
      final initialGrant = const OAuthDriveGrant(
        provider: '115',
        subject: 'uid-115',
        label: 'My 115',
        accessToken: 'oauth-secret-access',
        refreshToken: 'oauth-secret-refresh',
        expiresAt: 1999999999,
      );
      final mountA = StorageMount(
        id: 'drive_115_1',
        kind: StorageKind.oauthDrive,
        displayName: '115 网盘',
        config: const {
          MountKeys.driveProvider: '115',
          MountKeys.driveAccount: 'uid-115',
          MountKeys.driveAccountLabel: 'My 115',
          MountKeys.driveRoot: 'root',
          MountKeys.driveFolder: '/',
        },
        secrets: {MountKeys.secretOAuthGrant: initialGrant.toJsonString()},
      );
      await a.mounts.registry.upsert(mountA);
      await a.sync.run();
      await b.sync.run();

      final syncedB = (await b.mounts.registry.list()).single;
      expect(syncedB.id, startsWith('member:'));
      expect(syncedB.canScanOnDevice, isTrue);
      final parsedB = OAuthDriveGrant.tryParseJson(syncedB.secret(MountKeys.secretOAuthGrant));
      expect(parsedB, initialGrant);

      // Simulate token rotation on device B via updateSecret and verify A receives rotated tokens.
      final rotatedGrant = initialGrant.copyWith(
        accessToken: 'oauth-rotated-access',
        refreshToken: 'oauth-rotated-refresh',
      );
      await b.mounts.registry.updateSecret(syncedB.id, MountKeys.secretOAuthGrant, rotatedGrant.toJsonString());
      await b.sync.run();
      await a.sync.run();

      final updatedA = (await a.mounts.registry.get('drive_115_1'))!;
      final parsedA = OAuthDriveGrant.tryParseJson(updatedA.secret(MountKeys.secretOAuthGrant));
      expect(parsedA, rotatedGrant);

      // Two devices adding the same Quark FN account with different folders merge their includePaths.
      final fnGrant = const OAuthDriveGrant(
        provider: 'quark-fn',
        subject: 'fn-shared-uid',
        label: '老傅 FN',
        accessToken: 'fn-access-1',
        refreshToken: 'fn-refresh-1',
        expiresAt: 1999999999,
        fnClientId: 'fn-client',
        fnSignKey: 'fn-key',
      );
      await a.mounts.registry.upsert(
        StorageMount(
          id: 'quark_fn_fn-shared-uid',
          kind: StorageKind.oauthDrive,
          displayName: '夸克 FN',
          config: const {
            MountKeys.driveProvider: 'quark-fn',
            MountKeys.driveAccount: 'fn-shared-uid',
            MountKeys.driveAccountLabel: '老傅 FN',
            MountKeys.driveRoot: 'root',
            MountKeys.driveFolder: '/',
            MountKeys.includePaths: ['/Movies'],
          },
          secrets: {MountKeys.secretOAuthGrant: fnGrant.toJsonString()},
        ),
      );
      await b.mounts.registry.upsert(
        StorageMount(
          id: 'quark_fn_fn-shared-uid',
          kind: StorageKind.oauthDrive,
          displayName: '夸克 FN',
          config: const {
            MountKeys.driveProvider: 'quark-fn',
            MountKeys.driveAccount: 'fn-shared-uid',
            MountKeys.driveAccountLabel: '老傅 FN',
            MountKeys.driveRoot: 'root',
            MountKeys.driveFolder: '/',
            MountKeys.includePaths: ['/Anime'],
          },
          secrets: {MountKeys.secretOAuthGrant: fnGrant.toJsonString()},
        ),
      );
      await a.sync.run();
      await b.sync.run();
      await a.sync.run();

      final mergedA = (await a.mounts.registry.get('quark_fn_fn-shared-uid'))!;
      final mergedB = (await b.mounts.registry.get('quark_fn_fn-shared-uid'))!;
      expect(mergedA.configStringList(MountKeys.includePaths), ['/Anime', '/Movies']);
      expect(mergedB.configStringList(MountKeys.includePaths), ['/Anime', '/Movies']);
    },
  );

  test(
    'config reconciliation recovers skipped oauth_drive mounts, respects scope=config, and keeps unknown kind dirty',
    () async {
      resetSharedPreferencesForTest();
      CredentialVault.resetKeyForTesting();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final server = <String, Map<String, dynamic>>{};
      var revision = 0;
      final getQueries = <Map<String, String>>[];
      final transport = MockClient((req) async {
        if (req.method == 'GET') {
          getQueries.add(req.url.queryParameters);
          final after = int.parse(req.url.queryParameters['after']!);
          final scopeParam = req.url.queryParameters['scope'];
          final items =
              server.values
                  .where((r) => (r['revision'] as int) > after && (scopeParam != 'config' || r['kind'] != 'media'))
                  .toList()
                ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int));
          return http.Response(
            jsonEncode({'code': 0, if (scopeParam == 'config') 'scope': 'config', 'items': items, 'more': false}),
            200,
          );
        }
        final acks = <Map<String, dynamic>>[];
        for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
          final id = '${record['kind']}:${record['key']}';
          final old = server[id];
          if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
            server[id] = {...record, 'revision': ++revision};
          }
          acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
        }
        return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
      });

      final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
      final key = Uint8List.fromList(List.filled(32, 33));
      String hashKey(Object value) => CloudKeyring.computeIdentityKey(key, jsonEncode(['carol', value]));
      Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> device(String id) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final mounts = MountManager(MountRegistry(db));
        await db.customStatement("INSERT INTO member_sync_active VALUES(1,'carol')");
        final sync = MemberLibrarySync(db, mounts, api, 'carol', id, key);
        addTearDown(() async {
          await sync.close();
          await mounts.dispose();
          await db.close();
        });
        return (db: db, mounts: mounts, sync: sync);
      }

      final a = await device('dev-a');
      final aliyunGrant = const OAuthDriveGrant(
        provider: 'aliyun',
        subject: 'ali-uid-1',
        label: 'My Aliyun',
        accessToken: 'ali-access',
        refreshToken: 'ali-refresh',
        expiresAt: 1999999999,
      );
      await a.mounts.registry.upsert(
        StorageMount(
          id: 'drive_aliyun_ali_uid_1',
          kind: StorageKind.oauthDrive,
          displayName: '阿里云盘',
          config: const {
            MountKeys.driveProvider: 'aliyun',
            MountKeys.driveAccount: 'ali-uid-1',
            MountKeys.driveAccountLabel: 'My Aliyun',
            MountKeys.driveRoot: 'root',
            MountKeys.driveFolder: '/',
          },
          secrets: {MountKeys.secretOAuthGrant: aliyunGrant.toJsonString()},
        ),
      );
      await a.sync.run();

      // Add a media record with a higher revision than the config records.
      final mediaKey = hashKey(['media', 'tmdb:movie:555']);
      final mediaPayload = {
        'media_id': 'tmdb:movie:555',
        'library_type': 'movie',
        'sources': {
          'f1': {'range': 'r', 'path': '/movie.mkv'},
        },
      };
      server['media:$mediaKey'] = {
        'kind': 'media',
        'key': mediaKey,
        'digest': hashKey(['media', mediaKey, mediaPayload]),
        'revision': ++revision,
        'ciphertext': await CloudKeyring.encryptCredentialJson(
          masterKey: key,
          payload: mediaPayload,
          aad: 'account-library:v1:carol:media:$mediaKey',
          compressed: true,
        ),
      };
      final cursorAfterMedia = revision;

      // 1) Simulate device B after upgrading from an older version:
      //    config records were cached with dirty=0 and cursor caught up to latest,
      //    but no `member:*` mount was ever created for the oauth_drive range.
      final b = await device('dev-b');
      for (final rec in server.values.where((r) => r['kind'] != 'media')) {
        await b.db.customStatement(
          'INSERT INTO member_sync_records(scope,kind,k,rev,body,local_digest,dirty) VALUES(?,?,?,?,?,?,0)',
          ['carol', rec['kind'], rec['key'], rec['revision'], rec['ciphertext'], rec['digest']],
        );
      }
      await b.db.customStatement('INSERT INTO member_sync_cursor VALUES(?,?)', ['carol', cursorAfterMedia]);

      await b.sync.run();
      expect(b.sync.changed, isTrue);
      final recovered = await b.mounts.registry.list();
      expect(recovered, hasLength(1));
      expect(recovered.single.kind, StorageKind.oauthDrive);
      expect(recovered.single.displayName, '阿里云盘');

      // 2) Device C already had cursor past mount records (e.g. cursor = cursorAfterMedia)
      //    and never cached the config rows: refreshConfig=true pulls after=0&scope=config,
      //    skips media, preserves cursor, recovers the mount, and is idempotent on repeat.
      final c = await device('dev-c');
      await c.db.customStatement('INSERT INTO member_sync_cursor VALUES(?,?)', ['carol', cursorAfterMedia]);
      getQueries.clear();

      await c.sync.run(refreshConfig: true);
      expect(c.sync.changed, isTrue);
      expect(
        getQueries.any((q) => q['after'] == '0' && q['scope'] == 'config'),
        isTrue,
        reason: 'refreshConfig should query ?after=0&scope=config',
      );
      final cCursor = (await c.db.customSelect('SELECT rev FROM member_sync_cursor').getSingle()).read<int>('rev');
      expect(cCursor, cursorAfterMedia);
      expect((await c.mounts.registry.list()).single.kind, StorageKind.oauthDrive);

      // Repeating refreshConfig=true with unchanged server state must be a no-op.
      await c.sync.run(refreshConfig: true);
      expect(c.sync.changed, isFalse);

      // 3) Future unknown StorageKind records stay dirty=1 so upgrading later can project them.
      final futSrcKey = hashKey(['source', 'future_drive_1']);
      final futRangeKey = hashKey(['range', futSrcKey, '/']);
      Future<void> putCfg(String kind, String k, Map<String, dynamic> payload) async {
        server['$kind:$k'] = {
          'kind': kind,
          'key': k,
          'digest': hashKey([kind, k, payload]),
          'revision': ++revision,
          'ciphertext': await CloudKeyring.encryptCredentialJson(
            masterKey: key,
            payload: payload,
            aad: 'account-library:v1:carol:$kind:$k',
          ),
        };
      }

      await putCfg('mount', futSrcKey, {'kind': 'future_drive', 'name': 'Future Drive'});
      await putCfg('range', futRangeKey, {'source': futSrcKey, 'kind': 'future_drive', 'config': {}});
      await putCfg('folder', hashKey(['folders', futRangeKey, 'dev-a']), {
        'range': futRangeKey,
        'includes': ['/'],
        'excludes': <String>[],
      });
      await putCfg('credential', futRangeKey, {'config': {}, 'secrets': {}});

      await c.sync.run();
      expect(c.sync.changed, isFalse);
      final dirtyUnknown = await c.db
          .customSelect("SELECT kind, k FROM member_sync_records WHERE scope='carol' AND dirty=1")
          .get();
      expect(dirtyUnknown, hasLength(4));
      await c.sync.run();
      expect(c.sync.changed, isFalse);
    },
  );

  test(
    'Recently Added across devices sorts by cloud file mtime/createdAt, updates on new episodes, and backfills legacy docs',
    () async {
      resetSharedPreferencesForTest();
      CredentialVault.resetKeyForTesting();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final server = <String, Map<String, dynamic>>{};
      var revision = 0;
      var mediaPosts = 0;

      final transport = MockClient((req) async {
        if (req.method == 'GET') {
          final after = int.parse(req.url.queryParameters['after'] ?? '0');
          return http.Response(
            jsonEncode({
              'code': 0,
              'items': server.values.where((r) => (r['revision'] as int) > after).toList()
                ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int)),
            }),
            200,
          );
        }
        final acks = <Map<String, dynamic>>[];
        for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
          final id = '${record['kind']}:${record['key']}';
          final old = server[id];
          if (record['kind'] == 'media') mediaPosts++;
          if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
            server[id] = {...record, 'revision': ++revision};
          }
          acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
        }
        return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
      });

      final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
      final key = Uint8List.fromList(List.filled(32, 21));
      Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> device(String id) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final mounts = MountManager(MountRegistry(db));
        await db.customStatement("INSERT INTO member_sync_active VALUES(1,'bob')");
        final sync = MemberLibrarySync(db, mounts, api, 'bob', id, key);
        addTearDown(() async {
          await sync.close();
          await mounts.dispose();
          await db.close();
        });
        return (db: db, mounts: mounts, sync: sync);
      }

      final a = await device('dev-a');
      final b = await device('dev-b');
      await a.mounts.registry.upsert(
        const StorageMount(
          id: 'dav',
          kind: StorageKind.webdav,
          displayName: 'Cloud Drive',
          config: {MountKeys.baseUrl: 'https://cloud.invalid/dav'},
          secrets: {MountKeys.secretPassword: 'pw'},
        ),
      );

      final repoA = LibraryRepository(a.db);
      final repoB = LibraryRepository(b.db);

      // Insert in reverse order of cloud file time so doc changed_at order != file time order.
      final movieNew = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:movie:101'),
          kind: 'movie',
          libraryType: 'movie',
          tmdbId: const Value('101'),
          scrapedAt: const Value(1),
          title: 'Newer File Movie',
          sortTitle: 'newer file movie',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final showMid = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:202'),
          kind: 'show',
          libraryType: 'show',
          tmdbId: const Value('202'),
          scrapedAt: const Value(1),
          title: 'Mid Show',
          sortTitle: 'mid show',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final season1 = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:202:s1'),
          kind: 'season',
          libraryType: 'show',
          parentId: Value(showMid),
          showId: Value(showMid),
          seasonNumber: const Value(1),
          title: 'Season 1',
          sortTitle: 'season 1',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final ep1 = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:202:s1:e1'),
          kind: 'episode',
          libraryType: 'show',
          parentId: Value(season1),
          showId: Value(showMid),
          seasonNumber: const Value(1),
          episodeNumber: const Value(1),
          title: 'Episode 1',
          sortTitle: 'episode 1',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final movieOld = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:movie:103'),
          kind: 'movie',
          libraryType: 'movie',
          tmdbId: const Value('103'),
          scrapedAt: const Value(1),
          title: 'Older Created Movie',
          sortTitle: 'older created movie',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final movieUntimed = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:movie:104'),
          kind: 'movie',
          libraryType: 'movie',
          tmdbId: const Value('104'),
          scrapedAt: const Value(1),
          title: 'Untimed Movie',
          sortTitle: 'untimed movie',
          addedAt: 1,
          updatedAt: 1,
        ),
      );

      // Assign files in opposite order: newer file first (earlier changed_at), older/untimed later (newer changed_at).
      final fNew = await repoA.upsertFile(
        mountId: 'dav',
        path: '/Movies/newer.mkv',
        role: 'video',
        scanId: 1,
        modifiedAt: 9000000,
      );
      await repoA.assignFile(fNew, movieNew);

      final fEp1 = await repoA.upsertFile(
        mountId: 'dav',
        path: '/Shows/S01E01.mkv',
        role: 'video',
        scanId: 1,
        modifiedAt: 5000000,
      );
      await repoA.assignFile(fEp1, ep1);

      final fOld = await repoA.upsertFile(
        mountId: 'dav',
        path: '/Movies/older.mkv',
        role: 'video',
        scanId: 1,
        sourceCreatedAt: 2000000,
      );
      await repoA.assignFile(fOld, movieOld);

      final fUntimed = await repoA.upsertFile(mountId: 'dav', path: '/Movies/untimed.mkv', role: 'video', scanId: 1);
      await repoA.assignFile(fUntimed, movieUntimed);

      await a.sync.run();
      await b.sync.run();

      // Before anchoring on B: recentlyAdded sorts by doc_source_added_at.
      expect((await repoB.recentlyAdded()).map((v) => (v.item.workKey, v.item.sourceAddedAt)), [
        ('tmdb:movie:101', 9000000),
        ('tmdb:show:202', 5000000),
        ('tmdb:movie:103', 2000000),
        ('tmdb:movie:104', 0),
      ]);

      final clientB = LocalLibraryClient(repository: repoB, mounts: b.mounts);
      addTearDown(clientB.close);
      final hubsBeforeAnchor = await clientB.fetchGlobalHubs(includePlaybackHubs: false);
      expect(hubsBeforeAnchor.first.items.map((i) => (i.id, i.addedAt)), [
        ('${(await repoB.documents.byKey('tmdb:movie:101'))!.item.id}', 9000),
        ('${(await repoB.documents.byKey('tmdb:show:202'))!.item.id}', 5000),
        ('${(await repoB.documents.byKey('tmdb:movie:103'))!.item.id}', 2000),
        ('${(await repoB.documents.byKey('tmdb:movie:104'))!.item.id}', null),
      ]);

      // Anchor on B (as poster hydration does), then verify order & sourceAddedAt stay intact.
      for (final wk in ['tmdb:movie:101', 'tmdb:show:202', 'tmdb:movie:103', 'tmdb:movie:104']) {
        final item = (await repoB.documents.byKey(wk))!.item;
        await repoB.documents.anchor(item.id);
      }
      expect((await repoB.recentlyAdded()).map((v) => (v.item.workKey, v.item.sourceAddedAt)), [
        ('tmdb:movie:101', 9000000),
        ('tmdb:show:202', 5000000),
        ('tmdb:movie:103', 2000000),
        ('tmdb:movie:104', 0),
      ]);

      // Add a newer episode on A and sync: already-anchored show on B must update sourceAddedAt and move to #1.
      final ep2 = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:202:s1:e2'),
          kind: 'episode',
          libraryType: 'show',
          parentId: Value(season1),
          showId: Value(showMid),
          seasonNumber: const Value(1),
          episodeNumber: const Value(2),
          title: 'Episode 2',
          sortTitle: 'episode 2',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final fEp2 = await repoA.upsertFile(
        mountId: 'dav',
        path: '/Shows/S01E02.mkv',
        role: 'video',
        scanId: 2,
        modifiedAt: 12000000,
      );
      await repoA.assignFile(fEp2, ep2);
      await a.sync.run();
      await b.sync.run();

      expect((await repoB.recentlyAdded()).map((v) => (v.item.workKey, v.item.sourceAddedAt)), [
        ('tmdb:show:202', 12000000),
        ('tmdb:movie:101', 9000000),
        ('tmdb:movie:103', 2000000),
        ('tmdb:movie:104', 0),
      ]);

      // Updating modified_at on an existing matched file (e.g., after OAuth drive rescan) propagates to B.
      await repoA.upsertFile(mountId: 'dav', path: '/Movies/older.mkv', role: 'video', scanId: 3, modifiedAt: 15000000);
      await a.sync.run();
      await b.sync.run();
      expect((await repoB.recentlyAdded()).map((v) => (v.item.workKey, v.item.sourceAddedAt)), [
        ('tmdb:movie:103', 15000000),
        ('tmdb:show:202', 12000000),
        ('tmdb:movie:101', 9000000),
        ('tmdb:movie:104', 0),
      ]);

      // Repeat runs must not re-upload anything.
      final postsBeforeIdle = mediaPosts;
      await a.sync.run();
      await b.sync.run();
      expect(mediaPosts, postsBeforeIdle);
    },
  );

  test('Legacy synced media documents missing source_added_at backfill mtime once with zero repeat uploads', () async {
    resetSharedPreferencesForTest();
    CredentialVault.resetKeyForTesting();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final server = <String, Map<String, dynamic>>{};
    var revision = 0;
    var mediaPosts = 0;

    final transport = MockClient((req) async {
      if (req.method == 'GET') {
        final after = int.parse(req.url.queryParameters['after'] ?? '0');
        return http.Response(
          jsonEncode({
            'code': 0,
            'items': server.values.where((r) => (r['revision'] as int) > after).toList()
              ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int)),
          }),
          200,
        );
      }
      final acks = <Map<String, dynamic>>[];
      for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
        final id = '${record['kind']}:${record['key']}';
        final old = server[id];
        if (record['kind'] == 'media') mediaPosts++;
        if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
          server[id] = {...record, 'revision': ++revision};
        }
        acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
      }
      return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
    });

    final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
    final key = Uint8List.fromList(List.filled(32, 29));
    String hashKey(Object value) => CloudKeyring.computeIdentityKey(key, jsonEncode(['legacy', value]));

    Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> device(String id) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final mounts = MountManager(MountRegistry(db));
      await db.customStatement("INSERT INTO member_sync_active VALUES(1,'legacy')");
      final sync = MemberLibrarySync(db, mounts, api, 'legacy', id, key);
      addTearDown(() async {
        await sync.close();
        await mounts.dispose();
        await db.close();
      });
      return (db: db, mounts: mounts, sync: sync);
    }

    final a = await device('dev-a');
    final b = await device('dev-b');
    await a.mounts.registry.upsert(
      const StorageMount(
        id: 'dav',
        kind: StorageKind.webdav,
        displayName: 'Legacy NAS',
        config: {MountKeys.baseUrl: 'https://legacy.invalid/dav'},
        secrets: {MountKeys.secretPassword: 'pw'},
      ),
    );
    await a.sync.run();

    final repoA = LibraryRepository(a.db);
    final showId = await repoA.insertItem(
      LibraryItemsCompanion.insert(
        workKey: const Value('tmdb:show:777'),
        kind: 'show',
        libraryType: 'show',
        tmdbId: const Value('777'),
        scrapedAt: const Value(1),
        title: 'Legacy Show',
        sortTitle: 'legacy show',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final seasonId = await repoA.insertItem(
      LibraryItemsCompanion.insert(
        workKey: const Value('tmdb:show:777:s1'),
        kind: 'season',
        libraryType: 'show',
        parentId: Value(showId),
        showId: Value(showId),
        seasonNumber: const Value(1),
        title: 'Season 1',
        sortTitle: 'season 1',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final ep1 = await repoA.insertItem(
      LibraryItemsCompanion.insert(
        workKey: const Value('tmdb:show:777:s1:e1'),
        kind: 'episode',
        libraryType: 'show',
        parentId: Value(seasonId),
        showId: Value(showId),
        seasonNumber: const Value(1),
        episodeNumber: const Value(1),
        title: 'Ep 1',
        sortTitle: 'ep 1',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final ep2 = await repoA.insertItem(
      LibraryItemsCompanion.insert(
        workKey: const Value('tmdb:show:777:s1:e2'),
        kind: 'episode',
        libraryType: 'show',
        parentId: Value(seasonId),
        showId: Value(showId),
        seasonNumber: const Value(1),
        episodeNumber: const Value(2),
        title: 'Ep 2',
        sortTitle: 'ep 2',
        addedAt: 1,
        updatedAt: 1,
      ),
    );
    final f1 = await repoA.upsertFile(
      mountId: 'dav',
      path: '/Show/E01.mkv',
      role: 'video',
      scanId: 1,
      modifiedAt: 2000,
    );
    await repoA.assignFile(f1, ep1);
    final f2 = await repoA.upsertFile(
      mountId: 'dav',
      path: '/Show/E02.mkv',
      role: 'video',
      scanId: 1,
      modifiedAt: 5000,
    );
    await repoA.assignFile(f2, ep2);

    // Simulate pre-fix state: server & local snapshot/observed lack mtime & source_added_at, sync_mark is NULL.
    final ownerRow =
        (await a.db.customSelect("SELECT source_key, range_key FROM member_mount_owners WHERE local_id='dav'").get())
            .single;
    final rangeKey = ownerRow.read<String>('range_key');
    final sourceKey = ownerRow.read<String>('source_key');
    final fid1 = DeterministicKeys.generateFileId(sourceId: sourceKey, mountRelativePath: '');
    final fKey1 = CloudKeyring.computeIdentityKey(
      key,
      jsonEncode([
        'legacy',
        [
          'file',
          sourceKey,
          [rangeKey, '/Show/E01.mkv'],
        ],
      ]),
    );
    final fKey2 = CloudKeyring.computeIdentityKey(
      key,
      jsonEncode([
        'legacy',
        [
          'file',
          sourceKey,
          [rangeKey, '/Show/E02.mkv'],
        ],
      ]),
    );
    expect(fid1, isNotEmpty);

    final legacyPayload = {
      'media_id': 'tmdb:show:777',
      'changed_at': 99999999,
      'library_type': 'show',
      'seasons': {
        '1': {
          '1': {
            fKey1: {'range': rangeKey, 'path': '/Show/E01.mkv'},
          },
          '2': {
            fKey2: {'range': rangeKey, 'path': '/Show/E02.mkv'},
          },
        },
      },
    };
    final mediaKey = hashKey(['media', 'tmdb:show:777']);
    server['media:$mediaKey'] = {
      'kind': 'media',
      'key': mediaKey,
      'digest': hashKey(['media', mediaKey, legacyPayload]),
      'revision': ++revision,
      'ciphertext': await CloudKeyring.encryptCredentialJson(
        masterKey: key,
        payload: legacyPayload,
        aad: 'account-library:v1:legacy:media:$mediaKey',
        compressed: true,
      ),
    };
    await a.db.customStatement(
      '''INSERT INTO library_items(scope,media_id,snapshot,overlay,pending,sync_mark,server_revision,episode_count,source_count)
         VALUES('legacy','tmdb:show:777',?,'{}','{}',NULL,?,2,2)
         ON CONFLICT(scope,media_id) DO UPDATE SET
           snapshot=excluded.snapshot,overlay='{}',pending='{}',sync_mark=NULL,server_revision=excluded.server_revision''',
      [jsonEncode(legacyPayload), revision],
    );
    await a.db.customStatement('INSERT OR REPLACE INTO member_sync_cursor VALUES(?,?)', ['legacy', revision]);
    for (final (localId, fKey, ep, path) in [(f1, fKey1, 1, '/Show/E01.mkv'), (f2, fKey2, 2, '/Show/E02.mkv')]) {
      final oldFacts = {'range': rangeKey, 'path': path};
      final oldSrc = {...oldFacts, 'season': 1, 'episode': ep};
      await a.db.customStatement(
        'INSERT OR REPLACE INTO member_media_links(scope,fid,media_id,source,match_rev,needs_apply) VALUES(?,?,?,?,?,0)',
        ['legacy', fKey, 'tmdb:show:777', jsonEncode(oldSrc), revision],
      );
      await a.db.customStatement(
        'INSERT OR REPLACE INTO member_media_observed(scope,local_file,fid,match_rev,facts,origin) VALUES(?,?,?,?,?,?)',
        ['legacy', localId, fKey, revision, jsonEncode(oldFacts), jsonEncode({})],
      );
    }

    // Running sync on A should backfill both episodes' mtimes + source_added_at=5000 in one pass.
    await a.sync.run();
    expect(mediaPosts, 1);

    await b.sync.run();
    final repoB = LibraryRepository(b.db);
    final recentB = await repoB.recentlyAdded();
    expect(recentB.single.item.workKey, 'tmdb:show:777');
    expect(recentB.single.item.sourceAddedAt, 5000);

    // Second run must be completely idle (zero uploads).
    await a.sync.run();
    await b.sync.run();
    expect(mediaPosts, 1);
  });

  test(
    'Unlocked renamed Quark episode moves to new episode in cloud document and heals stale path/episode mismatches',
    () async {
      resetSharedPreferencesForTest();
      CredentialVault.resetKeyForTesting();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final server = <String, Map<String, dynamic>>{};
      var revision = 0;
      var mediaPosts = 0;

      final transport = MockClient((req) async {
        if (req.method == 'GET') {
          final after = int.parse(req.url.queryParameters['after'] ?? '0');
          return http.Response(
            jsonEncode({
              'code': 0,
              'items': server.values.where((r) => (r['revision'] as int) > after).toList()
                ..sort((a, b) => (a['revision'] as int).compareTo(b['revision'] as int)),
            }),
            200,
          );
        }
        final acks = <Map<String, dynamic>>[];
        for (final record in (jsonDecode(req.body)['items'] as List).cast<Map<String, dynamic>>()) {
          final id = '${record['kind']}:${record['key']}';
          final old = server[id];
          if (record['kind'] == 'media') mediaPosts++;
          if (old?['digest'] != record['digest'] && (old?['revision'] ?? 0) == record['revision']) {
            server[id] = {...record, 'revision': ++revision};
          }
          acks.add({'revision': server[id]!['revision'], 'applied': server[id]!['digest'] == record['digest']});
        }
        return http.Response(jsonEncode({'code': 0, 'acks': acks}), 200);
      });

      final api = CloudApiClient(baseUrl: 'http://test.invalid', accessToken: 'token', httpClient: transport);
      final key = Uint8List.fromList(List.filled(32, 31));
      Future<({AppDatabase db, MountManager mounts, MemberLibrarySync sync})> device(String id) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final mounts = MountManager(MountRegistry(db));
        await db.customStatement("INSERT INTO member_sync_active VALUES(1,'alice')");
        final sync = MemberLibrarySync(db, mounts, api, 'alice', id, key);
        addTearDown(() async {
          await sync.close();
          await mounts.dispose();
          await db.close();
        });
        return (db: db, mounts: mounts, sync: sync);
      }

      final a = await device('dev-a');
      final b = await device('dev-b');
      final c = await device('dev-c');

      final session = QuarkPcSession(
        ticket: 'pc-ticket-q',
        uid: 'uid-q1',
        nickname: 'Alice',
        device: const QuarkPcDevice(utdid: 'utdid-q', machine: 'DESKTOP-Q'),
      ).serialize();
      await a.mounts.registry.upsert(
        StorageMount(
          id: 'quark_uid_q1',
          kind: StorageKind.quark,
          displayName: '夸克',
          config: const {
            MountKeys.quarkMode: 'pc',
            MountKeys.includePaths: ['/电影电视剧'],
          },
          secrets: {'verifiedAccountUid': 'uid-q1', MountKeys.secretCookie: session},
        ),
      );
      await b.mounts.registry.upsert(
        StorageMount(
          id: 'quark_uid_q1',
          kind: StorageKind.quark,
          displayName: '夸克',
          config: const {
            MountKeys.quarkMode: 'pc',
            MountKeys.includePaths: ['/电影电视剧'],
          },
          secrets: {'verifiedAccountUid': 'uid-q1', MountKeys.secretCookie: session},
        ),
      );

      final repoA = LibraryRepository(a.db);
      final showA = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:231620'),
          kind: 'show',
          libraryType: 'variety',
          tmdbId: const Value('231620'),
          scrapedAt: const Value(1),
          title: '现在就出发',
          sortTitle: '现在就出发',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final s4A = await repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:231620:s4'),
          kind: 'season',
          libraryType: 'variety',
          parentId: Value(showA),
          showId: Value(showA),
          seasonNumber: const Value(4),
          title: 'Season 4',
          sortTitle: 'season 4',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      Future<int> addEpA(int ep) => repoA.insertItem(
        LibraryItemsCompanion.insert(
          workKey: Value('tmdb:show:231620:s4:e$ep'),
          kind: 'episode',
          libraryType: 'variety',
          parentId: Value(s4A),
          showId: Value(showA),
          seasonNumber: const Value(4),
          episodeNumber: Value(ep),
          title: 'Episode $ep',
          sortTitle: 'episode $ep',
          addedAt: 1,
          updatedAt: 1,
        ),
      );

      final ep10A = await addEpA(10);
      final ep19A = await addEpA(19);
      final f10 = await repoA.upsertFile(
        mountId: 'quark_uid_q1',
        path: '/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 - S04E10 - 第 10 期.mkv',
        remoteId: 'rid-10',
        role: 'video',
        scanId: 1,
        modifiedAt: 1000,
      );
      await repoA.assignFile(f10, ep10A);
      final f19 = await repoA.upsertFile(
        mountId: 'quark_uid_q1',
        path: '/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 第10期上.mkv',
        remoteId: 'rid-19',
        role: 'video',
        scanId: 1,
        modifiedAt: 1000,
      );
      await repoA.assignFile(f19, ep10A);
      final f21 = await repoA.upsertFile(
        mountId: 'quark_uid_q1',
        path: '/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 第10期加更.mkv',
        remoteId: 'rid-21',
        role: 'video',
        scanId: 1,
        modifiedAt: 1000,
      );
      await repoA.assignFile(f21, ep10A, locked: true);

      await a.sync.run();
      await b.sync.run();

      // 1) Local rename on A moves unlocked rid-19 from S04E10 to S04E19, while locked rid-21 stays on S04E10
      //    (even if renamed on Quark, scanner preserves itemId for matchLocked files).
      await repoA.updateFile(
        f19,
        LibraryFilesCompanion(
          path: const Value('/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 - S04E19 - 第 19 期.mkv'),
          modifiedAt: const Value(2000),
          itemId: Value(ep19A),
        ),
      );
      await repoA.updateFile(
        f21,
        const LibraryFilesCompanion(
          path: Value('/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 - S04E21 - 第 21 期.mkv'),
          modifiedAt: Value(2000),
        ),
      );

      await a.sync.run();
      await b.sync.run();
      await c.sync.run();

      for (final d in [a, b, c]) {
        final docs = await documentFiles(d.db);
        final byRemote = {for (final f in docs) f.remoteId!: f};
        expect(byRemote['rid-10']!.syncEpisodeNumber, 10);
        expect(byRemote['rid-19']!.syncEpisodeNumber, 19);
        expect(byRemote['rid-21']!.syncEpisodeNumber, 10, reason: 'locked file keeps manual match');
        expect(byRemote['rid-21']!.matchLocked, isTrue);
        expect(byRemote['rid-21']!.path, endsWith('S04E21 - 第 21 期.mkv'));
      }

      final postsAfterRename = mediaPosts;
      await a.sync.run();
      await b.sync.run();
      await c.sync.run();
      expect(mediaPosts, postsAfterRename);

      // 2) Stale historical mismatch where cloud doc already has S04E22 path under episode 10 (unlocked).
      final f22 = await repoA.upsertFile(
        mountId: 'quark_uid_q1',
        path: '/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 - S04E22 - 第 22 期.mkv',
        remoteId: 'rid-22',
        role: 'video',
        scanId: 3,
        modifiedAt: 3000,
      );
      await repoA.assignFile(f22, ep10A);
      await a.sync.run();
      await b.sync.run();
      expect(
        (await documentFiles(b.db)).singleWhere((f) => f.remoteId == 'rid-22').syncEpisodeNumber,
        10,
        reason: 'simulate pre-fix cloud doc carrying S04E22 path under episode 10',
      );

      final ep22A = await addEpA(22);
      await repoA.updateFile(f22, LibraryFilesCompanion(itemId: Value(ep22A)));
      await a.sync.run();
      await b.sync.run();
      await c.sync.run();
      for (final d in [a, b, c]) {
        final synced22 = (await documentFiles(d.db)).singleWhere((f) => f.remoteId == 'rid-22');
        expect(synced22.syncEpisodeNumber, 22);
      }

      // 3) Cross-device newer rename: B observes newer mtime & renamed path for rid-19 (S04E23) without local prior observation.
      final repoB = LibraryRepository(b.db);
      final showB = (await repoB.findByWorkKey('tmdb:show:231620'))!;
      await repoB.documents.anchor(showB.id);
      final s4BId = await repoB.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:231620:s4'),
          kind: 'season',
          libraryType: 'variety',
          parentId: Value(showB.id),
          showId: Value(showB.id),
          seasonNumber: const Value(4),
          title: 'Season 4',
          sortTitle: 'season 4',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final ep23B = await repoB.insertItem(
        LibraryItemsCompanion.insert(
          workKey: const Value('tmdb:show:231620:s4:e23'),
          kind: 'episode',
          libraryType: 'variety',
          parentId: Value(s4BId),
          showId: Value(showB.id),
          seasonNumber: const Value(4),
          episodeNumber: const Value(23),
          title: 'Episode 23',
          sortTitle: 'episode 23',
          addedAt: 1,
          updatedAt: 1,
        ),
      );
      final f19B = await repoB.upsertFile(
        mountId: 'quark_uid_q1',
        path: '/电影电视剧/综艺/现在就出发 (2023)/Season 4/现在就出发 - S04E23 - 第 23 期.mkv',
        remoteId: 'rid-19',
        role: 'video',
        scanId: 4,
        modifiedAt: 4000,
      );
      await repoB.assignFile(f19B, ep23B);

      await b.sync.run();
      await a.sync.run();
      await c.sync.run();
      for (final d in [a, b, c]) {
        final synced19 = (await documentFiles(d.db)).singleWhere((f) => f.remoteId == 'rid-19');
        expect(synced19.syncEpisodeNumber, 23);
        expect(synced19.modifiedAt, 4000);
        if (d != a) {
          expect(synced19.path, endsWith('S04E23 - 第 23 期.mkv'));
        }
        final docRow = await d.db
            .customSelect("SELECT document FROM library_items WHERE media_id='tmdb:show:231620'")
            .getSingle();
        final doc = jsonDecode(docRow.read<String>('document')) as Map<String, dynamic>;
        final ep23Sources = ((doc['seasons'] as Map)['4'] as Map)['23'] as Map;
        expect((ep23Sources.values.single as Map)['path'], endsWith('S04E23 - 第 23 期.mkv'));
      }
    },
  );
}
