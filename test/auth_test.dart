import 'dart:async';

import 'package:busybuddy/core/auth/auth_repository.dart';
import 'package:busybuddy/core/dao/business_profile_dao.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/image_queue.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/auth/screens/login_screen.dart';
import 'package:busybuddy/features/auth/screens/syncing_screen.dart';
import 'package:busybuddy/features/profile/screens/join_shop_screen.dart';
import 'package:busybuddy/features/profile/screens/profile_type_screen.dart';
import 'package:busybuddy/features/sales/providers/sales_providers.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:busybuddy/features/sync/providers/rejected_providers.dart';
import 'package:busybuddy/features/sync/screens/rejected_screen.dart';
import 'package:busybuddy/main.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_db.dart';

/// An auth backend in memory. Code `123456` signs in; `GOOD` joins a shop.
class FakeAuth implements AuthRepository {
  FakeAuth({this.enabled = true, String? user}) : _userId = user;

  @override
  final bool enabled;
  String? _userId;
  final _changes = StreamController<String?>.broadcast();
  final sentTo = <String>[];
  final joined = <String>[];
  var invites = 0;
  var signedOut = false;

  @override
  String? get userId => _userId;
  @override
  String? get email => _userId == null ? null : 'staff@example.com';
  @override
  Stream<String?> get userChanges => _changes.stream;

  @override
  Future<void> sendOtp(String email) async => sentTo.add(email);

  @override
  Future<void> verifyOtp(String email, String code) async {
    if (code != '123456') throw const AuthFailure('Token has expired or is invalid');
    _userId = 'user-1';
    _changes.add(_userId);
  }

  @override
  OwnerConflict? get conflict => null;
  @override
  Stream<OwnerConflict?> get conflictChanges => const Stream.empty();
  @override
  Future<void> discardPendingChanges() async {}
  @override
  Future<void> leaveForPreviousAccount() async {}

  @override
  Future<void> signOut() async {
    signedOut = true;
    _userId = null;
    _changes.add(null);
  }

  @override
  Future<String> createInvite(String profileId) async {
    invites++;
    return 'ABCD234567';
  }

  @override
  Future<String> joinShop(String code) async {
    if (code != 'GOOD') throw const AuthFailure('That invite code is not valid.');
    joined.add(code);
    return 'shop-1';
  }

  /// The shop's members and unused invites, as the server lists them.
  final members = <StaffMember>[
    StaffMember(userId: 'user-1', email: 'owner@example.com', role: 'owner', joinedAt: DateTime.utc(2026, 1, 1)),
    StaffMember(userId: 'user-2', email: 'asha@example.com', role: 'staff', joinedAt: DateTime.utc(2026, 1, 2)),
  ];
  final openInvites = <StaffInvite>[
    StaffInvite(code: 'WXYZ234567', expiresAt: DateTime.utc(2026, 1, 8)),
  ];

  /// Thrown by the next list call, e.g. offline.
  AuthFailure? listFailure;

  @override
  Future<List<StaffMember>> listMembers(String profileId) async {
    if (listFailure case final failure?) throw failure;
    return List.of(members);
  }

  @override
  Future<List<StaffInvite>> listInvites(String profileId) async {
    if (listFailure case final failure?) throw failure;
    return List.of(openInvites);
  }

  @override
  Future<void> removeMember(String profileId, String userId) async =>
      members.removeWhere((m) => m.userId == userId);

  @override
  Future<void> revokeInvite(String profileId, String code) async =>
      openInvites.removeWhere((i) => i.code == code);

  /// The shop's seats, as shop_seats reports them; null: the call fails.
  ShopSeats? seats = const ShopSeats(staffSeats: 2, staff: 1, invites: 1);
  final kept = <List<String>>[];

  @override
  Future<ShopSeats> shopSeats(String profileId) async =>
      seats ?? (throw const AuthFailure('Could not reach the server. Check your connection.'));

  @override
  Future<void> chooseStaffToKeep(String profileId, List<String> userIds) async => kept.add(userIds);

  /// What claim_subscription answers, in turn; the last one repeats.
  var claims = <SubscriptionClaim>[const SubscriptionClaim(ClaimStatus.none)];
  final claimedFor = <String>[];

  @override
  Future<SubscriptionClaim> claimSubscription(String profileId) async {
    claimedFor.add(profileId);
    return claims.length > 1 ? claims.removeAt(0) : claims.single;
  }

  /// Subscribe sign-in holds and their ends: 'begin', 'subscribed', 'abandoned'.
  final holds = <String>[];
  var resumed = 0;

  @override
  Future<void> beginSubscribeSignIn() async => holds.add('begin');

  @override
  Future<void> endSubscribeSignIn({required bool subscribed}) async =>
      holds.add(subscribed ? 'subscribed' : 'abandoned');

  @override
  Future<void> resumeSync() async => resumed++;
}

/// A profile DAO that answers from memory, so widget tests need no database.
class FakeProfileDao extends BusinessProfileDao {
  BusinessProfile? profile;
  String? role;

  /// Holds back profile reads until it completes.
  Future<void>? gate;

  @override
  Future<BusinessProfile?> getActiveProfile({String? userId}) async {
    await gate;
    return profile;
  }
  @override
  Future<String?> getMemberRole(String profileId, String userId) async => role;
}

const shop = BusinessProfile(id: 'shop-1', name: 'Shop', type: BusinessType.general);

final _t0 = DateTime.utc(2026, 12, 1, 9);

/// The license of a device with the stored [kind], [day] days after its first
/// launch.
LicenseStatus licenseStatus(LicenseKind kind, {int day = 0, bool signedIn = false}) => LicenseStatus(
    kind: kind, trialEndsAt: _t0.add(trialLength), now: _t0.add(Duration(days: day)), signedIn: signedIn);

/// A license in memory: loading while [kind] is null. Records [markStaff].
class FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  FakeLicense(LicenseKind? kind, {int day = 0})
      : super(kind == null ? const AsyncValue.loading() : AsyncValue.data(licenseStatus(kind, day: day)));

  var staffMarks = 0;

  void set(LicenseKind kind, {int day = 0}) => state = AsyncValue.data(licenseStatus(kind, day: day));

  @override
  Future<void> markStaff() async {
    staffMarks++;
    set(LicenseKind.staff);
  }

  @override
  Future<void> refresh() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('active shop', () {
    useTestDatabase();
    final dao = BusinessProfileDao();

    Future<void> addShop(String id, String createdAt) async => (await DatabaseHelper().database)
        .execute(
            "INSERT INTO business_profile (id, name, type, created_at) VALUES (?, 'S', 'general', ?)",
            [id, createdAt]);

    Future<void> addMember(String profileId, String userId, String role, String createdAt) async =>
        (await DatabaseHelper().database).execute(
            'INSERT INTO shop_member (id, profile_id, user_id, role, created_at) VALUES (?, ?, ?, ?, ?)',
            ['$profileId:$userId', profileId, userId, role, createdAt]);

    test('is the shop the user is a member of', () async {
      await addShop('a', '2026-01-01T00:00:00.000Z');
      await addShop('b', '2026-01-02T00:00:00.000Z');
      await addMember('b', 'user-1', 'staff', '2026-01-03T00:00:00.000Z');
      expect((await dao.getActiveProfile(userId: 'user-1'))?.id, 'b');
    });

    test('is the earliest membership when the user has several', () async {
      await addShop('a', '2026-01-01T00:00:00.000Z');
      await addShop('b', '2026-01-02T00:00:00.000Z');
      await addMember('b', 'user-1', 'owner', '2026-01-03T00:00:00.000Z');
      await addMember('a', 'user-1', 'staff', '2026-01-04T00:00:00.000Z');
      expect((await dao.getActiveProfile(userId: 'user-1'))?.id, 'b');
    });

    Future<void> own(String userId) async => LocalOwner.write(await DatabaseHelper().database, userId, null);

    test('falls back to the local shop of the account that owns the data', () async {
      await addShop('a', '2026-01-01T00:00:00.000Z');
      await own('user-1');
      expect((await dao.getActiveProfile(userId: 'user-1'))?.id, 'a');
      expect((await dao.getActiveProfile())?.id, 'a');
    });

    test('never falls back to the shop of another account', () async {
      await addShop('a', '2026-01-01T00:00:00.000Z');
      await own('user-1');
      expect(await dao.getActiveProfile(userId: 'user-2'), isNull);
    });

    test('does not fall back while nobody owns the data', () async {
      await addShop('a', '2026-01-01T00:00:00.000Z');
      expect(await dao.getActiveProfile(userId: 'user-1'), isNull);
    });

    group('pending uploads', () {
      Future<bool> pending() async => LocalOwner.hasPendingUploads(await DatabaseHelper().database);

      test('are none with both queues empty', () async {
        expect(await pending(), isFalse);
      });

      test('include a queued image upload or delete', () async {
        final db = await DatabaseHelper().database;
        await db.writeTransaction((tx) => queueImageUpload(tx, 'shop/a.jpg'));
        expect(await pending(), isTrue);
        await db.execute('DELETE FROM image_queue');
        await db.writeTransaction((tx) => queueImageDelete(tx, 'shop/a.jpg'));
        expect(await pending(), isTrue);
      });
    });

    test('is null without any shop', () async {
      expect(await dao.getActiveProfile(userId: 'user-1'), isNull);
    });

    test('member role comes from shop_member', () async {
      await addShop('a', '2026-01-01T00:00:00.000Z');
      await addMember('a', 'user-1', 'staff', '2026-01-03T00:00:00.000Z');
      expect(await dao.getMemberRole('a', 'user-1'), 'staff');
      expect(await dao.getMemberRole('a', 'user-2'), isNull);
    });
  });

  test('the cart is cleared when a different account takes over the device', () async {
    final auth = FakeAuth(user: 'user-1');
    final container = ProviderContainer(overrides: [
      authRepositoryProvider.overrideWithValue(auth),
      businessProfileDaoProvider.overrideWithValue(FakeProfileDao()),
      syncStateProvider.overrideWith((_) => const Stream<SyncState>.empty()),
    ]);
    addTearDown(container.dispose);
    final cart = container.read(cartProvider);
    container.read(authProvider);
    const laces = Product(id: 'p1', profileId: 'shop-1', name: 'Laces', priceMinor: 100, stockQty: 5);
    expect(cart.addItem(laces), isTrue);

    await auth.signOut();
    await Future<void>.delayed(Duration.zero);
    expect(container.read(authProvider), isNull);
    expect(cart.items, isEmpty);
  });

  group('screens', () {
    late FakeAuth auth;
    late FakeProfileDao dao;
    late StreamController<SyncState> status;
    // A device that had an account (kind none): signed out, it needs /login.
    late FakeLicense license;

    setUp(() {
      auth = FakeAuth();
      dao = FakeProfileDao();
      status = StreamController<SyncState>();
      license = FakeLicense(LicenseKind.none);
    });
    tearDown(() => status.close());

    Future<void> pumpApp(WidgetTester tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          businessProfileDaoProvider.overrideWithValue(dao),
          syncStateProvider.overrideWith((_) => status.stream),
          licenseProvider.overrideWith((_) => license),
        ],
        child: const BusyBuddyApp(),
      ));
      await tester.pump(const Duration(milliseconds: 50));
    }

    Future<void> settle(WidgetTester tester) async {
      // Long enough to finish a page transition.
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    testWidgets('an account device signed out shows the login screen', (tester) async {
      await pumpApp(tester);
      expect(find.byType(LoginScreen), findsOneWidget);
    });

    testWidgets('sign-in with an emailed code leads to the first sync', (tester) async {
      await pumpApp(tester);
      await tester.enterText(find.byKey(const Key('email')), 'staff@example.com');
      await tester.tap(find.text('Send code'));
      await settle(tester);
      expect(auth.sentTo, ['staff@example.com']);

      await tester.enterText(find.byKey(const Key('code')), '000000');
      await tester.tap(find.text('Verify'));
      await settle(tester);
      expect(find.text('Token has expired or is invalid'), findsOneWidget);
      expect(find.byType(LoginScreen), findsOneWidget);

      await tester.enterText(find.byKey(const Key('code')), '123456');
      await tester.tap(find.text('Verify'));
      await settle(tester);
      // Signed in, no shop on this device, first sync not done.
      expect(find.byType(SyncingScreen), findsOneWidget);
    });

    testWidgets('a rejected email format is not sent', (tester) async {
      await pumpApp(tester);
      await tester.enterText(find.byKey(const Key('email')), 'nope');
      await tester.tap(find.text('Send code'));
      await settle(tester);
      expect(auth.sentTo, isEmpty);
      expect(find.text('Enter a valid email address'), findsOneWidget);
    });

    testWidgets('after the first sync without a shop the user can create or join one',
        (tester) async {
      auth = FakeAuth(user: 'user-1');
      await pumpApp(tester);
      status.add(const SyncState());
      await settle(tester);
      expect(find.byType(SyncingScreen), findsOneWidget);

      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Have an invite code?'), findsOneWidget);
    });

    testWidgets('the first sync can bring the shop, which skips onboarding', (tester) async {
      auth = FakeAuth(user: 'user-1');
      await pumpApp(tester);
      status.add(const SyncState());
      await settle(tester);
      expect(find.byType(SyncingScreen), findsOneWidget);

      dao.profile = shop;
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(SyncingScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsNothing);
      expect(find.byType(LoginScreen), findsNothing);
    });

    testWidgets('an invite code joins a shop; a bad code shows the error', (tester) async {
      auth = FakeAuth(user: 'user-1');
      await pumpApp(tester);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);

      await tester.tap(find.text('Have an invite code?'));
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsOneWidget);

      final joinY = tester.getTopLeft(find.text('Join shop')).dy;
      await tester.enterText(find.byKey(const Key('inviteCode')), 'BAD');
      await tester.tap(find.text('Join shop'));
      await settle(tester);
      // The error appears without moving the button.
      expect(tester.getTopLeft(find.text('Join shop')).dy, joinY);
      expect(find.text('That invite code is not valid.'), findsOneWidget);
      expect(auth.joined, isEmpty);

      await tester.enterText(find.byKey(const Key('inviteCode')), 'GOOD');
      await tester.tap(find.text('Join shop'));
      await settle(tester);
      expect(auth.joined, ['GOOD']);
      expect(find.text('You joined the shop'), findsOneWidget);
      // A staff device at once: no trial, no license of its own.
      expect(license.staffMarks, 1);

      // The next sync delivers the shop, and the router leaves the screen.
      dao.profile = shop;
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 2)));
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsNothing);
    });

    testWidgets('a user removed from the shop is told so, and can review what was not saved',
        (tester) async {
      auth = FakeAuth(user: 'user-1');
      dao
        ..profile = shop
        ..role = 'staff';
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          businessProfileDaoProvider.overrideWithValue(dao),
          syncStateProvider.overrideWith((_) => status.stream),
          licenseProvider.overrideWith((_) => license),
          unsentCountProvider.overrideWithValue(2),
          unsentChangesProvider.overrideWith((_) async => const []),
        ],
        child: const BusyBuddyApp(),
      ));
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(ProfileTypeScreen), findsNothing);

      // The owner removed the user: the next sync takes the shop off the device.
      dao.profile = null;
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 2)));
      await settle(tester);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.textContaining('You no longer have access to Shop'), findsOneWidget);
      expect(find.textContaining('2 changes'), findsOneWidget);

      await tester.tap(find.text('Review'));
      await settle(tester);
      expect(find.byType(RejectedScreen), findsOneWidget);
    });

    testWidgets('a new user without a shop sees no removal notice', (tester) async {
      auth = FakeAuth(user: 'user-1');
      await pumpApp(tester);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.textContaining('no longer have access'), findsNothing);
      expect(find.text('Review'), findsNothing);
    });

    testWidgets('without a backend there is no login or invite option', (tester) async {
      auth = FakeAuth(enabled: false);
      await pumpApp(tester);
      await settle(tester);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Have an invite code?'), findsNothing);
    });

    Future<void> pumpSettings(WidgetTester tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          businessProfileDaoProvider.overrideWithValue(dao),
          syncStateProvider.overrideWith((_) => status.stream),
        ],
        child: MaterialApp(theme: AppTheme.lightTheme, home: const SettingsScreen()),
      ));
      await settle(tester);
    }

    testWidgets('the owner can change shop settings and invite staff', (tester) async {
      auth = FakeAuth(user: 'user-1');
      dao
        ..profile = shop
        ..role = 'owner';
      await pumpSettings(tester);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged, isNotNull);

      await tester.tap(find.text('Invite staff'));
      await settle(tester);
      expect(auth.invites, 1);
      expect(find.text('ABCD234567'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await settle(tester);
      expect(find.text('Manage staff'), findsOneWidget);
    });

    testWidgets('staff see shop settings read-only and cannot invite', (tester) async {
      auth = FakeAuth(user: 'user-1');
      dao
        ..profile = shop
        ..role = 'staff';
      await pumpSettings(tester);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged, isNull);
      expect(find.text('Invite staff'), findsNothing);
      expect(find.text('Manage staff'), findsNothing);
      expect(find.text('Only the shop owner can change these settings.'), findsOneWidget);
      expect(find.text('Sign out'), findsOneWidget);
    });
  });
}
