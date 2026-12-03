import 'dart:async';

import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'auth_test.dart' show FakeAuth, FakeProfileDao, shop;
import 'test_db.dart';

final _t0 = DateTime.utc(2026, 12, 1, 9);

void main() {
  useTestDatabase();

  Future<LicenseNotifier> notifier(DateTime Function() clock,
      {bool signedIn = false, bool allowOverride = false}) async {
    final n = LicenseNotifier(signedIn: () => signedIn, clock: clock, allowOverride: allowOverride);
    addTearDown(n.dispose);
    await n.refresh();
    return n;
  }

  LicenseStatus status(LicenseNotifier n) => n.state.requireValue;

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  group('trial clock', () {
    test('first launch starts a 15-day trial', () async {
      final s = status(await notifier(() => _t0));
      expect(s.kind, LicenseKind.trial);
      expect(s.trialEndsAt, _t0.add(const Duration(days: 15)));
      expect(s.trialDaysLeft, 15);
      expect(s.trialExpired, isFalse);
      expect(s.isLicensed, isFalse);
      expect(s.hasAccess, isTrue);
    });

    test('the start survives later launches and counts days up', () async {
      await notifier(() => _t0);
      var s = status(await notifier(() => _t0.add(const Duration(days: 3, hours: 1))));
      expect(s.trialEndsAt, _t0.add(const Duration(days: 15)));
      expect(s.trialDaysLeft, 12); // 11 days 23 h left
      s = status(await notifier(() => _t0.add(const Duration(days: 14, hours: 23))));
      expect(s.trialDaysLeft, 1);
    });

    test('expires exactly at first launch + 15 days', () async {
      await notifier(() => _t0);
      final end = _t0.add(const Duration(days: 15));
      var s = status(await notifier(() => end.subtract(const Duration(milliseconds: 1))));
      expect(s.trialExpired, isFalse);
      expect(s.hasAccess, isTrue);
      s = status(await notifier(() => end));
      expect(s.trialExpired, isTrue);
      expect(s.trialDaysLeft, 0);
      expect(s.hasAccess, isFalse);
      expect(s.isLicensed, isFalse);
    });
  });

  group('clock rollback guard', () {
    test('a clock moved back more than a day cannot extend the trial', () async {
      await notifier(() => _t0);
      final late = _t0.add(const Duration(days: 20));
      expect(status(await notifier(() => late)).trialExpired, isTrue);
      // Back to day 2.
      final s = status(await notifier(() => _t0.add(const Duration(days: 2))));
      expect(s.now, late);
      expect(s.trialExpired, isTrue);
    });

    test('max_seen_at keeps the highest time and never goes down', () async {
      await notifier(() => _t0);
      await notifier(() => _t0.add(const Duration(days: 5)));
      await notifier(() => _t0.add(const Duration(days: 1)));
      final stored = await LicenseStore.read(await DatabaseHelper().database);
      expect(stored!.maxSeenAt, _t0.add(const Duration(days: 5)));
      expect(stored.firstLaunchAt, _t0);
    });

    test('a step back of up to a day is tolerated', () async {
      await notifier(() => _t0.add(const Duration(days: 5)));
      final s = status(await notifier(() => _t0.add(const Duration(days: 4, hours: 1))));
      expect(s.now, _t0.add(const Duration(days: 4, hours: 1)));
    });

    test('repeated small steps back do not move the effective time further back', () async {
      await notifier(() => _t0.add(const Duration(days: 5)));
      for (var i = 0; i < 3; i++) {
        await notifier(() => _t0.add(const Duration(days: 4, hours: 1)));
      }
      final stored = await LicenseStore.read(await DatabaseHelper().database);
      expect(stored!.maxSeenAt, _t0.add(const Duration(days: 5)));
    });
  });

  group('staff and existing installs', () {
    test('a signed-in device with no row gets kind none and no trial', () async {
      final s = status(await notifier(() => _t0, signedIn: true));
      expect(s.kind, LicenseKind.none);
      expect(s.trialExpired, isFalse);
      expect(s.trialDaysLeft, 0);
      expect(s.isLicensed, isFalse);
      expect(s.hasAccess, isFalse);
    });

    test('a staff device is licensed and its trial never ends', () async {
      final n = await notifier(() => _t0);
      await n.markStaff();
      expect(status(n).kind, LicenseKind.staff);
      final later = status(await notifier(() => _t0.add(const Duration(days: 400))));
      expect(later.kind, LicenseKind.staff);
      expect(later.isLicensed, isTrue);
      expect(later.trialExpired, isFalse);
      expect(later.hasAccess, isTrue);
    });

    test('staff on a signed-in device with no row', () async {
      final n = await notifier(() => _t0, signedIn: true);
      await n.markStaff();
      final stored = await LicenseStore.read(await DatabaseHelper().database);
      expect(stored!.kind, LicenseKind.staff);
    });

    test('a signed-out device whose data an account owns gets kind none, not a trial', () async {
      await LocalOwner.write(await DatabaseHelper().database, 'u1', 'owner@example.com');
      final s = status(await notifier(() => _t0));
      expect(s.kind, LicenseKind.none);
      expect(s.trialExpired, isFalse);
      expect((await LicenseStore.read(await DatabaseHelper().database))!.kind, LicenseKind.none);
    });

    test('a stored trial on a signed-out device whose data an account owns becomes none', () async {
      await notifier(() => _t0);
      await LocalOwner.write(await DatabaseHelper().database, 'u1', 'owner@example.com');
      final s = status(await notifier(() => _t0.add(const Duration(days: 1))));
      expect(s.kind, LicenseKind.none);
      final stored = await LicenseStore.read(await DatabaseHelper().database);
      expect(stored!.kind, LicenseKind.none);
      expect(stored.firstLaunchAt, _t0);
      expect(stored.maxSeenAt, _t0.add(const Duration(days: 1)));
    });

    test('a signed-out device with no account data still starts a trial', () async {
      final s = status(await notifier(() => _t0));
      expect(s.kind, LicenseKind.trial);
      expect((await LicenseStore.read(await DatabaseHelper().database))!.kind, LicenseKind.trial);
    });

    test('marking staff keeps a purchased license', () async {
      final n = await notifier(() => _t0);
      await (await DatabaseHelper().database).execute("UPDATE license_state SET kind = 'one_time'");
      await n.refresh();
      await n.markStaff();
      expect(status(n).kind, LicenseKind.oneTime);
      expect(status(n).isLicensed, isTrue);
    });
  });

  group('trial end while running', () {
    test('the app goes read-only the moment the trial ends, without a reload', () async {
      final n = await notifier(() => DateTime.now().toUtc(), allowOverride: true);
      n.setOverride(LicenseDebugOverride(shift: const Duration(days: 15) - const Duration(milliseconds: 300)));
      expect(status(n).canWrite, isTrue);
      await until(() => !status(n).canWrite);
      expect(status(n).trialExpired, isTrue);
    });
  });

  group('clear on sign-out', () {
    test('disconnectAndClear removes the row, so the next launch starts a new trial', () async {
      final first = LicenseNotifier(signedIn: () => false, clock: () => _t0, allowOverride: false);
      await first.refresh();
      first.dispose();
      final db = await DatabaseHelper().database;
      expect(await LicenseStore.read(db), isNotNull);
      await DatabaseHelper().disconnectAndClear();
      expect(await LicenseStore.read(db), isNull);
      final later = _t0.add(const Duration(days: 30));
      final s = status(await notifier(() => later));
      expect(s.kind, LicenseKind.trial);
      expect(s.trialEndsAt, later.add(const Duration(days: 15)));
    });

    test('a running notifier sees the clear and starts a new trial at once', () async {
      var now = _t0;
      var signedIn = true;
      final n = LicenseNotifier(signedIn: () => signedIn, clock: () => now, allowOverride: false);
      addTearDown(n.dispose);
      await n.refresh();
      await n.markStaff();
      expect(status(n).kind, LicenseKind.staff);

      now = _t0.add(const Duration(days: 30));
      signedIn = false;
      await DatabaseHelper().disconnectAndClear();
      await until(() => status(n).kind == LicenseKind.trial);
      expect(status(n).trialEndsAt, now.add(const Duration(days: 15)));
      final stored = await LicenseStore.read(await DatabaseHelper().database);
      expect(stored!.kind, LicenseKind.trial);
      expect(stored.firstLaunchAt, now);
    });
  });

  group('owner conflict', () {
    test('a clear while another account waits on a conflict gives none, not a trial', () async {
      final container = ProviderContainer(overrides: [
        authRepositoryProvider.overrideWithValue(_ConflictAuth()),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
      ]);
      addTearDown(container.dispose);
      container.listen(licenseProvider, (_, _) {});
      LicenseKind? kind() => container.read(licenseProvider).value?.kind;
      await until(() => kind() != null);

      final db = await DatabaseHelper().database;
      await DatabaseHelper().disconnectAndClear();
      final before = container.read(licenseProvider);
      await until(() => !identical(container.read(licenseProvider), before));
      expect(kind(), LicenseKind.none);
      expect((await LicenseStore.read(db))!.kind, LicenseKind.none);
    });
  });

  group('sign-in', () {
    test('a signed-out account device becomes writable as soon as it signs in', () async {
      await LicenseStore.load(await DatabaseHelper().database,
          DateTime.now().toUtc().add(const Duration(hours: 1)),
          signedIn: true);
      final auth = FakeAuth();
      final container = ProviderContainer(overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        businessProfileDaoProvider.overrideWithValue(FakeProfileDao()),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
      ]);
      addTearDown(container.dispose);
      container.listen(licenseProvider, (_, _) {});
      LicenseStatus? current() => container.read(licenseProvider).value;
      await until(() => current() != null);
      // The row's own change notification arrives late; let it pass first.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(current()!.kind, LicenseKind.none);
      expect(current()!.canWrite, isFalse);

      await auth.verifyOtp('staff@example.com', '123456');
      await until(() => current()!.signedIn);
      expect(current()!.canWrite, isTrue);
    });
  });

  group('removed from the shop', () {
    test('a staff device loses its staff kind and gets none, not a trial', () async {
      final auth = FakeAuth(user: 'user-2');
      final dao = FakeProfileDao()
        ..profile = shop
        ..role = 'staff';
      final syncs = StreamController<SyncState>();
      addTearDown(syncs.close);
      final container = ProviderContainer(overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        businessProfileDaoProvider.overrideWithValue(dao),
        syncStateProvider.overrideWith((_) => syncs.stream),
      ]);
      addTearDown(container.dispose);
      container.listen(licenseProvider, (_, _) {});
      container.listen(activeProfileProvider, (_, _) {});
      LicenseKind? kind() => container.read(licenseProvider).value?.kind;

      await until(() => kind() == LicenseKind.staff);
      final db = await DatabaseHelper().database;
      expect((await LicenseStore.read(db))!.kind, LicenseKind.staff);

      // A sync takes the shop off this device: the owner removed the user.
      dao
        ..profile = null
        ..role = null;
      syncs.add(SyncState(lastSyncedAt: DateTime.utc(2026, 12, 2)));
      await until(() => container.read(lostShopProvider) != null);
      await until(() => kind() == LicenseKind.none);
      final stored = await LicenseStore.read(db);
      expect(stored!.kind, LicenseKind.none);
      expect(container.read(licenseProvider).requireValue.hasAccess, isFalse);
    });
  });

  group('debug override', () {
    test('sets the kind and shifts the trial clock without writing the row', () async {
      final n = await notifier(() => _t0, allowOverride: true);
      n.setOverride(const LicenseDebugOverride(shift: Duration(days: 15)));
      expect(status(n).trialExpired, isTrue);
      n.setOverride(const LicenseDebugOverride(kind: LicenseKind.oneTime));
      expect(status(n).isLicensed, isTrue);
      n.setOverride(const LicenseDebugOverride());
      expect(status(n).kind, LicenseKind.trial);
      final stored = await LicenseStore.read(await DatabaseHelper().database);
      expect(stored!.kind, LicenseKind.trial);
      expect(stored.maxSeenAt, _t0);
    });

    test('is ignored where overrides are not allowed', () async {
      final n = await notifier(() => _t0);
      n.setOverride(const LicenseDebugOverride(kind: LicenseKind.oneTime, shift: Duration(days: 99)));
      expect(status(n).kind, LicenseKind.trial);
      expect(status(n).trialExpired, isFalse);
    });

    test('is allowed only in debug builds that are not prd', () {
      expect(debugLicenseOverrideAllowed(debugMode: true, flavor: 'dev'), isTrue);
      expect(debugLicenseOverrideAllowed(debugMode: true, flavor: 'qa'), isTrue);
      expect(debugLicenseOverrideAllowed(debugMode: true, flavor: 'prd'), isFalse);
      expect(debugLicenseOverrideAllowed(debugMode: false, flavor: 'dev'), isFalse);
    });
  });
}

/// Another account signed in over unsynced changes: the session exists, but
/// the repository reports no usable user until the conflict is resolved.
class _ConflictAuth extends FakeAuth {
  _ConflictAuth() : super(user: null);

  @override
  OwnerConflict? get conflict => const OwnerConflict(previousEmail: 'a@example.com');
}
