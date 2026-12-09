import 'dart:async';

import 'package:busybuddy/core/auth/auth_repository.dart';
import 'package:busybuddy/core/billing/billing.dart';
import 'package:busybuddy/core/billing/subscription.dart';
import 'package:busybuddy/core/dao/business_profile_dao.dart';
import 'package:busybuddy/core/dao/customer_dao.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/db/supabase_connector.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/license/screens/subscribe_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:powersync/powersync.dart' show PowerSyncDatabase;

import 'auth_test.dart' show FakeAuth;
import 'subscription_purchase_test.dart' show FakeSubscriptionStore;
import 'supabase_connector_test.dart' show FakeSupabase, signIn;
import 'test_db.dart';

/// Moving a trial or one-time shop to the monthly subscription: the session
/// signed in for it is held (no claim, no sync, queue untouched) until the
/// subscription is confirmed, then the device claims its data and uploads it.
const _local = BusinessProfile(id: 'local-shop', name: 'Local', type: BusinessType.general);
const _user = '00000000-0000-0000-0000-000000000001';
final _t0 = DateTime.utc(2026, 12, 1, 9);

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseKind kind)
      : super(AsyncValue.data(LicenseStatus(kind: kind, trialEndsAt: _t0.add(trialLength), now: _t0)));

  var subscribed = 0;

  @override
  Future<void> markSubscribed() async {
    subscribed++;
    final s = state.requireValue;
    state = AsyncValue.data(LicenseStatus(kind: LicenseKind.subscription, trialEndsAt: s.trialEndsAt, now: s.now));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile(BusinessProfile? profile) : super(AsyncValue.data(profile));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  useTestDatabase(close: false);

  Future<PowerSyncDatabase> db() => DatabaseHelper().database;
  Future<LicenseKind?> kind() async => (await LicenseStore.read(await db()))?.kind;
  Future<int> queued() async => (await (await db()).getUploadQueueStats()).count;

  group('sync session hold', () {
    late FakeSupabase server;
    late SupabaseConnector connector;
    var connects = 0;

    setUp(() {
      server = FakeSupabase();
      connector = SupabaseConnector(server.client, powerSyncUrl: 'http://powersync.test');
      connects = 0;
    });

    /// A local device of [k] with a shop and a sale's worth of queued changes.
    Future<void> localShop(LicenseKind k) async {
      await LicenseStore.load(await db(), _t0, signedIn: false);
      await LicenseStore.setKind(await db(), k);
      await BusinessProfileDao().insert(_local);
      await CustomerDao().insert(const Customer(id: 'c1', profileId: 'local-shop', name: 'Ravi'));
    }

    /// The subscribe screen's sign-in: held, then the session arrives.
    Future<SyncSession> signInHeld() async {
      final sync = SyncSession(server.client, connector, connectDatabase: () async => connects++);
      sync.holdForSubscribe();
      await signIn(server.client, userId: _user);
      await sync.init();
      await sync.idle;
      return sync;
    }

    for (final k in [LicenseKind.trial, LicenseKind.oneTime]) {
      test('a ${k.dbName} device keeps the held session, and claims nothing until subscribed', () async {
        await localShop(k);
        final before = await queued();
        expect(before, greaterThan(0));
        final sync = await signInHeld();

        expect(server.client.auth.currentSession, isNotNull, reason: 'not signed out like a plain sign-in');
        expect(connects, 0);
        expect(await LocalOwner.read(await db()), isNull);
        expect(await kind(), k);
        expect(await queued(), before);

        // The purchase is confirmed: the device becomes a subscription device.
        await LicenseStore.setSubscription(await db());
        await sync.releaseHold();
        await sync.idle;

        expect(connects, 1);
        expect((await LocalOwner.read(await db()))?.userId, _user);
        expect(await kind(), LicenseKind.subscription);
        // The queue is uploaded by the connection, never cleared: the shop and
        // its changes are still there to upload.
        expect(await queued(), before);
        expect(await BusinessProfileDao().getById(_local.id), isNotNull);
      });
    }

    test('abandoning signs out and leaves the device as it was', () async {
      await localShop(LicenseKind.trial);
      final before = await queued();
      final sync = await signInHeld();
      await sync.abandonHold();
      await sync.idle;

      expect(server.client.auth.currentSession, isNull);
      expect(connects, 0);
      expect(await LocalOwner.read(await db()), isNull);
      expect(await kind(), LicenseKind.trial);
      expect(await queued(), before);
      expect(await BusinessProfileDao().getById(_local.id), isNotNull);
    });

    test('without a hold, the same sign-in is signed out (a trial shop is not moved by signing in)', () async {
      await localShop(LicenseKind.trial);
      await signIn(server.client, userId: _user);
      final sync = SyncSession(server.client, connector, connectDatabase: () async => connects++);
      await sync.init();
      await sync.idle;
      expect(server.client.auth.currentSession, isNull);
      expect(connects, 0);
    });

    test('resume connects again after a lapse stopped syncing, e.g. once renewed', () async {
      await LicenseStore.load(await db(), _t0, signedIn: true);
      await LicenseStore.setKind(await db(), LicenseKind.subscription);
      await signIn(server.client, userId: _user);
      final sync = SyncSession(server.client, connector,
          connectDatabase: () async => connects++, disconnectDatabase: () async {});
      await sync.init();
      await sync.idle;
      expect(connects, 1);
      connector.onSubscriptionCheck?.call(SubscriptionCheck.lapsed);
      await sync.idle;
      await sync.resume();
      await sync.idle;
      expect(connects, 2);
    });

    test('setSubscription never turns a staff device into an owner', () async {
      await LicenseStore.load(await db(), _t0, signedIn: true);
      await LicenseStore.setKind(await db(), LicenseKind.staff);
      await LicenseStore.setSubscription(await db());
      expect(await kind(), LicenseKind.staff);
    });
  });

  group('upload progress', () {
    test('counts the queued changes, and goes down as uploads complete', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final counts = <int>[];
      container.listen<AsyncValue<int>>(uploadQueueCountProvider, (_, next) {
        if (next.value case final n?) counts.add(n);
      }, fireImmediately: true);
      await pumpEventQueue();

      await BusinessProfileDao().insert(_local);
      await CustomerDao().insert(const Customer(id: 'c1', profileId: 'local-shop', name: 'Ravi'));
      await CustomerDao().insert(const Customer(id: 'c2', profileId: 'local-shop', name: 'Asha'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(counts.last, 3);

      // What the connector does after each uploaded transaction.
      for (var tx = await (await db()).getNextCrudTransaction(); tx != null;
          tx = await (await db()).getNextCrudTransaction()) {
        await tx.complete();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(counts.last, 0);
      expect(counts, containsAllInOrder([3, 0]));
    });
  });

  group('subscribe screen', () {
    late FakeAuth auth;
    late FakeSubscriptionStore store;
    late _FakeLicense license;
    late StreamController<int> queue;
    LocalOwner? owner;

    setUp(() {
      auth = FakeAuth();
      store = FakeSubscriptionStore();
      queue = StreamController<int>.broadcast();
      owner = null;
    });

    Future<void> pump(WidgetTester tester, {LicenseKind kind = LicenseKind.trial, BusinessProfile? profile = _local}) async {
      license = _FakeLicense(kind);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          subscriptionStoreProvider.overrideWithValue(store),
          licenseProvider.overrideWith((_) => license),
          activeProfileProvider.overrideWith((_) => _FakeProfile(profile)),
          localOwnerProvider.overrideWith((_) async => owner),
          uploadQueueCountProvider.overrideWith((_) => queue.stream),
        ],
        child: MaterialApp.router(
          theme: AppTheme.lightTheme,
          routerConfig: GoRouter(routes: [
            GoRoute(
                path: '/',
                builder: (_, _) => const SubscribeScreen(pollInterval: Duration(seconds: 1), pollTries: 3)),
            GoRoute(path: '/settings/staff', builder: (_, _) => const Text('Staff screen')),
            GoRoute(path: '/settings/license', builder: (_, _) => const Text('License screen')),
          ]),
        ),
      ));
      await tester.pump();
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> signInWithCode(WidgetTester tester) async {
      await tester.enterText(find.byKey(const Key('subscribeEmail')), 'owner@example.com');
      await tester.tap(find.byKey(const Key('subscribeSignIn')));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('subscribeCode')), '123456');
      await tester.tap(find.byKey(const Key('subscribeSignIn')));
      await settle(tester);
    }

    testWidgets('a trial shop: sign in, choose a tier, then the shop uploads with the count shown', (tester) async {
      // Not bought yet, then the webhook has not arrived, then it has.
      auth.claims = [
        const SubscriptionClaim(ClaimStatus.none),
        const SubscriptionClaim(ClaimStatus.none),
        const SubscriptionClaim(ClaimStatus.ready),
      ];
      await pump(tester);
      expect(find.text('Sign in to subscribe'), findsOneWidget);
      await signInWithCode(tester);

      expect(auth.holds, ['begin']);
      expect(find.text('You + 2 staff'), findsOneWidget);
      expect(find.text('₹299.00 a month'), findsOneWidget);
      expect(find.textContaining('Lifetime license owners'), findsNothing, reason: 'a trial owner gets no offer');
      await tester.tap(find.byKey(const Key('tier-5')));
      await settle(tester);
      expect(store.loggedIn, contains('user-1'));
      expect(store.purchases.single.productId, 'busybuddy_shop:team-5');

      expect(find.byKey(const Key('activating')), findsOneWidget);
      expect(license.subscribed, 0, reason: 'not before the server has the subscription');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(license.subscribed, 1);
      expect(auth.holds, ['begin', 'subscribed']);
      expect(auth.claimedFor.toSet(), {'local-shop'});

      queue.add(1200);
      await settle(tester);
      expect(find.text('1200 changes left to upload.'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('uploadProgress'))).value, 0);
      queue.add(300);
      await settle(tester);
      expect(find.text('300 changes left to upload.'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('uploadProgress'))).value, 0.75);
      queue.add(0);
      await settle(tester);
      expect(find.text('Your shop is online'), findsOneWidget);
    });

    testWidgets("a one-time owner is shown and buys the store's offer for them", (tester) async {
      await pump(tester, kind: LicenseKind.oneTime);
      await signInWithCode(tester);
      expect(find.text('Lifetime license owners: ₹249.00 for the first 3 months, then ₹499.00 a month'),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('tier-5')));
      await settle(tester);
      expect(store.purchases.single.offerId, 'team-5:lifetime-owner');
      // The server never confirms here: let the checks run out.
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
    });

    testWidgets('an account with another shop online is refused and signed out again', (tester) async {
      auth.claims = [const SubscriptionClaim(ClaimStatus.none, otherShop: true)];
      await pump(tester);
      await signInWithCode(tester);
      expect(find.byKey(const Key('subscribeError')), findsOneWidget);
      expect(find.textContaining('already owns or works in a shop online'), findsOneWidget);
      expect(auth.holds, ['begin', 'abandoned']);
      expect(store.purchases, isEmpty);
      expect(find.byKey(const Key('subscribeEmail')), findsOneWidget);
    });

    testWidgets("another account's data on the device is refused", (tester) async {
      owner = const LocalOwner(userId: 'someone-else', email: 'first@example.com');
      await pump(tester);
      await signInWithCode(tester);
      expect(find.textContaining('belongs to first@example.com'), findsOneWidget);
      expect(auth.holds, ['begin', 'abandoned']);
      expect(auth.claimedFor, isEmpty);
    });

    testWidgets('a purchase made in an earlier attempt goes straight to activation', (tester) async {
      auth.claims = [const SubscriptionClaim(ClaimStatus.ready)];
      await pump(tester);
      await signInWithCode(tester);
      expect(store.purchases, isEmpty);
      expect(license.subscribed, 1);
      expect(auth.holds, ['begin', 'subscribed']);
    });

    testWidgets('leaving before subscribing signs the account out again', (tester) async {
      await pump(tester);
      await signInWithCode(tester);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      expect(auth.holds, ['begin', 'abandoned']);
      expect(license.subscribed, 0);
    });

    testWidgets('a cancelled purchase charges nothing and stays on the plans', (tester) async {
      store.outcome = BillingOutcome.cancelled;
      await pump(tester);
      await signInWithCode(tester);
      await tester.tap(find.byKey(const Key('tier-2')));
      await settle(tester);
      expect(find.text('Purchase cancelled. You were not charged.'), findsOneWidget);
      expect(find.byKey(const Key('tier-2')), findsOneWidget);
      expect(license.subscribed, 0);
    });

    testWidgets('a slow confirmation offers to check again', (tester) async {
      await pump(tester);
      await signInWithCode(tester);
      await tester.tap(find.byKey(const Key('tier-2')));
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.byKey(const Key('activationTimedOut')), findsOneWidget);
      expect(license.subscribed, 0);
      auth.claims = [const SubscriptionClaim(ClaimStatus.ready)];
      await tester.tap(find.text('Check again'));
      await settle(tester);
      expect(license.subscribed, 1);
    });

    testWidgets('a subscribed owner changes plan: fewer seats warns and applies from the renewal', (tester) async {
      auth = FakeAuth(user: 'user-1')
        ..seats = const ShopSeats(staffSeats: 5, staff: 4);
      store.subscription = StoreSubscription(
          active: true, productId: 'busybuddy_shop:team-5', expiresAt: DateTime.utc(2027, 1, 9), willRenew: true);
      await pump(tester, kind: LicenseKind.subscription);
      await settle(tester);
      expect(find.text('Current plan'), findsOneWidget);
      await tester.tap(find.byKey(const Key('tier-2')));
      await settle(tester);
      expect(find.text('Fewer seats from 9 Jan 2027?'), findsOneWidget);
      expect(find.textContaining('You have 4 staff now. Choose who stays'), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirmChange')));
      await settle(tester);
      expect(store.purchases.single,
          (productId: 'busybuddy_shop:team-2', offerId: null, replacing: 'busybuddy_shop:team-5', deferred: true));
      expect(auth.holds, isEmpty, reason: 'an account device signs in no one');
      expect(find.text('Staff screen'), findsOneWidget, reason: 'where the owner chooses who stays');
    });
  });
}
