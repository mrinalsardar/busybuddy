import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/auth/auth_repository.dart';
import '../../core/db/database_helper.dart';
import '../../core/db/local_owner.dart';
import '../../core/providers/core_providers.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/plural.dart';
import '../sales/providers/sales_providers.dart';

/// Signs out after a confirmation. Signing out removes this device's copy of
/// the shop, so whatever is not saved on the server would be lost: the dialog
/// says what. With [askWhenNothingIsLost] false, it signs out without asking
/// when nothing would be lost.
Future<void> confirmSignOut(BuildContext context, WidgetRef ref, {bool askWhenNothingIsLost = true}) async {
  final unsent = await LocalOwner.unsentCounts(await DatabaseHelper().database);
  if (!context.mounted) return;
  final lost = [
    if (unsent.changes > 0) countLabel(unsent.changes, 'change'),
    if (unsent.pictures > 0) countLabel(unsent.pictures, 'product picture'),
  ].join(' and ');
  final warning = [
    if (lost.isNotEmpty)
      'Not uploaded yet: $lost. Signing out loses this for good. '
          'Connect to the internet and wait for the upload first.',
    if (unsent.rejected > 0)
      '${countLabel(unsent.rejected, 'change')} the server did not accept will be deleted. '
          'Review ${unsent.rejected == 1 ? 'it' : 'them'} under Not saved online first.',
  ].join(' ');
  if (warning.isNotEmpty || askWhenNothingIsLost) {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Sign out?'),
        content: Text(warning.isNotEmpty
            ? warning
            : 'This removes the shop data from this device. It stays in your shop online '
                'and comes back when you sign in again.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(warning.isNotEmpty ? 'Sign out anyway' : 'Sign out'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
  }
  // The cart belongs to this shop and user.
  ref.read(cartProvider).clear();
  try {
    await ref.read(authRepositoryProvider).signOut();
  } on AuthFailure catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$e'), backgroundColor: context.colors.error),
      );
    }
  }
}
