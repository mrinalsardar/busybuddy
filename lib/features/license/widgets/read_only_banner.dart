import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import '../../../core/db/license_state.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';

/// Stays above the tabs while the device is read-only (see [canWriteProvider]),
/// or while the owner's lapsed subscription is in its grace period, and opens
/// the license screen at [licensePath]. A lapse says why: the owner can renew,
/// staff are told to ask the owner.
class ReadOnlyBanner extends ConsumerWidget {
  const ReadOnlyBanner({super.key, this.licensePath = '/settings/license'});

  final String licensePath;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canWrite = ref.watch(canWriteProvider);
    final status = ref.watch(licenseProvider).value;
    final lapsed = status?.subscriptionLapsed ?? false;
    final staff = status?.kind == LicenseKind.staff;
    if (canWrite && !lapsed) return const SizedBox.shrink();
    final graceEnd = status?.lapseGraceEndsAt;
    final (String text, String action) = switch ((canWrite, staff)) {
      // The owner's grace period: still recording.
      (true, _) => (
          graceEnd == null
              ? 'Your subscription has ended'
              : 'Your subscription has ended. You can record until ${DateFormat('d MMM').format(graceEnd.toLocal())}',
          'Renew'
        ),
      (false, true) when lapsed => ("Read-only: the shop's subscription has ended. Ask the owner to renew", 'License'),
      (false, false) when lapsed => ('Read-only: your subscription has ended. Renew it to record again', 'Renew'),
      _ => ('Read-only: you can view your data but not record changes', 'License'),
    };
    final color = canWrite ? context.colors.warning : context.colors.error;
    return Material(
      color: color.withValues(alpha: 0.12),
      child: InkWell(
        key: Key(canWrite ? 'lapseGraceBanner' : 'readOnlyBanner'),
        onTap: () => context.go(licensePath),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(canWrite ? Icons.event_busy_rounded : Icons.lock_outline_rounded, size: 20, color: color),
              const SizedBox(width: 12),
              Expanded(
                child: Text(text, style: TextStyle(fontSize: 13, color: context.colors.textPrimary)),
              ),
              Text(action, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color)),
            ],
          ),
        ),
      ),
    );
  }
}
