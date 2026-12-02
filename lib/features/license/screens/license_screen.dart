import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/db/license_state.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/plural.dart';

/// The device's license: its kind and, in a trial, the days left. Buying is not
/// available yet, so the two choices are shown as coming soon.
class LicenseScreen extends ConsumerWidget {
  const LicenseScreen({super.key, this.backPath = '/settings'});

  /// Where the back button goes: Settings, or onboarding before a shop exists.
  final String backPath;

  static String kindLabel(LicenseKind kind) => switch (kind) {
        LicenseKind.trial => 'Free trial',
        LicenseKind.oneTime => 'One-time license',
        LicenseKind.subscription => 'Monthly subscription',
        LicenseKind.staff => 'Staff device',
        LicenseKind.none => 'No license',
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final license = ref.watch(licenseProvider);
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => context.go(backPath),
        ),
        title: const Text('License', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: license.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('Could not read the license: $e')),
        data: (status) => ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            ListTile(
              key: const Key('licenseKind'),
              leading: const Icon(Icons.verified_user_outlined),
              title: Text(kindLabel(status.kind)),
              subtitle: Text(_summary(status)),
            ),
            if (!status.canWrite)
              ListTile(
                key: const Key('licenseReadOnly'),
                leading: Icon(Icons.lock_outline_rounded, color: context.colors.error),
                title: const Text('Read-only'),
                subtitle: const Text('You can view your sales and stock, but no new sales or changes can be '
                    'recorded. Your data is safe.'),
              ),
            // Not offered before a shop exists (onboarding) or to staff.
            if (ref.watch(activeProfileProvider).value != null && ref.watch(isOwnerProvider))
              ListTile(
                key: const Key('licenseExport'),
                leading: const Icon(Icons.ios_share_rounded),
                title: const Text('Export your data'),
                subtitle: const Text('Save your sales, stock, expenses, customers and suppliers as CSV files.'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => context.go('/settings/export'),
              ),
            if (status.kind != LicenseKind.staff && status.kind != LicenseKind.oneTime &&
                status.kind != LicenseKind.subscription) ...[
              const SizedBox(height: 16),
              _section(context, 'Choose a license'),
              const ListTile(
                key: Key('licenseOneTime'),
                enabled: false,
                leading: Icon(Icons.workspace_premium_outlined),
                title: Text('One-time license'),
                subtitle: Text('Pay once, use on this device. Coming soon: not yet available.'),
              ),
              const ListTile(
                key: Key('licenseSubscription'),
                enabled: false,
                leading: Icon(Icons.autorenew_rounded),
                title: Text('Monthly subscription'),
                subtitle: Text('Pay monthly, with staff devices. Coming soon: not yet available.'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String _summary(LicenseStatus status) => switch (status.kind) {
        LicenseKind.trial => status.trialExpired
            ? 'Your 15-day trial has ended.'
            : '${countLabel(status.trialDaysLeft, 'day')} left of your 15-day trial.',
        LicenseKind.oneTime => 'Thank you. Everything is unlocked on this device.',
        LicenseKind.subscription => 'Your subscription is active.',
        LicenseKind.staff => 'This device uses your shop\'s license.',
        LicenseKind.none => 'This device has no license.',
      };

  Widget _section(BuildContext context, String title) => Padding(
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
