import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../providers/core_providers.dart';
import '../providers/license_provider.dart';
import '../../features/auth/screens/login_screen.dart';
import '../../features/auth/screens/owner_conflict_screen.dart';
import '../../features/auth/screens/syncing_screen.dart';
import '../../features/profile/screens/join_shop_screen.dart';
import '../../features/profile/screens/profile_type_screen.dart';
import '../../features/profile/screens/business_details_screen.dart';
import '../../features/home/home_shell.dart';
import '../../features/inventory/screens/product_list_screen.dart';
import '../../features/inventory/screens/product_form_screen.dart';
import '../../features/sales/screens/pos_screen.dart';
import '../../features/sales/screens/sale_history_screen.dart';
import '../../features/export/screens/export_screen.dart';
import '../../features/backup/screens/backup_screen.dart';
import '../../features/backup/screens/restore_screen.dart';
import '../../features/license/screens/license_screen.dart';
import '../../features/license/screens/subscribe_screen.dart';
import '../../features/settings/screens/settings_screen.dart';
import '../../features/settings/screens/staff_screen.dart';
import '../../features/sync/screens/rejected_screen.dart';

/// Built once. Profile and auth changes re-run [GoRouter.redirect] through
/// `refreshListenable` instead of rebuilding the router, which would reset
/// navigation (e.g. bounce out of Settings after changing a setting).
///
/// Another account's unsynced changes on the device hold the app at /conflict.
/// A device in account mode (see [accountModeProvider]) needs a signed-in user:
/// signed out it goes to /login; signed in without a shop it waits at /syncing
/// for the first sync, then goes to /onboarding (create a shop, or join one at
/// /onboarding/join). A local device (a trial or one-time license, or a build
/// without a backend) never needs /login: its onboarding creates a local shop,
/// or starts an [AccountFlow] (join a shop, or sign in), which holds it at
/// /login until it signs in. A local device with a shop cannot reach /login:
/// moving its shop to an account is not a sign-in.
final routerProvider = Provider<GoRouter>((ref) {
  final refresh = ValueNotifier<int>(0);
  ref.listen(activeProfileProvider, (_, _) => refresh.value++);
  ref.listen(authProvider, (_, _) => refresh.value++);
  ref.listen(ownerConflictProvider, (_, _) => refresh.value++);
  ref.listen(accountModeProvider, (_, _) => refresh.value++);
  ref.listen(accountFlowProvider, (_, _) => refresh.value++);

  final router = GoRouter(
    initialLocation: '/',
    refreshListenable: refresh,
    redirect: (context, state) {
      final signedIn = ref.read(authProvider) != null;
      final flow = ref.read(accountFlowProvider);
      final profileAsync = ref.read(activeProfileProvider);
      final profile = profileAsync.value;
      final currentPath = state.uri.path;
      bool on(String path) => currentPath == path || currentPath.startsWith('$path/');

      // Another account's unsynced changes are on this device: nothing else is
      // reachable until the user chooses what happens to them.
      if (ref.read(ownerConflictProvider) != null) {
        return on('/conflict') ? null : '/conflict';
      }
      // Just signed in and the shop is still being read: wait outside the tab
      // shell. Entering it, leaving for /syncing and coming back would build
      // the shell's navigator twice at once.
      if (signedIn && profileAsync.isLoading && (on('/login') || on('/conflict'))) return '/syncing';
      if (on('/conflict')) return '/';

      if (!signedIn) {
        final accountMode = ref.read(accountModeProvider);
        // The license is still loading: account mode or not is not known yet.
        if (accountMode == null) return null;
        // The subscribe screen signs in itself, and stays open while the
        // device becomes an account (its license is a subscription before the
        // claimed session is reported).
        if (flow == AccountFlow.subscribe && on('/settings/license/subscribe')) return null;
        // Only a device without a shop starts a flow (see ProfileTypeScreen).
        final inFlow = flow != null && flow != AccountFlow.subscribe && profile == null &&
            ref.read(authRepositoryProvider).enabled;
        if (accountMode || inFlow) return on('/login') ? null : '/login';
      }
      if (on('/login')) return '/';

      if (profileAsync.isLoading) return null;

      if (profile == null) {
        // A new device has no shop until its first sync: don't offer to create
        // a second shop before the existing one had a chance to arrive.
        if (signedIn && ref.read(syncStateProvider).value?.hasSynced != true) {
          return on('/syncing') ? null : '/syncing';
        }
        if (signedIn) {
          // Signed in to join a shop: straight to the invite code.
          if (flow == AccountFlow.join) return on('/onboarding/join') ? null : '/onboarding/join';
        } else if (on('/onboarding/join')) {
          // Joining needs an account.
          return '/onboarding';
        }
        return on('/onboarding') ? null : '/onboarding';
      }

      // Profile exists → don't allow going back to onboarding
      if (on('/onboarding') || on('/syncing')) return '/';
      return null;
    },
    routes: [
      GoRoute(path: '/login', builder: (_, _) => const LoginScreen()),
      GoRoute(path: '/conflict', builder: (_, _) => const OwnerConflictScreen()),
      GoRoute(path: '/syncing', builder: (_, _) => const SyncingScreen()),

      // ── Onboarding ───────────────────────────────
      GoRoute(
        path: '/onboarding',
        builder: (_, _) => const ProfileTypeScreen(),
        routes: [
          GoRoute(path: 'join', builder: (_, _) => const JoinShopScreen()),
          GoRoute(path: 'license', builder: (_, _) => const LicenseScreen(backPath: '/onboarding')),
          // Restore a shop from Google Drive before creating one.
          GoRoute(path: 'restore', builder: (_, _) => const RestoreScreen(backPath: '/onboarding')),
          // Changes left from a shop the user no longer has access to.
          GoRoute(path: 'rejected', builder: (_, _) => const RejectedScreen(backPath: '/onboarding')),
          GoRoute(
            path: 'details/:type',
            builder: (_, state) {
              final type = state.pathParameters['type']!;
              return BusinessDetailsScreen(businessType: type);
            },
          ),
        ],
      ),

      // ── Main shell with bottom nav ───────────────
      ShellRoute(
        builder: (context, state, child) => HomeShell(child: child),
        routes: [
          GoRoute(
            path: '/',
            pageBuilder: (_, _) => const NoTransitionPage(
              child: PosScreen(),
            ),
          ),
          GoRoute(
            path: '/inventory',
            pageBuilder: (_, _) => const NoTransitionPage(
              child: ProductListScreen(),
            ),
            routes: [
              GoRoute(
                path: 'add',
                builder: (_, _) => const ProductFormScreen(),
              ),
              GoRoute(
                path: 'edit/:id',
                builder: (_, state) => ProductFormScreen(
                  productId: state.pathParameters['id'],
                ),
              ),
            ],
          ),
          GoRoute(
            path: '/sales',
            pageBuilder: (_, _) => const NoTransitionPage(
              child: SaleHistoryScreen(),
            ),
          ),
          GoRoute(
            path: '/settings',
            pageBuilder: (_, _) => const NoTransitionPage(
              child: SettingsScreen(),
            ),
            routes: [
              GoRoute(path: 'staff', builder: (_, _) => const StaffScreen()),
              GoRoute(
                path: 'license',
                builder: (_, _) => const LicenseScreen(),
                routes: [
                  GoRoute(path: 'subscribe', builder: (_, _) => const SubscribeScreen()),
                ],
              ),
              GoRoute(path: 'export', builder: (_, _) => const ExportScreen()),
              GoRoute(
                path: 'backup',
                builder: (_, _) => const BackupScreen(),
                routes: [
                  GoRoute(path: 'restore', builder: (_, _) => const RestoreScreen()),
                ],
              ),
              GoRoute(
                path: 'rejected',
                builder: (_, _) => const RejectedScreen(),
                routes: [
                  GoRoute(
                    path: 'fix/:id',
                    builder: (_, state) => ProductFormScreen(
                      fixProductId: state.pathParameters['id'],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ],
  );
  ref.onDispose(() {
    router.dispose();
    refresh.dispose();
  });
  return router;
});
