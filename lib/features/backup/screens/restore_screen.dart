import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/app_restart.dart';
import '../../../core/backup/backup_drive.dart';
import '../../../core/backup/backup_providers.dart';
import '../../../core/backup/drive_backup.dart';
import '../../../core/db/database_helper.dart';
import '../../../core/db/license_state.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/plural.dart';
import '../backup_format.dart';

/// Restores a shop from the owner's Google Drive: connect, choose a backup,
/// confirm, then the data on this phone is replaced and the app starts again
/// on it. Offered at onboarding, before a shop exists, and from Settings.
/// Pictures download in the background afterwards.
class RestoreScreen extends ConsumerStatefulWidget {
  const RestoreScreen({super.key, this.backPath = '/settings/backup'});

  /// Where the back button goes: the backup screen, or onboarding.
  final String backPath;

  @override
  ConsumerState<RestoreScreen> createState() => _RestoreScreenState();
}

class _RestoreScreenState extends ConsumerState<RestoreScreen> {
  DriveConnection? _connection;
  List<BackupEntry>? _entries;
  bool _busy = false;
  String? _step;
  String? _error;
  bool _handedOver = false;

  @override
  void initState() {
    super.initState();
    _connectSilently();
  }

  @override
  void dispose() {
    // After a hand-over the restore owns the connection (pictures download).
    if (!_handedOver) _connection?.close();
    super.dispose();
  }

  /// With a linked account, lists its backups without asking.
  Future<void> _connectSilently() async {
    final email = await DriveLink.read(await DatabaseHelper().database);
    if (email == null || !mounted) return;
    await _guard('Looking for backups...', () async {
      final connection = await ref.read(driveAuthorizerProvider).silent(email);
      if (connection != null) await _useConnection(connection);
    });
  }

  Future<void> _connect() => _guard('Looking for backups...', () async {
        await _useConnection(await ref.read(driveAuthorizerProvider).connect());
      });

  Future<void> _useConnection(DriveConnection connection) async {
    _connection?.close();
    _connection = connection;
    final entries = await ref.read(driveBackupProvider).list(connection.drive);
    if (mounted) setState(() => _entries = entries);
  }

  Future<void> _guard(String step, Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _step = step;
      _error = null;
    });
    try {
      await action();
    } on DriveAuthException catch (e) {
      if (!e.cancelled && mounted) setState(() => _error = e.message);
    } on BackupException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Something went wrong: $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _step = null;
        });
      }
    }
  }

  Future<void> _restore(BackupEntry entry) async {
    final hasShop = ref.read(activeProfileProvider).value != null;
    final when = formatBackupTime(entry.manifest.createdAt);
    final name = entry.manifest.shopName.isEmpty ? 'your shop' : entry.manifest.shopName;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(hasShop ? 'Replace the data on this phone?' : 'Restore $name?'),
        content: Text(hasShop
            ? 'Everything on this phone (shop, products, stock, sales and settings) is replaced by the backup '
                'of $name from $when. Anything recorded on this phone that is not in that backup is lost. '
                'This cannot be undone.'
            : 'The backup of $name from $when is restored on this phone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            key: const Key('confirmRestore'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(hasShop ? 'Replace and restore' : 'Restore'),
          ),
        ],
      ),
    );
    final connection = _connection;
    if (ok != true || connection == null || !mounted) return;
    final backup = ref.read(driveBackupProvider);
    PreparedRestore? prepared;
    await _guard('Downloading and checking the backup...', () async {
      prepared = await backup.prepare(connection.drive, entry);
    });
    final ready = prepared;
    if (ready == null || !mounted) return;
    final restart = AppRestart.maybeOf(context);
    if (restart == null) {
      await ready.dispose();
      return;
    }
    _handedOver = true;
    await restart.replaceData(
      () async {
        try {
          await backup.apply(ready, email: connection.email);
        } finally {
          await ready.dispose();
        }
      },
      after: () async {
        try {
          await backup.downloadPictures(connection.drive);
        } finally {
          connection.close();
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final kind = ref.watch(licenseProvider).value?.kind;
    final onboarding = ref.watch(activeProfileProvider).value == null;
    final entries = _entries;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: _busy ? null : () => context.go(widget.backPath),
        ),
        title: const Text('Restore from Google Drive', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          if (onboarding && kind == LicenseKind.trial)
            ListTile(
              key: const Key('restorePurchaseFirst'),
              leading: const Icon(Icons.workspace_premium_outlined),
              title: const Text('Bought the lifetime license?'),
              subtitle: const Text('Restore your purchase first, so this phone has it.'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _busy ? null : () => context.go('/onboarding/license'),
            ),
          if (_error != null)
            ListTile(
              key: const Key('restoreError'),
              leading: Icon(Icons.error_outline_rounded, color: context.colors.error),
              title: Text(_error!, style: TextStyle(color: context.colors.error)),
            ),
          if (_busy)
            ListTile(
              leading: const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)),
              title: Text(_step ?? 'Working...'),
            ),
          if (_connection == null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Choose the Google account that holds your BusyBuddy backup.',
                      style: TextStyle(color: context.colors.textSecondary)),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    key: const Key('restoreConnectDrive'),
                    onPressed: _busy ? null : _connect,
                    icon: const Icon(Icons.add_to_drive_rounded),
                    label: const Text('Connect Google Drive'),
                  ),
                ],
              ),
            )
          else ...[
            ListTile(
              leading: const Icon(Icons.account_circle_outlined),
              title: Text(_connection!.email),
              trailing: TextButton(onPressed: _busy ? null : _connect, child: const Text('Change')),
            ),
            if (entries != null && entries.isEmpty)
              const ListTile(
                key: Key('noBackups'),
                leading: Icon(Icons.cloud_off_rounded),
                title: Text('No BusyBuddy backup in this Google account'),
                subtitle: Text('Check that you chose the account you backed up with.'),
              ),
            for (final entry in entries ?? const <BackupEntry>[])
              ListTile(
                key: Key('backup_${entry.manifestFileId}'),
                leading: const Icon(Icons.storefront_outlined),
                title: Text('${entry.manifest.shopName.isEmpty ? 'Shop' : entry.manifest.shopName} · '
                    '${formatBackupTime(entry.manifest.createdAt)}'),
                subtitle: Text('${countLabel(entry.manifest.rowCounts['product'] ?? 0, 'product')}, '
                    '${countLabel(entry.manifest.rowCounts['sale'] ?? 0, 'sale')}, '
                    '${countLabel(entry.manifest.pictures.length, 'picture')}'),
                trailing: const Icon(Icons.chevron_right_rounded),
                enabled: !_busy,
                onTap: () => _restore(entry),
              ),
          ],
        ],
      ),
    );
  }
}
