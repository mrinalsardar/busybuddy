import 'package:busybuddy/core/dao/business_profile_dao.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/db/supabase_connector.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:powersync/powersync.dart' show PowerSyncDatabase;

import 'auth_test.dart' show FakeAuth, shop;
import 'supabase_connector_test.dart' show FakeSupabase, signIn;
import 'test_db.dart';

/// Only a device in account mode syncs (see SyncSession.mayUseAccount), and a
/// device that signs out is local again.
void main() {
  useTestDatabase();

  group('sync gate', () {
    late FakeSupabase server;
    late SupabaseConnector connector;
    var connects = 0;
    const local = BusinessProfile(id: 'local-shop', name: 'Local', type: BusinessType.general);

    setUp(() {
      server = FakeSupabase();
      connector = SupabaseConnector(server.client, powerSyncUrl: 'http://powersync.test');
      connects = 0;
    });

    Future<PowerSyncDatabase> db() => DatabaseHelper().database;

    /// The license row of a device with [kind], as the first launch writes it.
    Future<void> license(LicenseKind kind) async {
      await LicenseStore.load(await db(), DateTime.utc(2026, 12, 1), signedIn: false);
      await LicenseStore.setKind(await db(), kind);
    }

    Future<SyncSession> start() async {
      final sync = SyncSession(server.client, connector, connectDatabase: () async => connects++);
      await sync.init();
      await sync.idle;
      return sync;
    }

    Future<LicenseKind?> kind() async => (await LicenseStore.read(await db()))?.kind;

    test('a device without a session never connects, whatever its kind', () async {
      for (final k in LicenseKind.values) {
        await DatabaseHelper().deleteDb();
        await license(k);
        await start();
        expect(connects, 0, reason: k.dbName);
      }
    });

    test('a trial device with a local shop does not sync it: the session is signed out', () async {
      await license(LicenseKind.trial);
      await BusinessProfileDao().insert(local);
      await signIn(server.client);
      final sync = await start();
      final users = <String?>[];
      sync.userChanges.listen(users.add);
      await Future<void>.delayed(Duration.zero);
      await sync.idle;

      expect(connects, 0);
      expect(server.client.auth.currentSession, isNull);
      expect(await LocalOwner.read(await db()), isNull);
      expect(await kind(), LicenseKind.trial);
      // The shop and its queued upload stay on the device.
      expect(await BusinessProfileDao().getById(local.id), isNotNull);
      expect(await (await db()).getNextCrudTransaction(), isNotNull);
    });

    test('a one-time device does not sync, even without a shop', () async {
      await license(LicenseKind.oneTime);
      await signIn(server.client);
      await start();
      expect(connects, 0);
      expect(server.client.auth.currentSession, isNull);
      expect(await kind(), LicenseKind.oneTime);
    });

    test('a trial device without a shop signs in: account mode, the trial ends', () async {
      await license(LicenseKind.trial);
      await signIn(server.client);
      await start();
      expect(connects, 1);
      expect(await LocalOwner.read(await db()), isNotNull);
      expect(await kind(), LicenseKind.none);
    });

    test('an install signed in today keeps syncing, whatever its license row', () async {
      // Signed in before licensing (no row), with a row of kind none or staff,
      // or with a trial row from a first launch at the login screen.
      for (final k in [null, LicenseKind.none, LicenseKind.staff, LicenseKind.subscription, LicenseKind.trial]) {
        await DatabaseHelper().deleteDb();
        connects = 0;
        await BusinessProfileDao().insert(shop);
        if (k != null) await license(k);
        if (k == LicenseKind.trial) {
          // The account owns the data from its earlier sign-ins.
          await LocalOwner.write(await db(), '00000000-0000-0000-0000-000000000001', null);
        }
        await signIn(server.client);
        await start();
        expect(connects, 1, reason: '$k');
        expect(server.client.auth.currentSession, isNotNull, reason: '$k');
        expect(await kind(), k == LicenseKind.trial ? LicenseKind.none : k, reason: '$k');
      }
    });

    test('join: a trial device signs in and joins, so its license is staff and not a trial', () async {
      final notifier = LicenseNotifier(
          signedIn: () => server.client.auth.currentUser != null,
          clock: () => DateTime.utc(2026, 12, 1),
          allowOverride: false);
      addTearDown(notifier.dispose);
      // The first launch started a trial.
      await notifier.refresh();
      expect(await kind(), LicenseKind.trial);

      await signIn(server.client);
      await start();
      expect(connects, 1);
      // JoinShopScreen, after join_shop.
      await notifier.markStaff();

      expect(await kind(), LicenseKind.staff);
      final rows = await (await db()).getAll('SELECT kind FROM license_state');
      expect(rows.map((r) => r['kind']), ['staff']);
      expect(notifier.state.requireValue.isTrial, isFalse);
      expect(notifier.state.requireValue.canWrite, isTrue);
    });
  });

  test('after a sign-out the deleted shop is gone, so the local device starts over', () async {
    final auth = FakeAuth(user: 'user-1');
    final container = ProviderContainer(overrides: [
      authRepositoryProvider.overrideWithValue(auth),
      syncStateProvider.overrideWith((_) => const Stream.empty()),
    ]);
    addTearDown(container.dispose);
    container.listen(activeProfileProvider, (_, _) {});
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    await BusinessProfileDao().insert(shop);
    await LocalOwner.write(await DatabaseHelper().database, 'user-1', null);
    await container.read(activeProfileProvider.notifier).refresh();
    expect(container.read(activeProfileProvider).value, isNotNull);

    // As SupabaseAuthRepository.signOut: the user change first, then the wipe.
    await auth.signOut();
    await until(() => !container.read(activeProfileProvider).isLoading);
    await DatabaseHelper().disconnectAndClear();
    await until(() {
      final profile = container.read(activeProfileProvider);
      return profile.hasValue && profile.value == null;
    });
  });
}
