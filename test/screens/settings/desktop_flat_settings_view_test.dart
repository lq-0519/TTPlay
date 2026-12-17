import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:ttplay/connection/connection_registry.dart';
import 'package:ttplay/database/app_database.dart';
import 'package:ttplay/i18n/strings.g.dart';
import 'package:ttplay/media/media_library.dart';
import 'package:ttplay/profiles/active_profile_provider.dart';
import 'package:ttplay/profiles/plex_home_service.dart';
import 'package:ttplay/profiles/profile_connection_registry.dart';
import 'package:ttplay/profiles/profile_registry.dart';
import 'package:ttplay/providers/account_preferences_controller.dart';
import 'package:ttplay/providers/download_provider.dart';
import 'package:ttplay/providers/hidden_libraries_provider.dart';
import 'package:ttplay/providers/libraries_provider.dart';
import 'package:ttplay/providers/seerr_account_provider.dart';
import 'package:ttplay/providers/theme_provider.dart';
import 'package:ttplay/providers/trackers_provider.dart';
import 'package:ttplay/screens/settings/desktop_flat_settings_view.dart';
import 'package:ttplay/screens/settings/settings_screen.dart';
import 'package:ttplay/screens/settings/settings_utils.dart';
import 'package:ttplay/services/credential_vault.dart';
import 'package:ttplay/services/download_manager_service.dart';
import 'package:ttplay/services/download_storage_service.dart';
import 'package:ttplay/services/settings_service.dart' as app_settings;
import 'package:ttplay/services/storage_service.dart';
import 'package:ttplay/services/supporter/supporter_mode.dart';
import 'package:ttplay/services/supporter/supporter_service.dart';
import 'package:ttplay/session/app_session_controller.dart';
import 'package:ttplay/session/app_session_models.dart';
import 'package:ttplay/theme/mono_theme.dart';
import 'package:ttplay/utils/platform_detector.dart';
import 'package:ttplay/widgets/settings_section.dart';

import '../../test_helpers/io_fakes.dart';
import '../../test_helpers/prefs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late PathProviderPlatform originalPathProvider;
  late Directory temporaryDirectory;

  setUpAll(() async {
    originalPathProvider = PathProviderPlatform.instance;
    await LocaleSettings.setLocale(AppLocale.zh);
  });

  setUp(() async {
    resetSharedPreferencesForTest();
    CredentialVault.resetKeyForTesting();
    app_settings.SettingsService.resetForTesting();
    DownloadStorageService.resetForTesting();
    temporaryDirectory = await Directory.systemTemp.createTemp('plezy_desktop_flat_settings_test_');
    PathProviderPlatform.instance = FakePathProvider(temporaryDirectory);
    TvDetectionService.debugSetAppleTVOverride(false);
    PlatformDetector.debugSetIsDesktopOSOverride(true);
    await app_settings.SettingsService.getInstance();
  });

  tearDown(() async {
    TvDetectionService.debugSetAppleTVOverride(null);
    PlatformDetector.debugSetIsDesktopOSOverride(null);
    DownloadStorageService.resetForTesting();
    app_settings.SettingsService.resetForTesting();
    PathProviderPlatform.instance = originalPathProvider;
    if (temporaryDirectory.existsSync()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  testWidgets('renders wide desktop settings with left TOC sidebar and 8 vertical section anchors', (tester) async {
    final harness = await _pumpDesktopSettings(tester);
    addTearDown(() => harness.dispose(tester));

    expect(find.byType(DesktopFlatSettingsView), findsOneWidget);
    expect(find.byKey(const Key('desktop_settings_left_toc')), findsOneWidget);
    expect(find.byKey(const Key('desktop_settings_top_toolbar')), findsNothing);
    expect(find.widgetWithText(TextField, '过滤设置项…'), findsOneWidget);

    final tocRect = tester.getRect(find.byKey(const Key('desktop_settings_left_toc')));
    final contentRect = tester.getRect(find.text('账号与工作区概览'));
    expect(tocRect.right, lessThanOrEqualTo(contentRect.left));

    double prevDy = -1;
    for (final id in const [
      'account',
      'sources',
      'playback',
      'appearance',
      'scraper',
      'downloads',
      'diagnostics',
      'controls',
    ]) {
      final anchorFinder = find.byKey(Key('desktop_settings_toc_$id'));
      expect(anchorFinder, findsOneWidget, reason: 'missing TOC anchor: $id');
      final dy = tester.getTopLeft(anchorFinder).dy;
      expect(dy, greaterThan(prevDy));
      prevDy = dy;
    }

    await tester.tap(find.byKey(const Key('desktop_settings_toc_sources')));
    await tester.pumpAndSettle();
    expect(find.text('存储挂载（网盘 / NAS / 本地目录）'), findsOneWidget);
    expect(find.text('管理挂载'), findsOneWidget);
    expect(find.text('管理服务器'), findsOneWidget);
    expect(find.text('管理直播源'), findsOneWidget);
    expect(find.text('打开总览'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('filtering matches independent sources and server entries', (tester) async {
    final harness = await _pumpDesktopSettings(tester);
    addTearDown(() => harness.dispose(tester));

    final filterField = find.widgetWithText(TextField, '过滤设置项…');
    await tester.enterText(filterField, 'Emby');
    await tester.pumpAndSettle();

    expect(find.text('外部媒体服务器（Emby / Jellyfin）'), findsOneWidget);
    expect(find.text('管理服务器'), findsOneWidget);
    expect(find.text('账号与工作区概览'), findsNothing);
  });

  testWidgets('falls back to top toolbar when width is narrow', (tester) async {
    final harness = await _pumpDesktopSettings(tester, size: const Size(760, 800));
    addTearDown(() => harness.dispose(tester));

    expect(find.byKey(const Key('desktop_settings_left_toc')), findsNothing);
    expect(find.byKey(const Key('desktop_settings_top_toolbar')), findsOneWidget);
    expect(find.widgetWithText(TextField, '过滤设置项…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('docks left TOC flush left and centers content pane on ultrawide screens', (tester) async {
    final harness = await _pumpDesktopSettings(tester, size: const Size(1920, 1080));
    addTearDown(() => harness.dispose(tester));

    final viewRect = tester.getRect(find.byType(DesktopFlatSettingsView));
    final tocRect = tester.getRect(find.byKey(const Key('desktop_settings_left_toc')));
    final contentPaneFinder = find
        .ancestor(
          of: find.text('账号与工作区概览'),
          matching: find.byWidgetPredicate(
            (widget) => widget is ConstrainedBox && widget.constraints.maxWidth == 920,
          ),
        )
        .first;
    final contentRect = tester.getRect(contentPaneFinder);

    expect(tocRect.left, viewRect.left);
    expect(contentRect.left, greaterThan(tocRect.right));
    expect(contentRect.width, lessThanOrEqualTo(920.0));
    final rightPaneCenter = (tocRect.right + viewRect.right) / 2;
    expect((contentRect.center.dx - rightPaneCenter).abs(), lessThan(1.0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('filtering shows live match count and clearing restores sections', (tester) async {
    final harness = await _pumpDesktopSettings(tester);
    addTearDown(() => harness.dispose(tester));

    final filterField = find.widgetWithText(TextField, '过滤设置项…');
    await tester.enterText(filterField, '硬解');
    await tester.pumpAndSettle();

    expect(find.textContaining('找到 '), findsOneWidget);
    expect(find.text(t.settings.hardwareDecoding), findsOneWidget);
    expect(find.text('账号与工作区概览'), findsNothing);

    await tester.enterText(filterField, '');
    await tester.pumpAndSettle();

    expect(find.textContaining('找到 '), findsNothing);
    expect(find.text('账号与工作区概览'), findsOneWidget);
  });

  testWidgets('tapping whole-row toggle updates SettingsService', (tester) async {
    final harness = await _pumpDesktopSettings(tester);
    addTearDown(() => harness.dispose(tester));

    final before = app_settings.SettingsService.instance.read(app_settings.SettingsService.enableHardwareDecoding);

    final rowFinder = find.text(t.settings.hardwareDecoding);
    await tester.ensureVisible(rowFinder);
    await tester.pumpAndSettle();
    await tester.tap(rowFinder);
    await tester.pumpAndSettle();

    final after = app_settings.SettingsService.instance.read(app_settings.SettingsService.enableHardwareDecoding);
    expect(after, !before);
  });

  testWidgets('selecting inline theme pill updates ThemeProvider', (tester) async {
    final harness = await _pumpDesktopSettings(tester);
    addTearDown(() => harness.dispose(tester));

    final lightPill = find.text('清透浅色');
    await tester.ensureVisible(lightPill);
    await tester.pumpAndSettle();
    await tester.tap(lightPill);
    await tester.pumpAndSettle();

    expect(harness.theme.themeMode, app_settings.ThemeMode.light);
    expect(
      app_settings.SettingsService.instance.read(app_settings.SettingsService.themeMode),
      app_settings.ThemeMode.light,
    );
  });

  testWidgets('signing out of cloud account always asks for confirmation even with zero pending items', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final sessionController = AppSessionController(
      db: database,
      initialMode: AppLoginMode.selfHosted,
      initialSelfHostedSession: SelfHostedSession(
        serverUrl: 'http://198.51.100.10:8080',
        username: 'lin',
        nickname: '小林',
        accessToken: 'tok-1',
      ),
      httpClient: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(() async {
      sessionController.dispose();
      await database.close();
    });

    final harness = await _pumpDesktopSettings(tester, appSession: sessionController);
    addTearDown(() => harness.dispose(tester));

    final signOutButton = find.text('退出当前云账号');
    expect(signOutButton, findsOneWidget);

    await tester.tap(signOutButton);
    await tester.pumpAndSettle();

    expect(find.text('确认退出'), findsOneWidget);
    expect(find.text(t.common.cancel), findsOneWidget);
    expect(find.textContaining('确定要退出当前云账号「小林」吗'), findsOneWidget);

    await tester.tap(find.text(t.common.cancel));
    await tester.pumpAndSettle();
    expect(sessionController.selfHostedSession, isNotNull);

    await tester.tap(signOutButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认退出'));
    await tester.pumpAndSettle();
    expect(sessionController.selfHostedSession, isNull);
  });

  testWidgets('phone settings renders quick theme card with 4 pills and updates ThemeProvider', (tester) async {
    PlatformDetector.debugSetIsDesktopOSOverride(false);
    final harness = await _pumpDesktopSettings(
      tester,
      size: const Size(390, 844),
      platform: TargetPlatform.android,
    );
    addTearDown(() => harness.dispose(tester));

    expect(find.byType(DesktopFlatSettingsView), findsNothing);
    expect(find.byKey(const Key('phone_settings_quick_theme_card')), findsOneWidget);
    expect(find.text('纯黑'), findsOneWidget);
    expect(find.text('深色'), findsOneWidget);
    expect(find.text('浅色'), findsOneWidget);
    expect(find.text('系统'), findsOneWidget);

    await tester.tap(find.text('浅色'));
    await tester.pumpAndSettle();
    expect(harness.theme.themeMode, app_settings.ThemeMode.light);

    await tester.tap(find.text('纯黑'));
    await tester.pumpAndSettle();
    expect(harness.theme.themeMode, app_settings.ThemeMode.oled);
    expect(tester.takeException(), isNull);
  });

  testWidgets('confirmCloudAccountSignOut shows pending warning and sync-before-signout labels', (tester) async {
    bool? firstResult;
    bool? secondResult;

    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          theme: monoTheme(MonoPalette.dark),
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  TextButton(
                    onPressed: () async {
                      firstResult = await confirmCloudAccountSignOut(
                        context,
                        accountLabel: '小林',
                        pendingRecords: 3,
                        pendingMounts: 1,
                      );
                    },
                    child: const Text('open_pending'),
                  ),
                  TextButton(
                    onPressed: () async {
                      secondResult = await confirmCloudAccountSignOut(
                        context,
                        accountLabel: '小林',
                        pendingRecords: 3,
                        pendingMounts: 1,
                        syncBeforeSignOut: true,
                      );
                    },
                    child: const Text('open_sync'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open_pending'));
    await tester.pumpAndSettle();
    expect(find.textContaining('仍有 3 条个人记录与 1 个媒体源尚未同步'), findsOneWidget);
    expect(find.text('仍要退出'), findsOneWidget);
    await tester.tap(find.text('仍要退出'));
    await tester.pumpAndSettle();
    expect(firstResult, isTrue);

    await tester.tap(find.text('open_sync'));
    await tester.pumpAndSettle();
    expect(find.textContaining('将先尝试同步待传数据'), findsOneWidget);
    expect(find.text('同步并退出'), findsOneWidget);
    await tester.tap(find.text(t.common.cancel));
    await tester.pumpAndSettle();
    expect(secondResult, isFalse);
  });

  testWidgets('separates logs/debug section and renders desktop updates natively without SettingsGroup', (
    tester,
  ) async {
    final harness = await _pumpDesktopSettings(tester);
    addTearDown(() => harness.dispose(tester));

    expect(find.byType(SettingsGroup), findsNothing);

    await tester.tap(find.byKey(const Key('desktop_settings_toc_diagnostics')));
    await tester.pumpAndSettle();

    expect(find.text('日志与调试'), findsAtLeastNWidgets(1));
    expect(find.text(t.settings.viewLogs), findsAtLeastNWidgets(1));
    expect(find.text(t.settings.viewLogsDescription), findsOneWidget);
    expect(find.text(t.settings.debugLogging), findsOneWidget);
    expect(find.text(t.settings.crashReporting), findsOneWidget);
    expect(find.text(t.settings.autoHidePerformanceOverlay), findsOneWidget);

    await tester.tap(find.byKey(const Key('desktop_settings_toc_controls')));
    await tester.pumpAndSettle();

    expect(find.text('控制、更新与关于'), findsOneWidget);
    expect(find.text('缓存清理与重置'), findsOneWidget);
    expect(find.text(t.settings.checkForUpdates), findsAtLeastNWidgets(1));
    expect(find.text(t.settings.autoCheckUpdatesOnStartup), findsOneWidget);
    expect(find.byType(SettingsGroup), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

Future<_DesktopSettingsHarness> _pumpDesktopSettings(
  WidgetTester tester, {
  Size size = const Size(1280, 900),
  TargetPlatform platform = TargetPlatform.windows,
  AppSessionController? appSession,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final database = AppDatabase.forTesting(NativeDatabase.memory());
  final connections = ConnectionRegistry(database);
  final profileConnections = ProfileConnectionRegistry(database);
  final profiles = ProfileRegistry(database);
  final plexHome = PlexHomeService(
    connections: connections,
    profileConnections: profileConnections,
    plexHomeUserFetcher: (_) async => const [],
  );
  final activeProfile = ActiveProfileProvider(
    registry: profiles,
    plexHome: plexHome,
    connections: connections,
    profileConnections: profileConnections,
  );
  final libraries = _FixtureLibrariesProvider(const []);
  final hiddenLibraries = HiddenLibrariesProvider(storageService: _FakeHiddenLibrariesStorage());
  await hiddenLibraries.ensureInitialized();
  final supporter = SupporterService.forTesting(availability: SupporterAvailability.hidden);
  addTearDown(supporter.dispose);
  final theme = ThemeProvider(supporter: supporter);
  final trackers = TrackersProvider(httpClientFactory: () => FakeHttpClient(HttpStatus.ok, const <int>[]));
  final seerr = SeerrAccountProvider();
  final accountPreferences = AccountPreferencesController();
  final settingsService = app_settings.SettingsService.instance;
  final storageService = DownloadStorageService.instance;
  await tester.runAsync(() => storageService.initialize(settingsService));
  final downloadManager = DownloadManagerService(
    database: database,
    storageService: _WritableDownloadStorage(),
    clientResolver: (_, {clientScopeId}) => null,
    downloadsSupportedOverride: false,
  )..recoveryFuture = Future<void>.value();
  final downloadProvider = DownloadProvider.forTesting(downloadManager: downloadManager, database: database);

  final harness = _DesktopSettingsHarness(
    database: database,
    plexHome: plexHome,
    activeProfile: activeProfile,
    libraries: libraries,
    hiddenLibraries: hiddenLibraries,
    theme: theme,
    trackers: trackers,
    seerr: seerr,
    downloadManager: downloadManager,
    downloadProvider: downloadProvider,
    accountPreferences: accountPreferences,
  );

  await tester.pumpWidget(
    TranslationProvider(
      child: MultiProvider(
        providers: [
          if (appSession != null) ChangeNotifierProvider<AppSessionController>.value(value: appSession),
          ChangeNotifierProvider<ActiveProfileProvider>.value(value: activeProfile),
          ChangeNotifierProvider<LibrariesProvider>.value(value: libraries),
          ChangeNotifierProvider<HiddenLibrariesProvider>.value(value: hiddenLibraries),
          ChangeNotifierProvider<ThemeProvider>.value(value: theme),
          ChangeNotifierProvider<TrackersProvider>.value(value: trackers),
          ChangeNotifierProvider<SeerrAccountProvider>.value(value: seerr),
          ChangeNotifierProvider<DownloadProvider>.value(value: downloadProvider),
          ChangeNotifierProvider<AccountPreferencesController>.value(value: accountPreferences),
        ],
        child: MaterialApp(
          theme: monoTheme(MonoPalette.dark).copyWith(platform: platform),
          home: const SettingsScreen(),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  return harness;
}

class _DesktopSettingsHarness {
  _DesktopSettingsHarness({
    required this.database,
    required this.plexHome,
    required this.activeProfile,
    required this.libraries,
    required this.hiddenLibraries,
    required this.theme,
    required this.trackers,
    required this.seerr,
    required this.downloadManager,
    required this.downloadProvider,
    required this.accountPreferences,
  });

  final AppDatabase database;
  final PlexHomeService plexHome;
  final ActiveProfileProvider activeProfile;
  final LibrariesProvider libraries;
  final HiddenLibrariesProvider hiddenLibraries;
  final ThemeProvider theme;
  final TrackersProvider trackers;
  final SeerrAccountProvider seerr;
  final DownloadManagerService downloadManager;
  final DownloadProvider downloadProvider;
  final AccountPreferencesController accountPreferences;

  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    downloadProvider.dispose();
    downloadManager.dispose();
    libraries.dispose();
    hiddenLibraries.dispose();
    theme.dispose();
    trackers.dispose();
    seerr.dispose();
    activeProfile.dispose();
    accountPreferences.dispose();
    await plexHome.dispose();
    await database.close();
  }
}

class _FixtureLibrariesProvider extends LibrariesProvider {
  _FixtureLibrariesProvider(this.libraries);

  @override
  final List<MediaLibrary> libraries;

  @override
  bool get hasLibraries => libraries.isNotEmpty;
}

class _WritableDownloadStorage extends Fake implements DownloadStorageService {
  @override
  Future<bool> isDirectoryWritable(Directory dir) async => true;
}

class _FakeHiddenLibrariesStorage implements StorageService {
  @override
  Set<String> getHiddenLibraries() => const <String>{};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
