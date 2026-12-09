import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import '../../../core/billing/billing.dart';
import '../../../core/db/license_state.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/plural.dart';
import '../license_purchase.dart';

/// The device's license: its kind and, in a trial, the days left. A local
/// device (see [mayBuyOneTime]) can buy or restore the lifetime license. The
/// owner of a shop can subscribe monthly (SubscribeScreen), change the plan, or
/// renew a lapsed subscription; a staff device whose shop lapsed can only ask
/// the owner, and check again once renewed.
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
            if (status.subscriptionLapsed) ...[
              ListTile(
                key: const Key('licenseLapsed'),
                leading: Icon(Icons.event_busy_rounded, color: context.colors.error),
                title: const Text('No active subscription'),
                subtitle: Text(_lapseSummary(status)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(72, 0, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: status.kind == LicenseKind.staff
                      ? OutlinedButton.icon(
                          key: const Key('licenseCheckAgain'),
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Check again'),
                          onPressed: () => _checkAgain(context, ref),
                        )
                      : FilledButton.icon(
                          key: const Key('licenseRenew'),
                          icon: const Icon(Icons.autorenew_rounded),
                          label: const Text('Renew subscription'),
                          onPressed: () => context.go('/settings/license/subscribe'),
                        ),
                ),
              ),
            ],
            if (ref.watch(authProvider) != null && (ref.watch(uploadQueueCountProvider).value ?? 0) > 0)
              ListTile(
                key: const Key('licenseUploading'),
                leading: const Icon(Icons.cloud_upload_rounded),
                title: const Text('Uploading to your account'),
                subtitle: Text('${countLabel(ref.watch(uploadQueueCountProvider).value!, 'change')} left to upload.'),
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
            if (status.kind == LicenseKind.subscription && ref.watch(isOwnerProvider) && !status.subscriptionLapsed)
              ListTile(
                key: const Key('licenseChangePlan'),
                leading: const Icon(Icons.groups_outlined),
                title: const Text('Change plan'),
                subtitle: const Text('Add staff seats, or choose fewer from your next renewal.'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => context.go('/settings/license/subscribe'),
              ),
            if (status.kind != LicenseKind.staff && status.kind != LicenseKind.subscription) ...[
              const SizedBox(height: 16),
              _section(context, status.kind == LicenseKind.oneTime ? 'Move to a subscription' : 'Choose a license'),
              if (mayBuyOneTime(status.kind, status.signedIn)) const _LifetimeChoices(),
              _subscriptionChoice(context, ref, status),
            ],
          ],
        ),
      ),
    );
  }

  /// The monthly subscription: open for the owner of a shop in a build with a
  /// backend. Before a shop exists (onboarding) it waits for the shop.
  Widget _subscriptionChoice(BuildContext context, WidgetRef ref, LicenseStatus status) {
    const title = Text('Monthly subscription');
    const leading = Icon(Icons.autorenew_rounded);
    if (!ref.watch(authRepositoryProvider).enabled) {
      return const ListTile(
        key: Key('licenseSubscription'),
        enabled: false,
        leading: leading,
        title: title,
        subtitle: Text('Pay monthly, with staff devices. Needs the online version of the app.'),
      );
    }
    if (ref.watch(activeProfileProvider).value == null || !ref.watch(isOwnerProvider)) {
      return const ListTile(
        key: Key('licenseSubscription'),
        enabled: false,
        leading: leading,
        title: title,
        subtitle: Text('Pay monthly, with staff devices. Create your shop first, then subscribe from '
            'Settings, License.'),
      );
    }
    return ListTile(
      key: const Key('licenseSubscription'),
      leading: leading,
      title: title,
      subtitle: Text([
        'Pay monthly. Your shop syncs to your account, and staff use it on their own phones.',
        if (status.kind == LicenseKind.oneTime)
          'As a lifetime license owner you get the owners\' offer where Google Play has one.',
      ].join(' ')),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () => context.go('/settings/license/subscribe'),
    );
  }

  /// Staff: asks the server again, e.g. after the owner renewed.
  static Future<void> _checkAgain(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    await ref.read(authRepositoryProvider).resumeSync();
    await ref.read(licenseProvider.notifier).refresh();
    messenger.showSnackBar(const SnackBar(
        content: Text('Checking with the server. If the owner has renewed, this device syncs again shortly.')));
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

  /// What a lapsed subscription means for this device (see
  /// [LicenseStatus.lapseReadOnly]).
  static String _lapseSummary(LicenseStatus status) {
    const kept = 'Your data stays on this device, and changes not yet sent wait until it is renewed.';
    if (status.kind == LicenseKind.staff) {
      return "The shop's subscription has ended, so this device no longer syncs. Ask the shop owner to "
          'renew it. $kept';
    }
    if (status.lapseReadOnly) return "The shop's subscription has ended, so this device no longer syncs. $kept";
    final until = DateFormat('d MMM yyyy').format(status.lapseGraceEndsAt!.toLocal());
    return "The shop's subscription has ended, so this device no longer syncs. You can keep recording "
        'sales until $until; then this device becomes read-only. $kept';
  }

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

/// Buy and restore the lifetime license, with the store's price. Disabled with
/// a note when purchases are not available in this build.
class _LifetimeChoices extends ConsumerStatefulWidget {
  const _LifetimeChoices();

  @override
  ConsumerState<_LifetimeChoices> createState() => _LifetimeChoicesState();
}

class _LifetimeChoicesState extends ConsumerState<_LifetimeChoices> {
  bool _busy = false;
  bool _pending = false;

  Future<void> _run(Future<PurchaseReport> Function(BillingRepository, LicenseNotifier) action) async {
    setState(() => _busy = true);
    final report = await action(ref.read(billingRepositoryProvider), ref.read(licenseProvider.notifier));
    if (!mounted) return;
    setState(() {
      _busy = false;
      _pending = report.pending;
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(report.message)));
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(billingRepositoryProvider).available) {
      return const ListTile(
        key: Key('licenseOneTime'),
        enabled: false,
        leading: Icon(Icons.workspace_premium_outlined),
        title: Text('Lifetime license'),
        subtitle: Text('Pay once, use on this device. Not available in this version of the app.'),
      );
    }
    final price = ref.watch(lifetimePriceProvider);
    final priceText = price.value;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          key: const Key('licenseOneTime'),
          enabled: !_busy && !price.isLoading,
          leading: const Icon(Icons.workspace_premium_outlined),
          title: const Text('Buy lifetime license'),
          subtitle: Text(switch (price) {
            AsyncValue(isLoading: true) => 'Pay once, use on this device. Loading the price...',
            _ when priceText != null => '$priceText, paid once. Use BusyBuddy on this device for good.',
            _ => 'Could not load the price from Google Play. Tap to try again.',
          }),
          trailing: _busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : priceText == null
                  ? null
                  : Text(priceText, style: const TextStyle(fontWeight: FontWeight.w700)),
          onTap: priceText == null ? () => ref.invalidate(lifetimePriceProvider) : () => _run(buyLifetime),
        ),
        ListTile(
          key: const Key('licenseRestore'),
          enabled: !_busy,
          leading: const Icon(Icons.restore_rounded),
          title: const Text('Restore purchase'),
          subtitle: const Text('Bought it before, or on another phone? Unlock it again with the same Google account.'),
          onTap: () => _run(restoreLifetime),
        ),
        if (_pending)
          ListTile(
            key: const Key('licensePending'),
            leading: Icon(Icons.hourglass_top_rounded, color: context.colors.textSecondary),
            title: const Text('Payment pending'),
            subtitle: const Text('The license unlocks once Google Play confirms your payment.'),
          ),
      ],
    );
  }
}
