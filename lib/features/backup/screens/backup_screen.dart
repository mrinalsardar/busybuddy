import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/backup/backup_drive.dart';
import '../../../core/backup/backup_providers.dart';
import '../../../core/backup/drive_backup.dart';
import '../../../core/db/database_helper.dart';
import '../../../core/models/backup_log.dart';
import '../../../core/theme/app_colors.dart';
import '../backup_format.dart';

/// Settings > Google Drive backup, for a local shop (see
/// [driveBackupAvailableProvider]). Connects the owner's Google Drive, backs
/// up now, shows the last backup and its status, and leads to restore. The
/// daily automatic backup runs while Drive is connected.
class BackupScreen extends ConsumerStatefulWidget {
  const BackupScreen({super.key});

  @override
  ConsumerState<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends ConsumerState<BackupScreen> {
  bool _running = false;

  void _message(String text, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), backgroundColor: error ? context.colors.error : null),
    );
  }

  /// Connects Drive (asking only when needed: this runs from a button press),
  /// links the account, schedules the daily backup and backs up now.
  Future<void> _backUp({required String? email}) async {
    if (_running) return;
    setState(() => _running = true);
    final authorizer = ref.read(driveAuthorizerProvider);
    DriveConnection? connection;
    try {
      connection = email == null ? null : await authorizer.silent(email);
      connection ??= await authorizer.connect(email: email);
      final db = await DatabaseHelper().database;
      if (await DriveLink.read(db) != connection.email) {
        await DriveLink.write(db, connection.email, DateTime.now().toUtc());
      }
      await ref.read(backupSchedulerProvider).enable();
      await ref.read(driveBackupProvider).run(connection);
      _message('Backed up to Google Drive.');
    } on DriveAuthException catch (e) {
      if (!e.cancelled) _message(e.message, error: true);
    } on BackupException catch (e) {
      _message(e.message, error: true);
    } catch (e) {
      _message('Backup failed: $e', error: true);
    } finally {
      connection?.close();
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _disconnect(String email) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Disconnect Google Drive?'),
        content: const Text('Automatic backups stop. The backups already in your Google Drive are kept, '
            'and you can restore from them after connecting again.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
              key: const Key('confirmDisconnectDrive'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Disconnect')),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(backupSchedulerProvider).disable();
    await DriveLink.clear(await DatabaseHelper().database);
    await ref.read(driveAuthorizerProvider).disconnect(email);
  }

  @override
  Widget build(BuildContext context) {
    final info = ref.watch(backupInfoProvider);
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back_rounded), onPressed: () => context.go('/settings')),
        title: const Text('Google Drive backup', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: info.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('Could not read the backup state: $e')),
        data: (info) => ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Text(
                'Your shop is kept only on this phone. Back it up to your own Google Drive, so you can restore '
                'it on a new phone. The backup sits in a hidden app folder: it does not show in your Drive '
                'file list, and BusyBuddy cannot see your other files.',
                style: TextStyle(color: context.colors.textSecondary),
              ),
            ),
            if (!info.linked) ...[
              _status(context, info),
              Padding(
                padding: const EdgeInsets.all(16),
                child: FilledButton.icon(
                  key: const Key('connectDrive'),
                  onPressed: _running ? null : () => _backUp(email: null),
                  icon: _progressOr(Icons.add_to_drive_rounded),
                  label: const Text('Connect Google Drive and back up'),
                ),
              ),
            ] else ...[
              ListTile(
                key: const Key('driveAccount'),
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(info.email!),
                subtitle: const Text('Google account used for backups'),
              ),
              _status(context, info),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: FilledButton.icon(
                  key: const Key('backUpNow'),
                  onPressed: _running ? null : () => _backUp(email: info.email),
                  icon: _progressOr(info.needsAttention ? Icons.sync_problem_rounded : Icons.backup_rounded),
                  label: Text(info.needsAttention ? 'Reconnect and back up' : 'Back up now'),
                ),
              ),
              const ListTile(
                leading: Icon(Icons.schedule_rounded),
                title: Text('Automatic backup'),
                subtitle: Text('Once a day, when the phone is on Wi-Fi and charging.'),
              ),
            ],
            const Divider(height: 32),
            ListTile(
              key: const Key('restoreFromDriveTile'),
              leading: const Icon(Icons.settings_backup_restore_rounded),
              title: const Text('Restore from Google Drive'),
              subtitle: const Text('Replace the data on this phone with a backup.'),
              trailing: const Icon(Icons.chevron_right_rounded),
              enabled: !_running,
              onTap: () => context.go('/settings/backup/restore'),
            ),
            if (info.linked)
              ListTile(
                key: const Key('disconnectDrive'),
                leading: const Icon(Icons.link_off_rounded),
                title: const Text('Disconnect Google Drive'),
                enabled: !_running,
                onTap: () => _disconnect(info.email!),
              ),
          ],
        ),
      ),
    );
  }

  Widget _progressOr(IconData icon) => _running
      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
      : Icon(icon);

  Widget _status(BuildContext context, BackupInfo info) {
    final latest = info.latest;
    final success = info.lastSuccess;
    final last = success == null
        ? 'No backup yet'
        : 'Last backup: ${formatBackupTime(success.lastBackupAt)}'
            '${success.sizeBytes == null ? '' : ' · ${formatBytes(success.sizeBytes!)}'}';
    final (IconData icon, Color? color, String? problem) = switch (latest?.status) {
      BackupStatus.needsAttention when info.linked => (
          Icons.sync_problem_rounded,
          context.colors.error,
          'Needs attention: Google Drive must be reconnected. Tap Reconnect and back up.'
        ),
      BackupStatus.failed => (Icons.error_outline_rounded, context.colors.error, latest?.message ?? 'The last backup failed.'),
      _ => (success == null ? Icons.cloud_outlined : Icons.cloud_done_outlined, null, null),
    };
    return ListTile(
      key: const Key('backupStatus'),
      leading: Icon(icon, color: color),
      title: Text(last),
      subtitle: problem == null ? null : Text(problem, style: TextStyle(color: color)),
    );
  }
}
