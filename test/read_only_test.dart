import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/data_exceptions.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/write_guard.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/router/app_router.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/inventory/providers/inventory_providers.dart';
import 'package:busybuddy/features/inventory/screens/product_list_screen.dart';
import 'package:busybuddy/features/license/screens/license_screen.dart';
import 'package:busybuddy/features/license/widgets/read_only_banner.dart';
import 'package:busybuddy/features/profile/screens/profile_type_screen.dart';
import 'package:busybuddy/features/sales/providers/sales_providers.dart';
import 'package:busybuddy/features/sales/screens/pos_screen.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:busybuddy/features/sync/providers/rejected_providers.dart';
import 'package:busybuddy/main.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth;
import 'data_integrity_test.dart' show db, plain, product, profile, variant, sell;
import 'test_db.dart';

final _t0 = DateTime.utc(2026, 12, 1, 9);

LicenseStatus _status(LicenseKind kind, {int day = 0, bool signedIn = false}) => LicenseStatus(
    kind: kind,
    trialEndsAt: _t0.add(const Duration(days: 15)),
    now: _t0.add(Duration(days: day)),
    signedIn: signedIn);

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseStatus? status)
      : super(status == null ? const AsyncValue.loading() : AsyncValue.data(status));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Reads the license again on refresh: the trial ended while the app was away.
class _EndingLicense extends _FakeLicense {
  _EndingLicense() : super(_status(LicenseKind.trial, day: 14));

  @override
  Future<void> refresh() async => state = AsyncValue.data(_status(LicenseKind.trial, day: 15));
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile([BusinessProfile? shop = profile]) : super(AsyncValue.data(shop));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Override _license(LicenseStatus? status) => licenseProvider.overrideWith((_) => _FakeLicense(status));

void main() {
  tearDown(() => WriteGuard.allowed = true);

  group('canWriteProvider truth table', () {
    final cases = <(String, LicenseStatus?, bool)>[
      ('active trial', _status(LicenseKind.trial, day: 14), true),
      ('expired trial', _status(LicenseKind.trial, day: 15), false),
      ('long expired trial', _status(LicenseKind.trial, day: 90), false),
      ('one-time license', _status(LicenseKind.oneTime, day: 90), true),
      ('subscription', _status(LicenseKind.subscription, day: 90), true),
      ('staff', _status(LicenseKind.staff, day: 90), true),
      ('none, no account', _status(LicenseKind.none), false),
      ('none, signed in (placeholder for server entitlement)', _status(LicenseKind.none, signedIn: true), true),
      ('expired trial, signed in', _status(LicenseKind.trial, day: 20, signedIn: true), false),
      ('loading', null, true),
    ];
    for (final (name, status, expected) in cases) {
      test('$name: ${expected ? 'writable' : 'read-only'}', () {
        final container = ProviderContainer(overrides: [_license(status)]);
        addTearDown(container.dispose);
        expect(container.read(canWriteProvider), expected);
        // The DAOs' backstop follows the same answer.
        expect(WriteGuard.allowed, expected);
      });
    }
  });

  group('DAO backstop', () {
    useTestDatabase();

    setUp(() async {
      await BusinessProfileDao().insert(profile);
      await ProductDao().saveWithVariants(product, isNew: true, variants: [variant]);
      await ProductDao().saveWithVariants(plain, isNew: true);
      WriteGuard.allowed = false;
    });

    Future<void> rejects(Future<Object?> Function() write) =>
        expectLater(write(), throwsA(isA<ReadOnlyException>()));

    test('every shop-data write throws ReadOnlyException and writes nothing', () async {
      final sale = Sale(id: 'sale-1', profileId: profile.id, createdAt: DateTime.now(), totalMinor: 100);
      const movement = StockMovement(
          id: 'm-1',
          profileId: 'profile-1',
          productId: 'product-2',
          delta: 1,
          reason: StockMovementReason.restock);

      await rejects(() => sell(plain));
      await rejects(() => SaleDao().insert(sale));
      await rejects(() => SaleDao().delete('sale-1'));
      await rejects(() => ProductDao().insert(plain.copyWith(id: 'product-3')));
      await rejects(() => ProductDao().update(plain.copyWith(name: 'Changed'), plain.id));
      await rejects(() => ProductDao().delete(plain.id));
      await rejects(() => ProductDao().archive(plain.id));
      await rejects(() => ProductDao().updateStock(plain.id, 3));
      await rejects(() => ProductDao().saveWithVariants(plain.copyWith(name: 'Changed'), isNew: false));
      await rejects(() => ProductVariantDao().update(variant.copyWith(stockQty: 1), variant.id));
      await rejects(() => ProductVariantDao().delete(variant.id));
      await rejects(() => StockMovementDao().insert(movement));
      await rejects(() => StockMovementDao()
          .record(profileId: 'profile-1', productId: 'product-2', delta: 1, reason: StockMovementReason.restock));
      await rejects(() => CustomerDao().insert(const Customer(id: 'c-1', profileId: 'profile-1', name: 'Asha')));
      await rejects(() => CustomerDao().delete('c-1'));
      await rejects(() => ExpenseDao().delete('e-1'));
      await rejects(() => SupplierDao().delete('s-1'));
      await rejects(() => BusinessProfileDao().update(profile.copyWith(name: 'Changed'), profile.id));

      expect(await SaleDao().count(), 0);
      expect(await StockMovementDao().getByProduct(plain.id), hasLength(1)); // the initial one
      final saved = await ProductDao().getById(plain.id);
      expect(saved?.name, plain.name);
      expect(saved?.stockQty, plain.stockQty);
      expect(saved?.archived, isFalse);
      expect(await ProductDao().getById('product-3'), isNull);
      expect(await ProductVariantDao().getById(variant.id), isNotNull);
      expect((await BusinessProfileDao().getById(profile.id))?.name, profile.name);
    });

    test('reads keep working', () async {
      expect(await ProductDao().getById(plain.id), isNotNull);
      expect(await ProductDao().getAll(), hasLength(2));
      expect(await SaleDao().getByProfile(profile.id), isEmpty);
      expect(await SaleDao().getTodayTotalMinor(profile.id), 0);
      expect(await StockMovementDao().getByProduct(plain.id), isNotEmpty);
    });

    test('writes that are not shop data keep working', () async {
      await LicenseStore.clear(await db);
      await LicenseStore.load(await db, _t0, signedIn: false);
      await LicenseStore.setKind(await db, LicenseKind.oneTime);
      final row = await LicenseStore.read(await db);
      expect(row?.kind, LicenseKind.oneTime);
      // Local bookkeeping tables.
      await (await db).execute("INSERT INTO image_queue (id, op, path, created_at) VALUES ('q', 'upload', 'p', 't')");
    });

    test('writing works again once writable', () async {
      WriteGuard.allowed = true;
      await sell(plain);
      expect(await SaleDao().count(), 1);
    });
  });

  group('widgets when read-only', () {
    final products = [plain];

    Widget app(Widget home, {LicenseStatus? status, List<Override> extra = const []}) => ProviderScope(
          overrides: [
            _license(status ?? _status(LicenseKind.trial, day: 20)),
            activeProfileProvider.overrideWith((_) => _FakeProfile()),
            posProductListProvider.overrideWith((_) async => products),
            productListProvider.overrideWith((_) async => products),
            avgSellingPriceProvider.overrideWith((_) async => <String, int>{}),
            shopStockProvider.overrideWith((_) async => (
                  products: <String, Product>{},
                  variants: <String, ProductVariant>{},
                )),
            todayTotalProvider.overrideWith((_) async => 0),
            isOwnerProvider.overrideWithValue(true),
            ...extra,
          ],
          child: MaterialApp(theme: AppTheme.lightTheme, home: home),
        );

    testWidgets('POS: the product tile and Charge do nothing', (tester) async {
      final cart = CartNotifier()..addItem(plain);
      await tester.pumpWidget(app(const Scaffold(body: PosScreen()), extra: [cartProvider.overrideWith((_) => cart)]));
      await tester.pumpAndSettle();

      final charge = tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Charge'));
      expect(charge.onPressed, isNull);

      // The tile is greyed and ignores taps: the cart keeps its one line.
      await tester.tap(find.text(plain.name).first, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(cart.items.single.qty, 1);
    });

    testWidgets('POS: Charge works while writable', (tester) async {
      final cart = CartNotifier()..addItem(plain);
      await tester.pumpWidget(app(const Scaffold(body: PosScreen()),
          status: _status(LicenseKind.oneTime, day: 20), extra: [cartProvider.overrideWith((_) => cart)]));
      await tester.pumpAndSettle();
      final charge = tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Charge'));
      expect(charge.onPressed, isNotNull);
    });

    testWidgets('Inventory: Add Product is disabled, a product still opens', (tester) async {
      await tester.pumpWidget(app(const ProductListScreen()));
      await tester.pumpAndSettle();
      final fab = tester.widget<FloatingActionButton>(find.byType(FloatingActionButton));
      expect(fab.onPressed, isNull);
      expect(find.text(plain.name), findsOneWidget);
    });

    testWidgets('Inventory: Add Product is enabled while writable', (tester) async {
      await tester.pumpWidget(app(const ProductListScreen(), status: _status(LicenseKind.trial, day: 3)));
      await tester.pumpAndSettle();
      expect(tester.widget<FloatingActionButton>(find.byType(FloatingActionButton)).onPressed, isNotNull);
    });

    testWidgets('Settings: selling switch is disabled and the License tile opens the screen', (tester) async {
      final router = GoRouter(routes: [
        GoRoute(path: '/', builder: (_, _) => const SettingsScreen()),
        GoRoute(path: '/settings/license', builder: (_, _) => const LicenseScreen()),
        GoRoute(path: '/settings', builder: (_, _) => const SettingsScreen()),
      ]);
      addTearDown(router.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          _license(_status(LicenseKind.trial, day: 20)),
          activeProfileProvider.overrideWith((_) => _FakeProfile()),
          isOwnerProvider.overrideWithValue(true),
          authRepositoryProvider.overrideWithValue(FakeAuth(enabled: false)),
        ],
        child: MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: router),
      ));
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged, isNull);

      // Below the fold, and the list builds its tiles lazily.
      await tester.scrollUntilVisible(find.byKey(const Key('licenseTile')), 200);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('licenseTile')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('licenseReadOnly')), findsOneWidget);
    });

    testWidgets('Settings: Invite staff is disabled while read-only, Manage staff stays', (tester) async {
      Future<FakeAuth> pump(LicenseStatus status) async {
        final auth = FakeAuth(user: 'user-1');
        await tester.pumpWidget(ProviderScope(
          key: UniqueKey(),
          overrides: [
            _license(status),
            activeProfileProvider.overrideWith((_) => _FakeProfile()),
            isOwnerProvider.overrideWithValue(true),
            authRepositoryProvider.overrideWithValue(auth),
            unsentCountProvider.overrideWithValue(0),
          ],
          child: MaterialApp(theme: AppTheme.lightTheme, home: const SettingsScreen()),
        ));
        await tester.pumpAndSettle();
        return auth;
      }

      ListTile tile(String title) => tester.widget<ListTile>(find.widgetWithText(ListTile, title));

      final readOnly = await pump(_status(LicenseKind.trial, day: 20));
      expect(tile('Invite staff').enabled, isFalse);
      expect(tile('Manage staff').enabled, isTrue);
      await tester.ensureVisible(find.text('Invite staff'));
      await tester.tap(find.text('Invite staff'));
      await tester.pumpAndSettle();
      expect(readOnly.invites, 0);

      final writable = await pump(_status(LicenseKind.trial, day: 3));
      expect(tile('Invite staff').enabled, isTrue);
      await tester.ensureVisible(find.text('Invite staff'));
      await tester.tap(find.text('Invite staff'));
      await tester.pumpAndSettle();
      expect(writable.invites, 1);
    });

    testWidgets('onboarding after the trial: banner opens the license screen, no shop can be created',
        (tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          _license(_status(LicenseKind.trial, day: 20)),
          activeProfileProvider.overrideWith((_) => _FakeProfile(null)),
          authRepositoryProvider.overrideWithValue(FakeAuth(enabled: false)),
        ],
        child: Consumer(
            builder: (_, ref, _) =>
                MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: ref.watch(routerProvider))),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(ProfileTypeScreen), findsOneWidget);

      // The business type cards ignore taps.
      await tester.tap(find.text(BusinessType.values.first.icon), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(ProfileTypeScreen), findsOneWidget);

      await tester.tap(find.byKey(const Key('readOnlyBanner')));
      await tester.pumpAndSettle();
      expect(find.text('Your 15-day trial has ended.'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
    });

    testWidgets('onboarding in a running trial shows no banner and the cards open the details', (tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          _license(_status(LicenseKind.trial, day: 3)),
          activeProfileProvider.overrideWith((_) => _FakeProfile(null)),
          authRepositoryProvider.overrideWithValue(FakeAuth(enabled: false)),
        ],
        child: Consumer(
            builder: (_, ref, _) =>
                MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: ref.watch(routerProvider))),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('readOnlyBanner')), findsNothing);
      await tester.tap(find.text(BusinessType.values.first.icon));
      await tester.pumpAndSettle();
      expect(find.byType(ProfileTypeScreen), findsNothing);
    });

    testWidgets('returning to the app reads the license again, so an ended trial goes read-only',
        (tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          licenseProvider.overrideWith((_) => _EndingLicense()),
          routerProvider.overrideWithValue(
              GoRouter(routes: [GoRoute(path: '/', builder: (_, _) => const Scaffold(body: ReadOnlyBanner()))])),
        ],
        child: const BusyBuddyApp(),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('readOnlyBanner')), findsNothing);

      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('readOnlyBanner')), findsOneWidget);
      expect(WriteGuard.allowed, isFalse);
    });

    testWidgets('the banner shows only when read-only and opens the license screen', (tester) async {
      final router = GoRouter(routes: [
        GoRoute(path: '/', builder: (_, _) => const Scaffold(body: ReadOnlyBanner())),
        GoRoute(path: '/settings/license', builder: (_, _) => const LicenseScreen()),
      ]);
      addTearDown(router.dispose);
      Widget wrap(LicenseStatus status) => ProviderScope(
            key: UniqueKey(),
            overrides: [_license(status), activeProfileProvider.overrideWith((_) => _FakeProfile(null))],
            child: MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: router),
          );

      await tester.pumpWidget(wrap(_status(LicenseKind.oneTime)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('readOnlyBanner')), findsNothing);

      await tester.pumpWidget(wrap(_status(LicenseKind.trial, day: 16)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('readOnlyBanner')), findsOneWidget);
      await tester.tap(find.byKey(const Key('readOnlyBanner')));
      await tester.pumpAndSettle();
      expect(find.text('Your 15-day trial has ended.'), findsOneWidget);
    });
  });

  group('license screen', () {
    Future<void> pump(WidgetTester tester, LicenseStatus status) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [_license(status), activeProfileProvider.overrideWith((_) => _FakeProfile(null))],
        child: MaterialApp(theme: AppTheme.lightTheme, home: const LicenseScreen()),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('a running trial shows the days left and both choices', (tester) async {
      await pump(tester, _status(LicenseKind.trial, day: 3));
      expect(find.text('Free trial'), findsOneWidget);
      expect(find.text('12 days left of your 15-day trial.'), findsOneWidget);
      expect(find.byKey(const Key('licenseReadOnly')), findsNothing);
      // No billing in this build: the lifetime license is not available.
      expect(find.byKey(const Key('licenseOneTime')), findsOneWidget);
      expect(find.textContaining('Not available in this version'), findsOneWidget);
      expect(find.byKey(const Key('licenseSubscription')), findsOneWidget);
      expect(find.textContaining('Needs the online version'), findsOneWidget);
    });

    testWidgets('an ended trial says so and that the app is read-only', (tester) async {
      await pump(tester, _status(LicenseKind.trial, day: 15));
      expect(find.text('Your 15-day trial has ended.'), findsOneWidget);
      expect(find.byKey(const Key('licenseReadOnly')), findsOneWidget);
    });

    testWidgets('a one-time license is offered only the move to a subscription', (tester) async {
      await pump(tester, _status(LicenseKind.oneTime, day: 40));
      expect(find.text('One-time license'), findsOneWidget);
      expect(find.text('Move to a subscription'), findsOneWidget);
      expect(find.byKey(const Key('licenseSubscription')), findsOneWidget);
      expect(find.byKey(const Key('licenseOneTime')), findsNothing);
    });
  });
}
