import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../dao/backup_log_dao.dart';
import '../db/database_helper.dart';
import '../models/backup_log.dart';
import '../providers/license_provider.dart';
import '../providers/watch_tables.dart';
import 'backup_drive.dart';
import 'backup_schedule.dart';
import 'drive_backup.dart';

/// Drive access. Replaced in tests: no test calls Google.
final driveAuthorizerProvider = Provider<DriveAuthorizer>((_) => const GoogleDriveAuthorizer());

/// The daily background backup. Replaced in tests.
final backupSchedulerProvider = Provider<BackupScheduler>((_) => const WorkmanagerBackupScheduler());

/// Backup and restore. Replaced in tests to use a temporary directory.
final driveBackupProvider = Provider<DriveBackup>((_) => appDriveBackup());

/// Whether this device offers Google Drive backup and restore (see
/// [driveBackupAllowed]): a local device in its trial, read-only, or with the
/// one-time license, on a platform that supports it. False while the license
/// is loading.
final driveBackupAvailableProvider = Provider<bool>((ref) {
  if (!ref.watch(driveAuthorizerProvider).available) return false;
  final accountMode = ref.watch(accountModeProvider);
  final kind = ref.watch(licenseProvider).value?.kind;
  if (accountMode == null || kind == null) return false;
  return driveBackupAllowed(kind, accountMode: accountMode);
});

/// What Settings shows of the backup.
class BackupInfo {
  const BackupInfo({this.email, this.latest, this.lastSuccess});

  /// The linked Google account; null when Drive is not connected.
  final String? email;

  /// The latest run, of any outcome.
  final BackupLog? latest;
  final BackupLog? lastSuccess;

  bool get linked => email != null;

  /// The latest run could not get Drive access in the background.
  bool get needsAttention => linked && latest?.status == BackupStatus.needsAttention;
}

final backupInfoProvider = FutureProvider<BackupInfo>((ref) async {
  watchTables(ref, {'backup_log', 'drive_link'});
  final db = await DatabaseHelper().database;
  final dao = BackupLogDao();
  return BackupInfo(email: await DriveLink.read(db), latest: await dao.getLatest(), lastSuccess: await dao.getLatestSuccess());
});

/// Keeps the daily background backup in step with the device, watched by the
/// app: scheduled while Drive backup is allowed and an account is linked,
/// cancelled otherwise (e.g. the device moved to an account). Waits while the
/// license or the link is still loading.
final backupScheduleKeeperProvider = Provider<void>((ref) {
  if (!ref.watch(driveAuthorizerProvider).available) return;
  final accountMode = ref.watch(accountModeProvider);
  final kind = ref.watch(licenseProvider).value?.kind;
  final linked = ref.watch(backupInfoProvider.select((i) => i.value?.linked));
  if (accountMode == null || kind == null || linked == null) return;
  final scheduler = ref.read(backupSchedulerProvider);
  final keep = linked && driveBackupAllowed(kind, accountMode: accountMode);
  (keep ? scheduler.enable() : scheduler.disable()).catchError((Object _) {});
});
