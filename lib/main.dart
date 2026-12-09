import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'core/app_restart.dart';
import 'core/auth/auth_repository.dart';
import 'core/backup/backup_providers.dart';
import 'core/backup/backup_schedule.dart';
import 'core/billing/billing.dart';
import 'core/billing/revenuecat_billing.dart';
import 'core/billing/revenuecat_subscription_store.dart';
import 'core/billing/subscription.dart';
import 'core/db/database_helper.dart';
import 'core/db/supabase_connector.dart';
import 'core/images/image_providers.dart';
import 'core/images/product_image_store.dart';
import 'core/db/sync_session.dart';
import 'core/providers/core_providers.dart';
import 'core/providers/license_provider.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/theme_mode_provider.dart';
import 'core/router/app_router.dart';

// Backend config, passed at build time from a gitignored env/<env>.json (public
// values only; see env/example.json):
//   flutter run --flavor qa --dart-define-from-file=env/qa.json
// Release builds always pass them. Whether a device uses the backend is decided
// at run time (account mode, see isAccountMode): a trial or one-time device runs
// on the local database only, without sign-in. Without the values every device
// runs locally.
const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _powerSyncUrl = String.fromEnvironment('POWERSYNC_URL');

// RevenueCat's public Android SDK key (starts with `goog_`), for buying the
// one-time license and the monthly subscription through Google Play
// (docs/licensing-setup.md, docs/subscription-setup.md). Without it, or off
// Android, the license screen shows purchases as not available.
const _revenueCatApiKey = String.fromEnvironment('REVENUECAT_API_KEY');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Lock to portrait on mobile
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);

  // The router needs to know before the first frame whether a stored session
  // exists. Initializing reads it from the device, so it works offline.
  final backend = await _initAuth();
  // Read before the first frame, so it already uses the saved theme.
  final preferences = await _loadPreferences();
  final billing = await _initBilling();
  // The daily Google Drive backup of a local shop runs through WorkManager.
  await WorkmanagerBackupScheduler.initialize();
  // A restore from Google Drive rebuilds the whole app on the new data.
  runApp(AppRestart(
    builder: (_) => ProviderScope(
      overrides: [
        preferencesProvider.overrideWithValue(preferences),
        if (billing != null) ...[
          billingRepositoryProvider.overrideWithValue(billing),
          // The subscription is bought into an account: only with a backend.
          if (backend != null) subscriptionStoreProvider.overrideWithValue(RevenueCatSubscriptionStore()),
        ],
        if (backend != null) ...[
          authRepositoryProvider.overrideWithValue(backend.auth),
          productImageStoreProvider.overrideWithValue(backend.images),
        ],
      ],
      child: const BusyBuddyApp(),
    ),
  ));
}

Future<SharedPreferences?> _loadPreferences() async {
  try {
    return await SharedPreferences.getInstance();
  } catch (e) {
    debugPrint('Device preferences unavailable: $e');
    return null;
  }
}

/// Starts RevenueCat for the one-time license, on Android with a key only.
Future<BillingRepository?> _initBilling() async {
  if (_revenueCatApiKey.isEmpty || kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
  return RevenueCatBillingRepository.start(_revenueCatApiKey);
}

/// Starts Supabase Auth when a backend is configured, and syncing for a device
/// in account mode (see [SyncSession]). Returns null when no backend is
/// configured, or it cannot start: the app then runs on the local database
/// only, without sign-in.
Future<({AuthRepository auth, ProductImageStore images})?> _initAuth() async {
  if (_supabaseUrl.isEmpty || _supabaseAnonKey.isEmpty || _powerSyncUrl.isEmpty) return null;
  try {
    await Supabase.initialize(url: _supabaseUrl, publishableKey: _supabaseAnonKey);
  } catch (e) {
    debugPrint('Backend not started, running locally: $e');
    return null;
  }
  final client = Supabase.instance.client;
  final images = ProductImageStore(client, directory: DatabaseHelper().productImageDir);
  final sync = SyncSession(client, SupabaseConnector(client, powerSyncUrl: _powerSyncUrl, images: images));
  // Decide before the first frame whether the stored session may use the
  // local data (see SyncSession).
  await sync.init();
  return (auth: SupabaseAuthRepository(client, sync: sync), images: images);
}

class BusyBuddyApp extends ConsumerStatefulWidget {
  const BusyBuddyApp({super.key});

  @override
  ConsumerState<BusyBuddyApp> createState() => _BusyBuddyAppState();
}

class _BusyBuddyAppState extends ConsumerState<BusyBuddyApp> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: () => ref.read(licenseProvider.notifier).refresh());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    // Starts the trial on the first launch. Watching canWrite also keeps the
    // DAOs' read-only backstop in step with the license.
    ref.watch(canWriteProvider);
    ref.watch(backupScheduleKeeperProvider);

    return MaterialApp.router(
      title: 'BusyBuddy',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: ref.watch(themeModeProvider),
      // For screens without an app bar; app bars set the same style.
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: AppTheme.overlayStyle(Theme.of(context).brightness),
        child: child!,
      ),
      routerConfig: router,
    );
  }
}
