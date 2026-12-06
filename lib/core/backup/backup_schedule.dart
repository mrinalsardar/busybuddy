import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:workmanager/workmanager.dart';

import '../dao/backup_log_dao.dart';
import '../db/database_helper.dart';
import 'backup_drive.dart';
import 'drive_backup.dart';

/// Unique name of the daily background backup (Android WorkManager).
const dailyBackupTask = 'busybuddy-daily-drive-backup';

/// A background run is skipped when the last successful backup is younger
/// than this, e.g. after a manual "Back up now" the same day.
const dailyBackupMinGap = Duration(hours: 20);

/// The app's version for the backup manifest, e.g. "1.0.0+1".
Future<String> appVersionLabel() async {
  try {
    final info = await PackageInfo.fromPlatform();
    return '${info.version}+${info.buildNumber}';
  } catch (_) {
    return 'unknown';
  }
}

/// The backup as the app runs it: snapshots in the app's cache directory.
DriveBackup appDriveBackup() => DriveBackup(appVersion: appVersionLabel, tempRoot: getTemporaryDirectory);

/// Turns the daily background backup on and off. [WorkmanagerBackupScheduler]
/// is the real one; tests use a fake.
abstract class BackupScheduler {
  /// Schedules the daily run (on Wi-Fi, while charging). Keeps an existing
  /// schedule.
  Future<void> enable();

  Future<void> disable();
}

class WorkmanagerBackupScheduler implements BackupScheduler {
  const WorkmanagerBackupScheduler();

  static bool _initialized = false;

  /// Call once at startup, before scheduling. Android only.
  static Future<void> initialize() async {
    if (_initialized || kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await Workmanager().initialize(backupCallbackDispatcher);
      _initialized = true;
    } catch (e) {
      debugPrint('Background backup not available: $e');
    }
  }

  @override
  Future<void> enable() async {
    if (!_initialized) return;
    await Workmanager().registerPeriodicTask(
      dailyBackupTask,
      dailyBackupTask,
      frequency: const Duration(hours: 24),
      constraints: Constraints(networkType: NetworkType.unmetered, requiresCharging: true),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );
  }

  @override
  Future<void> disable() async {
    if (!_initialized) return;
    await Workmanager().cancelByUniqueName(dailyBackupTask);
  }
}

/// Entry point of the background isolate that WorkManager starts.
@pragma('vm:entry-point')
void backupCallbackDispatcher() {
  Workmanager().executeTask((task, _) async {
    WidgetsFlutterBinding.ensureInitialized();
    try {
      await runScheduledBackup(const GoogleDriveAuthorizer(), appDriveBackup());
    } catch (e) {
      debugPrint('Background backup: $e');
    } finally {
      await DatabaseHelper().close();
    }
    // Never ask WorkManager to retry: tomorrow's run tries again.
    return true;
  });
}

/// What a scheduled run did.
enum ScheduledBackupResult { notAllowed, notLinked, tooSoon, needsAttention, done, failed }

/// One daily background run. It never shows a screen: without a Drive token
/// it can get silently it records "needs attention", which Settings shows
/// with a Reconnect button. Skipped where backup is not allowed (see
/// [driveBackupAllowedOnDevice]), without a linked account, or when a backup
/// succeeded less than [dailyBackupMinGap] ago.
Future<ScheduledBackupResult> runScheduledBackup(DriveAuthorizer authorizer, DriveBackup backup,
    {DateTime Function()? clock}) async {
  final db = await DatabaseHelper().database;
  if (!await driveBackupAllowedOnDevice(db)) return ScheduledBackupResult.notAllowed;
  final email = await DriveLink.read(db);
  if (email == null) return ScheduledBackupResult.notLinked;
  final now = (clock ?? () => DateTime.now().toUtc())();
  final last = await BackupLogDao().getLatestSuccess();
  if (last != null && now.difference(last.lastBackupAt.toUtc()) < dailyBackupMinGap) {
    return ScheduledBackupResult.tooSoon;
  }
  final connection = await authorizer.silent(email);
  if (connection == null) {
    await backup.recordNeedsAttention(email);
    return ScheduledBackupResult.needsAttention;
  }
  try {
    await backup.run(connection);
    return ScheduledBackupResult.done;
  } on BackupException {
    return ScheduledBackupResult.failed;
  } finally {
    connection.close();
  }
}
