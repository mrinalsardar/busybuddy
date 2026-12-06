import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/auth/auth_repository.dart';
import '../../../core/backup/backup_providers.dart';
import '../../../core/models/backup_log.dart';
import '../../../core/models/business_profile.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/theme_mode_provider.dart';
import '../../../core/utils/plural.dart';
import '../../auth/sign_out.dart';
import '../../backup/backup_format.dart';
import '../../sync/providers/rejected_providers.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  Future<void> _save(BuildContext context, WidgetRef ref, BusinessProfile updated) async {
    try {
      await ref.read(activeProfileProvider.notifier).updateProfile(updated);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not save setting: $e'), backgroundColor: context.colors.error),
      );
    }
  }

  Future<void> _setThemeMode(BuildContext context, WidgetRef ref, ThemeMode mode) async {
    try {
      await ref.read(themeModeProvider.notifier).set(mode);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not save setting: $e'), backgroundColor: context.colors.error),
      );
    }
  }

  void _showError(BuildContext context, Object e) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$e'), backgroundColor: context.colors.error),
    );
  }

  Future<void> _invite(BuildContext context, WidgetRef ref, BusinessProfile profile) async {
    final String code;
    try {
      code = await ref.read(authRepositoryProvider).createInvite(profile.id);
    } on AuthFailure catch (e) {
      if (context.mounted) _showError(context, e);
      return;
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Staff invite code'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(code,
                key: const Key('inviteCode'),
                style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800, letterSpacing: 3)),
            const SizedBox(height: 12),
            const Text('Give this code to your staff member. It works once and expires in 7 days. '
                'They sign in, choose "Have an invite code?" and enter it.'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: code)),
            child: const Text('Copy'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(activeProfileProvider).value;
    final isOwner = ref.watch(isOwnerProvider);
    final signedIn = ref.watch(authProvider) != null;
    final unsaved = ref.watch(unsentCountProvider);
    final canWrite = ref.watch(canWriteProvider);
    if (profile == null) return const Scaffold();

    return Scaffold(
      appBar: AppBar(title: Text('Settings', style: TextStyle(fontWeight: FontWeight.w700))),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          if (unsaved > 0)
            ListTile(
              leading: Icon(Icons.cloud_off_rounded, color: context.colors.error),
              title: const Text('Not saved online'),
              subtitle: Text(countLabel(unsaved, 'change')),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => context.go('/settings/rejected'),
            ),
          // A device preference, so staff can change it too: it sits above the
          // owner-only notice.
          _section(context, 'Appearance'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: SegmentedButton<ThemeMode>(
              key: const Key('themeMode'),
              segments: const [
                ButtonSegment(value: ThemeMode.light, label: Text('Light')),
                ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
                ButtonSegment(value: ThemeMode.system, label: Text('System')),
              ],
              selected: {ref.watch(themeModeProvider)},
              onSelectionChanged: (s) => _setThemeMode(context, ref, s.single),
            ),
          ),
          const SizedBox(height: 16),
          if (!isOwner)
            const ListTile(
              leading: Icon(Icons.lock_outline_rounded),
              title: Text('Only the shop owner can change these settings.'),
            ),
          _section(context, 'Selling'),
          SwitchListTile(
            title: const Text('Allow selling beyond stock'),
            subtitle: const Text(
                'On: stock can go negative. Off: a sale is blocked when stock runs out.'),
            value: profile.allowOversell,
            onChanged: isOwner && canWrite
                ? (v) => _save(context, ref, profile.copyWith(allowOversell: v))
                : null,
          ),
          const SizedBox(height: 16),
          _section(context, 'Currency'),
          ListTile(
            key: const Key('currency'),
            title: Text('${profile.currency} · ${profile.currencyDecimals} decimal places'),
            subtitle: const Text('Fixed once the shop is created.'),
            trailing: const Icon(Icons.lock_outline_rounded),
          ),
          if (signedIn) ...[
            const SizedBox(height: 16),
            if (isOwner) ...[
              _section(context, 'Staff'),
              ListTile(
                leading: const Icon(Icons.person_add_alt_1_rounded),
                title: const Text('Invite staff'),
                subtitle: const Text('Create a code a staff member enters to join this shop.'),
                enabled: canWrite,
                onTap: () => _invite(context, ref, profile),
              ),
              ListTile(
                leading: const Icon(Icons.group_outlined),
                title: const Text('Manage staff'),
                subtitle: const Text('See who has access, remove staff and cancel unused codes.'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => context.go('/settings/staff'),
              ),
              const SizedBox(height: 16),
            ],
            _section(context, 'Account'),
            ListTile(
              leading: const Icon(Icons.account_circle_outlined),
              title: Text(ref.watch(authRepositoryProvider).email ?? 'Signed in'),
            ),
            ListTile(
              leading: const Icon(Icons.logout_rounded),
              title: const Text('Sign out'),
              onTap: () => confirmSignOut(context, ref),
            ),
          ],
          if (isOwner) ...[
            const SizedBox(height: 16),
            _section(context, 'Your data'),
            // Reads only, so it stays available in read-only mode.
            ListTile(
              key: const Key('exportTile'),
              leading: const Icon(Icons.ios_share_rounded),
              title: const Text('Export data'),
              subtitle: const Text('Sales, stock, expenses, customers and suppliers as CSV files.'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => context.go('/settings/export'),
            ),
            // Also in read-only mode: an owner can always back up and restore.
            if (ref.watch(driveBackupAvailableProvider)) const _DriveBackupTile(),
          ],
          const SizedBox(height: 16),
          _section(context, 'License'),
          ListTile(
            key: const Key('licenseTile'),
            leading: const Icon(Icons.verified_user_outlined),
            title: const Text('License'),
            subtitle: Text(canWrite ? 'Trial days left and license options' : 'Read-only'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => context.go('/settings/license'),
          ),
        ],
      ),
    );
  }

  Widget _section(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: context.colors.textSecondary,
        ),
      ),
    );
  }
}

/// Settings entry of the Google Drive backup, with its status.
class _DriveBackupTile extends ConsumerWidget {
  const _DriveBackupTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(backupInfoProvider).value;
    final success = info?.lastSuccess;
    final attention = info?.needsAttention ?? false;
    final failed = info?.linked == true && info?.latest?.status == BackupStatus.failed;
    final String subtitle;
    if (info == null) {
      subtitle = '';
    } else if (!info.linked) {
      subtitle = 'Not set up. Back up your shop to your own Google Drive.';
    } else if (attention) {
      subtitle = 'Needs attention: open to reconnect Google Drive.';
    } else if (success == null) {
      subtitle = failed ? 'The last backup failed.' : 'No backup yet.';
    } else {
      final size = success.sizeBytes == null ? '' : ' · ${formatBytes(success.sizeBytes!)}';
      subtitle = '${failed ? 'The last backup failed. ' : ''}'
          'Last backup ${formatBackupTime(success.lastBackupAt)}$size';
    }
    return ListTile(
      key: const Key('driveBackupTile'),
      leading: Icon(attention || failed ? Icons.sync_problem_rounded : Icons.backup_outlined,
          color: attention || failed ? context.colors.error : null),
      title: const Text('Google Drive backup'),
      subtitle: Text(subtitle,
          style: attention || failed ? TextStyle(color: context.colors.error) : null),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () => context.go('/settings/backup'),
    );
  }
}
