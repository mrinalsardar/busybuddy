import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';

/// Stays above the tabs while the device is read-only (see [canWriteProvider]),
/// and opens the license screen at [licensePath].
class ReadOnlyBanner extends ConsumerWidget {
  const ReadOnlyBanner({super.key, this.licensePath = '/settings/license'});

  final String licensePath;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(canWriteProvider)) return const SizedBox.shrink();
    return Material(
      color: context.colors.error.withValues(alpha: 0.12),
      child: InkWell(
        key: const Key('readOnlyBanner'),
        onTap: () => context.go(licensePath),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(Icons.lock_outline_rounded, size: 20, color: context.colors.error),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Read-only: you can view your data but not record changes',
                  style: TextStyle(fontSize: 13, color: context.colors.textPrimary),
                ),
              ),
              Text('License',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: context.colors.error)),
            ],
          ),
        ),
      ),
    );
  }
}
