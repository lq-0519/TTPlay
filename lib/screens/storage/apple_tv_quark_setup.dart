import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../i18n/strings.g.dart';
import '../../library/deterministic_keys.dart';
import '../../library/library_scan_service.dart';
import '../../library_cloud/cloud_mount_mirror.dart';
import '../../storage/drivers/quark_storage_driver.dart';
import '../../storage/mount_manager.dart';
import '../../storage/storage_driver.dart';
import '../../storage/storage_mount.dart';
import '../../storage/storage_path.dart';
import '../../utils/snackbar_helper.dart';
import 'quark_device_limit_dialog.dart';
import 'quark_qr_login_dialog.dart';
import 'storage_folder_picker.dart';

/// Apple TV 首页和存储设置共用的夸克连接按钮文案。
const appleTvQuarkSetupLabel = '连接夸克网盘';

/// 在 [context] 所属的页面发起夸克扫码授权；首次连接需选定子目录，
/// 同一账号重新扫码只更新已有本机来源的授权，不改变原有扫描范围。
/// 保存后启动该来源的媒体库扫描，不依赖 TTPlay 账号或其他设备。
Future<void> openAppleTvQuarkSetup(BuildContext context) async {
  final route = ModalRoute.of(context);
  final manager = context.read<MountManager>();
  final scans = context.read<LibraryScanService>();
  try {
    final credential = await showQuarkQrLoginDialog(context);
    if (credential == null || !context.mounted || route?.isCurrent == false) return;

    final draft = StorageMount(
      id: '',
      kind: StorageKind.quark,
      displayName: t.storage.kind.quark,
      config: {MountKeys.quarkMode: QuarkMode.pc.name},
      secrets: {MountKeys.secretCookie: credential},
    );
    if (DeterministicKeys.extractQuarkUid(draft) == null) {
      showErrorSnackBar(context, '未获取到有效的夸克授权，请重新扫码。');
      return;
    }

    final existing = await manager.registry.findDuplicate(draft);
    if (!context.mounted || route?.isCurrent == false) return;
    if (existing != null && (existing.id.startsWith('member:') || CloudMountMirror.isCloudMountId(existing.id))) {
      showErrorSnackBar(context, '这个夸克账号已通过 TTPlay 同步添加，请在原设备更新授权。');
      return;
    }

    final pending = existing == null
        ? draft
        : existing.copyWith(config: {...existing.config, ...draft.config}, secrets: draft.secrets);
    final driver = manager.createDriver(pending);
    late final StorageMount mount;
    try {
      if (existing == null) {
        final folder = await showStorageFolderPicker(context, driver: driver, allowRootSelection: false);
        if (folder == null || !context.mounted || route?.isCurrent == false) return;
        final folderId = folder.id;
        if (folderId == null || folderId.isEmpty || folder.path == StoragePath.root) {
          showErrorSnackBar(context, '无法识别这个目录，请重新选择。');
          return;
        }
        mount = StorageMount(
          id: DeterministicKeys.deterministicSourceId(draft),
          kind: draft.kind,
          displayName: draft.displayName,
          config: {...draft.config, MountKeys.rootFolderId: folderId, MountKeys.rootFolderPath: folder.path},
          secrets: draft.secrets,
        );
      } else {
        await driver.list(StoragePath.root);
        mount = pending;
      }
    } finally {
      await driver.close();
    }
    if (!context.mounted || route?.isCurrent == false) return;

    if (existing != null) await scans.cancelAndAwaitMount(mount.id);
    await manager.save(mount);
    await manager.applyProbeStatus(mount.id, MountOnlineStatus.onlinePrimary, kind: mount.kind);
    if (context.mounted) showAppSnackBar(context, '夸克网盘已连接，正在扫描所选目录。');
    final started = await scans.updateMounts([mount], LibraryUpdateMode.full);
    if (!context.mounted) return;
    if (!started) {
      showErrorSnackBar(context, '夸克已连接，媒体库正忙。请稍后重新连接以扫描。');
    } else if (scans.statusOf(mount.id).error != null) {
      showErrorSnackBar(context, '夸克已连接，但目录扫描失败。可在「存储挂载」中浏览文件。');
    }
  } on StorageException catch (error) {
    if (!context.mounted) return;
    if (QuarkStorageDriver.isDeviceLimitError(error)) {
      await showQuarkDeviceLimitDialog(context);
    } else {
      showErrorSnackBar(context, error.message);
    }
  } catch (_) {
    if (context.mounted) showErrorSnackBar(context, '暂时无法连接夸克网盘，请重试。');
  }
}
