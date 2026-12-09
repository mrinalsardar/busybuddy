import 'dart:async';

import 'package:busybuddy/core/billing/billing.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/license/license_purchase.dart';
import 'package:busybuddy/features/license/screens/license_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth, FakeProfileDao;
import 'test_db.dart';

final _t0 = DateTime.utc(2026, 12, 1, 9);

/// Stands in for the store: no test calls the real one.
class FakeBilling implements BillingRepository {
  FakeBilling({
    this.available = true,
    this.price = '₹999.00',
    this.buyResult = const BillingResult(BillingOutcome.success, purchaseToken: 'token-1'),
    this.restoreResult = const BillingResult(BillingOutcome.success, purchaseToken: 'token-1'),
    this.entitlement = Entitlement.unknown,
    this.checkThrows = false,
  });

  @override
  final bool available;
  String? price;
  BillingResult buyResult;
  BillingResult restoreResult;
  Entitlement entitlement;
  bool checkThrows;
  int buys = 0;
  int restores = 0;
  int priceLoads = 0;
  final changes = StreamController<Entitlement>.broadcast();

  @override
  Future<String?> lifetimePrice() async {
    priceLoads++;
    return price;
  }

  @override
  Future<BillingResult> buyLifetime() async {
    buys++;
    return buyResult;
  }

  @override
  Future<BillingResult> restore() async {
    restores++;
    return restoreResult;
  }

  @override
  Future<Entitlement> checkEntitlement() async {
    if (checkThrows) throw Exception('offline');
    return entitlement;
  }

  @override
  Stream<Entitlement> get entitlementChanges => changes.stream;
}

void main() {
  useTestDatabase(close: false);

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  group('buy and restore', () {
    late DateTime now;

    Future<LicenseNotifier> notifier({bool signedIn = false}) async {
      final n = LicenseNotifier(signedIn: () => signedIn, clock: () => now, allowOverride: false);
      addTearDown(n.dispose);
      await n.refresh();
      return n;
    }

    Future<LicenseState> stored() async => (await LicenseStore.read(await DatabaseHelper().database))!;

    setUp(() => now = _t0);

    test('a purchase in the trial unlocks the device and outlives the trial', () async {
      now = _t0.add(const Duration(days: 3));
      final n = await notifier();
      final report = await buyLifetime(FakeBilling(), n);
      expect(report.unlocked, isTrue);
      expect(report.message, contains('unlocked'));
      expect(n.state.requireValue.kind, LicenseKind.oneTime);
      final row = await stored();
      expect(row.kind, LicenseKind.oneTime);
      expect(row.purchaseToken, 'token-1');
      expect(row.verifiedAt, now);
      expect(row.firstLaunchAt, _t0.add(const Duration(days: 3)));

      // Long after the trial would have ended.
      now = _t0.add(const Duration(days: 60));
      await n.refresh();
      final s = n.state.requireValue;
      expect(s.kind, LicenseKind.oneTime);
      expect(s.isLicensed, isTrue);
      expect(s.canWrite, isTrue);
    });

    test('a purchase after the trial ended makes the device writable again', () async {
      await notifier();
      now = _t0.add(const Duration(days: 20));
      final n = await notifier();
      expect(n.state.requireValue.canWrite, isFalse);
      expect((await buyLifetime(FakeBilling(), n)).unlocked, isTrue);
      expect(n.state.requireValue.canWrite, isTrue);
    });

    test('a device of kind none without an account can buy', () async {
      final db = await DatabaseHelper().database;
      await LicenseStore.load(db, _t0, signedIn: false);
      await LicenseStore.setKind(db, LicenseKind.none);
      final n = await notifier();
      expect(n.state.requireValue.canWrite, isFalse);
      expect((await buyLifetime(FakeBilling(), n)).unlocked, isTrue);
      expect((await stored()).kind, LicenseKind.oneTime);
    });

    test('a cancelled purchase changes nothing', () async {
      final n = await notifier();
      final report = await buyLifetime(FakeBilling(buyResult: const BillingResult(BillingOutcome.cancelled)), n);
      expect(report.unlocked, isFalse);
      expect(report.message, 'Purchase cancelled. You were not charged.');
      expect((await stored()).kind, LicenseKind.trial);
    });

    test('a pending purchase unlocks nothing, even after the trial', () async {
      await notifier();
      now = _t0.add(const Duration(days: 16));
      final n = await notifier();
      final report = await buyLifetime(FakeBilling(buyResult: const BillingResult(BillingOutcome.pending)), n);
      expect(report.pending, isTrue);
      expect(report.unlocked, isFalse);
      expect(report.message, contains('pending'));
      expect(n.state.requireValue.kind, LicenseKind.trial);
      expect(n.state.requireValue.canWrite, isFalse);
      final row = await stored();
      expect(row.kind, LicenseKind.trial);
      expect(row.purchaseToken, isNull);
    });

    test('already owned: restores the purchase instead', () async {
      final billing = FakeBilling(
          buyResult: const BillingResult(BillingOutcome.alreadyOwned),
          restoreResult: const BillingResult(BillingOutcome.success, purchaseToken: 'token-old'));
      final n = await notifier();
      final report = await buyLifetime(billing, n);
      expect(billing.restores, 1);
      expect(report.unlocked, isTrue);
      expect(report.message, contains('already own'));
      expect((await stored()).purchaseToken, 'token-old');
    });

    test('already owned but the restore finds nothing: points to Restore purchase', () async {
      final billing = FakeBilling(
          buyResult: const BillingResult(BillingOutcome.alreadyOwned),
          restoreResult: const BillingResult(BillingOutcome.networkError));
      final n = await notifier();
      final report = await buyLifetime(billing, n);
      expect(report.unlocked, isFalse);
      expect(report.message, contains('Restore purchase'));
      expect((await stored()).kind, LicenseKind.trial);
    });

    test('restore on a new phone unlocks the device', () async {
      now = _t0.add(const Duration(days: 30));
      final n = await notifier();
      final report = await restoreLifetime(FakeBilling(), n);
      expect(report.unlocked, isTrue);
      expect(report.message, startsWith('Purchase restored'));
      expect((await stored()).kind, LicenseKind.oneTime);
      expect(n.state.requireValue.canWrite, isTrue);
    });

    test('restore with no purchase changes nothing', () async {
      final n = await notifier();
      final report =
          await restoreLifetime(FakeBilling(restoreResult: const BillingResult(BillingOutcome.notOwned)), n);
      expect(report.unlocked, isFalse);
      expect(report.message, startsWith('No lifetime license was found'));
      expect((await stored()).kind, LicenseKind.trial);
    });

    test('errors give plain messages and change nothing', () async {
      final n = await notifier();
      final cases = <BillingOutcome, String>{
        BillingOutcome.networkError: 'Could not reach Google Play',
        BillingOutcome.failed: 'could not be completed',
        BillingOutcome.unavailable: 'not available',
      };
      for (final MapEntry(key: outcome, value: text) in cases.entries) {
        final report = await buyLifetime(FakeBilling(buyResult: BillingResult(outcome)), n);
        expect(report.unlocked, isFalse, reason: '$outcome');
        expect(report.message, contains(text), reason: '$outcome');
      }
      expect((await stored()).kind, LicenseKind.trial);
    });

    test('an active entitlement does not change a signed-in or staff device', () async {
      final signedIn = await notifier(signedIn: true);
      expect(signedIn.state.requireValue.kind, LicenseKind.none);
      expect(await signedIn.applyEntitlement(const Entitlement(EntitlementState.active)), isFalse);
      expect((await stored()).kind, LicenseKind.none);

      await LicenseStore.setKind(await DatabaseHelper().database, LicenseKind.staff);
      final staff = await notifier();
      expect(await staff.applyEntitlement(const Entitlement(EntitlementState.active)), isFalse);
      expect((await stored()).kind, LicenseKind.staff);
    });
  });

  group('store re-check', () {
    /// A license row created [age] ago, of [kind].
    Future<void> seed(Duration age, LicenseKind kind) async {
      final db = await DatabaseHelper().database;
      final created = DateTime.now().toUtc().subtract(age);
      await LicenseStore.load(db, created, signedIn: false);
      if (kind == LicenseKind.oneTime) {
        await LicenseStore.setOneTime(db, purchaseToken: 'token-1', verifiedAt: created);
      } else {
        await LicenseStore.setKind(db, kind);
      }
    }

    ProviderContainer start(FakeBilling billing) {
      addTearDown(billing.changes.close);
      final container = ProviderContainer(overrides: [
        authRepositoryProvider.overrideWithValue(FakeAuth()),
        businessProfileDaoProvider.overrideWithValue(FakeProfileDao()),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
        billingRepositoryProvider.overrideWithValue(billing),
      ]);
      addTearDown(container.dispose);
      container.listen(licenseProvider, (_, _) {});
      return container;
    }

    Future<LicenseStatus> settled(ProviderContainer container) async {
      await until(() => container.read(licenseProvider).hasValue);
      // Let the startup check and the row's change notification pass.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return container.read(licenseProvider).requireValue;
    }

    test('offline at startup: a one_time device keeps its license', () async {
      await seed(const Duration(days: 40), LicenseKind.oneTime);
      final s = await settled(start(FakeBilling(entitlement: Entitlement.unknown)));
      expect(s.kind, LicenseKind.oneTime);
      expect(s.canWrite, isTrue);
    });

    test('a failing check at startup keeps the license', () async {
      await seed(const Duration(days: 40), LicenseKind.oneTime);
      final s = await settled(start(FakeBilling(checkThrows: true)));
      expect(s.kind, LicenseKind.oneTime);
    });

    test('no entitlement for this install (restored elsewhere) keeps the license', () async {
      await seed(const Duration(days: 40), LicenseKind.oneTime);
      final s = await settled(start(FakeBilling(entitlement: const Entitlement(EntitlementState.notOwned))));
      expect(s.kind, LicenseKind.oneTime);
    });

    test('refunded (inactive) at startup: back to the ended trial, read-only', () async {
      await seed(const Duration(days: 40), LicenseKind.oneTime);
      final s = await settled(start(FakeBilling(entitlement: const Entitlement(EntitlementState.inactive))));
      expect(s.kind, LicenseKind.trial);
      expect(s.trialExpired, isTrue);
      expect(s.canWrite, isFalse);
      final row = await LicenseStore.read(await DatabaseHelper().database);
      expect(row!.kind, LicenseKind.trial);
      expect(row.purchaseToken, isNull);
    });

    test('an inactive entitlement does not touch a trial device', () async {
      await seed(const Duration(days: 2), LicenseKind.trial);
      final s = await settled(start(FakeBilling(entitlement: const Entitlement(EntitlementState.inactive))));
      expect(s.kind, LicenseKind.trial);
      expect(s.canWrite, isTrue);
    });

    test('an active entitlement at startup unlocks a trial device (pending completed while closed)', () async {
      await seed(const Duration(days: 20), LicenseKind.trial);
      final s = await settled(
          start(FakeBilling(entitlement: const Entitlement(EntitlementState.active, purchaseToken: 'token-9'))));
      expect(s.kind, LicenseKind.oneTime);
      expect(s.canWrite, isTrue);
    });

    test('a pending purchase unlocks only when the store reports it complete', () async {
      await seed(const Duration(days: 20), LicenseKind.trial);
      final billing = FakeBilling();
      final container = start(billing);
      expect((await settled(container)).canWrite, isFalse);

      billing.changes.add(const Entitlement(EntitlementState.notOwned));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(container.read(licenseProvider).requireValue.kind, LicenseKind.trial);

      billing.changes.add(const Entitlement(EntitlementState.active, purchaseToken: 'token-2'));
      await until(() => container.read(licenseProvider).requireValue.kind == LicenseKind.oneTime);
      expect(container.read(licenseProvider).requireValue.canWrite, isTrue);
      final row = await LicenseStore.read(await DatabaseHelper().database);
      expect(row!.purchaseToken, 'token-2');
    });

    test('a refund reported while the app runs takes the license away', () async {
      await seed(const Duration(days: 40), LicenseKind.oneTime);
      final billing = FakeBilling();
      final container = start(billing);
      expect((await settled(container)).kind, LicenseKind.oneTime);
      billing.changes.add(const Entitlement(EntitlementState.inactive));
      await until(() => container.read(licenseProvider).requireValue.kind == LicenseKind.trial);
      expect(container.read(licenseProvider).requireValue.canWrite, isFalse);
    });
  });

  group('license screen', () {
    LicenseStatus status(LicenseKind kind, {int day = 0, bool signedIn = false}) => LicenseStatus(
        kind: kind, trialEndsAt: _t0.add(const Duration(days: 15)), now: _t0.add(Duration(days: day)), signedIn: signedIn);

    Future<_FakeLicense> pump(WidgetTester tester, LicenseStatus s, BillingRepository billing) async {
      final license = _FakeLicense(s);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          licenseProvider.overrideWith((_) => license),
          activeProfileProvider.overrideWith((_) => _FakeProfile()),
          billingRepositoryProvider.overrideWithValue(billing),
        ],
        child: MaterialApp(theme: AppTheme.lightTheme, home: const LicenseScreen()),
      ));
      await tester.pumpAndSettle();
      return license;
    }

    final buy = find.text('Buy lifetime license');
    final restore = find.byKey(const Key('licenseRestore'));

    for (final (name, s) in [
      ('a running trial', status(LicenseKind.trial, day: 3)),
      ('an ended trial', status(LicenseKind.trial, day: 20)),
      ('kind none without an account', status(LicenseKind.none)),
    ]) {
      testWidgets('$name is offered the lifetime license with the store price', (tester) async {
        await pump(tester, s, FakeBilling());
        expect(buy, findsOneWidget);
        expect(find.textContaining('₹999.00'), findsWidgets);
        expect(restore, findsOneWidget);
        expect(find.byKey(const Key('licenseSubscription')), findsOneWidget);
        // This build has no backend: the subscription needs one.
        expect(find.textContaining('Needs the online version'), findsOneWidget);
      });
    }

    for (final (name, s) in [
      ('a staff device', status(LicenseKind.staff)),
      ('a signed-in device', status(LicenseKind.none, signedIn: true)),
      ('a one-time device', status(LicenseKind.oneTime, day: 40)),
      ('a subscription device', status(LicenseKind.subscription)),
    ]) {
      testWidgets('$name is not offered the lifetime license', (tester) async {
        await pump(tester, s, FakeBilling());
        expect(find.byKey(const Key('licenseOneTime')), findsNothing);
        expect(restore, findsNothing);
      });
    }

    testWidgets('a signed-in device still sees the subscription', (tester) async {
      await pump(tester, status(LicenseKind.none, signedIn: true), FakeBilling());
      expect(find.byKey(const Key('licenseSubscription')), findsOneWidget);
    });

    testWidgets('without billing the lifetime license shows as not available', (tester) async {
      final billing = FakeBilling(available: false);
      await pump(tester, status(LicenseKind.trial, day: 20), billing);
      final tile = tester.widget<ListTile>(find.byKey(const Key('licenseOneTime')));
      expect(tile.enabled, isFalse);
      expect(find.textContaining('Not available in this version of the app'), findsOneWidget);
      expect(restore, findsNothing);
      expect(billing.priceLoads, 0);
    });

    testWidgets('buying unlocks the device and shows the thank-you message', (tester) async {
      final billing = FakeBilling();
      await pump(tester, status(LicenseKind.trial, day: 20), billing);
      expect(find.byKey(const Key('licenseReadOnly')), findsOneWidget);
      await tester.tap(buy);
      await tester.pumpAndSettle();
      expect(billing.buys, 1);
      expect(find.text('Thank you! The lifetime license is unlocked on this device.'), findsOneWidget);
      expect(find.text('One-time license'), findsOneWidget);
      expect(find.byKey(const Key('licenseReadOnly')), findsNothing);
      expect(buy, findsNothing);
    });

    testWidgets('a pending payment shows as pending and unlocks nothing', (tester) async {
      final billing = FakeBilling(buyResult: const BillingResult(BillingOutcome.pending));
      final license = await pump(tester, status(LicenseKind.trial, day: 20), billing);
      await tester.tap(buy);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('licensePending')), findsOneWidget);
      expect(find.textContaining('Your payment is pending'), findsOneWidget);
      expect(license.applied, isEmpty);
      expect(find.byKey(const Key('licenseReadOnly')), findsOneWidget);
      expect(buy, findsOneWidget);
    });

    testWidgets('restore unlocks the device', (tester) async {
      final billing = FakeBilling();
      await pump(tester, status(LicenseKind.trial, day: 20), billing);
      await tester.tap(restore);
      await tester.pumpAndSettle();
      expect(billing.restores, 1);
      expect(find.text('Purchase restored. The lifetime license is unlocked on this device.'), findsOneWidget);
      expect(find.text('One-time license'), findsOneWidget);
    });

    testWidgets('a price that could not load can be loaded again', (tester) async {
      final billing = FakeBilling(price: null);
      await pump(tester, status(LicenseKind.trial, day: 3), billing);
      expect(find.textContaining('Could not load the price'), findsOneWidget);
      billing.price = '₹999.00';
      await tester.tap(buy);
      await tester.pumpAndSettle();
      expect(billing.buys, 0);
      expect(find.textContaining('₹999.00, paid once'), findsOneWidget);
    });
  });
}

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseStatus status) : super(AsyncValue.data(status));

  final applied = <Entitlement>[];

  @override
  Future<bool> applyEntitlement(Entitlement entitlement) async {
    applied.add(entitlement);
    final s = state.requireValue;
    if (entitlement.state != EntitlementState.active) return s.kind == LicenseKind.oneTime;
    state = AsyncValue.data(
        LicenseStatus(kind: LicenseKind.oneTime, trialEndsAt: s.trialEndsAt, now: s.now, signedIn: s.signedIn));
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile() : super(const AsyncValue.data(null));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
