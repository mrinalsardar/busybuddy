import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/backup/backup_providers.dart';
import '../../../core/db/license_state.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/models/business_profile.dart';
import '../../../core/utils/plural.dart';
import '../../auth/sign_out.dart';
import '../../license/widgets/read_only_banner.dart';
import '../../sync/providers/rejected_providers.dart';

/// First onboarding screen — choose your business type.
class ProfileTypeScreen extends ConsumerWidget {
  const ProfileTypeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final signedIn = ref.watch(authProvider) != null;
    // A device without an account can sign in to join a shop or use an
    // existing account, given a backend. Not a one-time device: that license
    // is local only.
    final canSignIn = !signedIn &&
        ref.watch(authRepositoryProvider).enabled &&
        ref.watch(licenseProvider).value?.kind != LicenseKind.oneTime;
    final lostShop = ref.watch(lostShopProvider);
    final unsaved = signedIn ? ref.watch(unsentCountProvider) : 0;
    final canWrite = ref.watch(canWriteProvider);
    // A new phone of a local shop: bring the shop back from Google Drive
    // instead of creating one. Also when read-only, to get the data back.
    final canRestore = !signedIn && ref.watch(driveBackupAvailableProvider);
    return Scaffold(
      bottomNavigationBar: const ReadOnlyBanner(licensePath: '/onboarding/license'),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 48),
              // Animated header
              TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: 1),
                duration: const Duration(milliseconds: 800),
                curve: Curves.easeOutCubic,
                builder: (_, value, child) => Opacity(
                  opacity: value,
                  child: Transform.translate(
                    offset: Offset(0, 20 * (1 - value)),
                    child: child,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: AppTheme.primaryPurple.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(AppTheme.radiusSm),
                      ),
                      child: Text(
                        'WELCOME TO BUSYBUDDY',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.5,
                          color: AppTheme.primaryPurple,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'What type of\nbusiness do\nyou run?',
                      style: TextStyle(
                        fontSize: 34,
                        fontWeight: FontWeight.w800,
                        color: context.colors.textPrimary,
                        height: 1.15,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      canSignIn
                          ? 'Start a new shop on this phone. Its type permanently configures your app features.'
                          : 'This permanently configures your app features.',
                      style: TextStyle(
                        fontWeight: FontWeight.w400,
                        fontSize: 15,
                        color: context.colors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (lostShop != null || unsaved > 0) ...[
                const SizedBox(height: 24),
                _LostAccessNotice(shopName: lostShop?.name, unsaved: unsaved),
                const SizedBox(height: 24),
              ] else
                const SizedBox(height: 40),
              // Type cards
              Expanded(
                child: GridView.count(
                  crossAxisCount: 2,
                  mainAxisSpacing: 16,
                  crossAxisSpacing: 16,
                  childAspectRatio: 1.05,
                  children: BusinessType.values.map((type) {
                    return IgnorePointer(
                      ignoring: !canWrite,
                      child: Opacity(
                        opacity: canWrite ? 1 : 0.4,
                        child: _BusinessTypeCard(
                          type: type,
                          onTap: () => context.go('/onboarding/details/${type.name}'),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ),
              if (canRestore)
                Center(
                  child: TextButton.icon(
                    key: const Key('restoreFromDrive'),
                    onPressed: () => context.go('/onboarding/restore'),
                    icon: const Icon(Icons.settings_backup_restore_rounded),
                    label: const Text('Restore from Google Drive'),
                  ),
                ),
              // Staff join a shop that exists, with a backend account.
              if (canSignIn)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TextButton(
                      key: const Key('startJoin'),
                      onPressed: () => ref.read(accountFlowProvider.notifier).start(AccountFlow.join),
                      child: const Text('Have an invite code?'),
                    ),
                    TextButton(
                      key: const Key('startSignIn'),
                      onPressed: () => ref.read(accountFlowProvider.notifier).start(AccountFlow.signIn),
                      child: const Text('Sign in'),
                    ),
                  ],
                ),
              if (signedIn)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TextButton(
                      onPressed: () => context.go('/onboarding/join'),
                      child: const Text('Have an invite code?'),
                    ),
                    TextButton(
                      // Asks only when changes left on this device would be lost.
                      onPressed: () => confirmSignOut(context, ref, askWhenNothingIsLost: false),
                      child: const Text('Sign out'),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shown when the user lost access to their shop ([shopName], when known
/// from this run of the app), or when changes made on this device are not
/// saved online ([unsaved]), e.g. ones the server refused after the removal.
class _LostAccessNotice extends StatelessWidget {
  const _LostAccessNotice({required this.shopName, required this.unsaved});

  final String? shopName;
  final int unsaved;

  @override
  Widget build(BuildContext context) {
    final secondary = TextStyle(fontSize: 14, color: context.colors.textSecondary);
    return Container(
      key: const Key('lostAccessNotice'),
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: context.colors.card,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (shopName != null) ...[
            Text('You no longer have access to $shopName',
                style: TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w700, color: context.colors.textPrimary)),
            const SizedBox(height: 4),
            Text('The shop owner removed you. To work in it again, ask them for a new invite code.',
                style: secondary),
          ],
          if (unsaved > 0) ...[
            if (shopName != null) const SizedBox(height: 8),
            Row(
              children: [
                Icon(Icons.cloud_off_rounded, size: 20, color: context.colors.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('${countLabel(unsaved, 'change')} from this device not saved online',
                      style: secondary),
                ),
                TextButton(
                  onPressed: () => context.go('/onboarding/rejected'),
                  child: const Text('Review'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _BusinessTypeCard extends StatefulWidget {
  final BusinessType type;
  final VoidCallback onTap;

  const _BusinessTypeCard({required this.type, required this.onTap});

  @override
  State<_BusinessTypeCard> createState() => _BusinessTypeCardState();
}

class _BusinessTypeCardState extends State<_BusinessTypeCard>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnim;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 150),
    );
    _scaleAnim = Tween<double>(begin: 1, end: 0.95).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Color get _cardGradientStart {
    switch (widget.type) {
      case BusinessType.shoes:
        return const Color(0xFF6C63FF);
      case BusinessType.fashion:
        return const Color(0xFFE84393);
      case BusinessType.grocery:
        return const Color(0xFF00B894);
      case BusinessType.general:
        return const Color(0xFFFFB347);
    }
  }

  Color get _cardGradientEnd {
    switch (widget.type) {
      case BusinessType.shoes:
        return const Color(0xFF4834DF);
      case BusinessType.fashion:
        return const Color(0xFFB83280);
      case BusinessType.grocery:
        return const Color(0xFF00796B);
      case BusinessType.general:
        return const Color(0xFFE67E22);
    }
  }

  String get _featureHint {
    switch (widget.type) {
      case BusinessType.shoes:
        return 'Size & color variants';
      case BusinessType.fashion:
        return 'Size & color variants';
      case BusinessType.grocery:
        return 'Expiry date tracking';
      case BusinessType.general:
        return 'All-purpose setup';
    }
  }

  @override
  Widget build(BuildContext context) {
    return ScaleTransition(
      scale: _scaleAnim,
      child: GestureDetector(
        onTapDown: (_) => _controller.forward(),
        onTapUp: (_) {
          _controller.reverse();
          widget.onTap();
        },
        onTapCancel: () => _controller.reverse(),
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [_cardGradientStart, _cardGradientEnd],
            ),
            borderRadius: BorderRadius.circular(AppTheme.radiusLg),
            boxShadow: [
              BoxShadow(
                color: _cardGradientStart.withValues(alpha: 0.35),
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  widget.type.icon,
                  style: const TextStyle(fontSize: 36),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.type.label,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _featureHint,
                      style: TextStyle(
                        fontWeight: FontWeight.w400,
                        fontSize: 11,
                        color: Colors.white70,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
