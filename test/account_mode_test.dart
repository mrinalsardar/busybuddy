import 'dart:async';

import 'package:busybuddy/core/auth/auth_repository.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/router/app_router.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/auth/screens/login_screen.dart';
import 'package:busybuddy/features/auth/screens/syncing_screen.dart';
import 'package:busybuddy/features/home/home_shell.dart';
import 'package:busybuddy/features/profile/screens/business_details_screen.dart';
import 'package:busybuddy/features/profile/screens/join_shop_screen.dart';
import 'package:busybuddy/features/profile/screens/profile_type_screen.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:busybuddy/main.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth, FakeLicense, FakeProfileDao, shop;

void main() {
  group('mode at startup', () {
    // Every kind, plus a fresh install (no license row yet).
    const kinds = <LicenseKind?>[...LicenseKind.values, null];

    test('without the backend defines every device is local', () {
      for (final kind in kinds) {
        for (final signedIn in [false, true]) {
          expect(isAccountMode(backend: false, signedIn: signedIn, kind: kind), isFalse,
              reason: '$kind, signed in: $signedIn');
        }
      }
    });

    test('with the backend a session always means account mode', () {
      for (final kind in kinds) {
        expect(isAccountMode(backend: true, signedIn: true, kind: kind), isTrue, reason: '$kind');
      }
    });

    test('signed out, the license kind decides', () {
      final expected = {
        LicenseKind.trial: false,
        LicenseKind.oneTime: false,
        LicenseKind.subscription: true,
        LicenseKind.staff: true,
        LicenseKind.none: true,
        null: false,
      };
      for (final MapEntry(key: kind, value: account) in expected.entries) {
        expect(isAccountMode(backend: true, signedIn: false, kind: kind), account, reason: '$kind');
      }
    });

    ProviderContainer container({required AuthRepository auth, required FakeLicense license}) {
      final c = ProviderContainer(overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        licenseProvider.overrideWith((_) => license),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
      ]);
      addTearDown(c.dispose);
      return c;
    }

    test('the provider waits for the license only while signed out with a backend', () {
      expect(container(auth: FakeAuth(), license: FakeLicense(null)).read(accountModeProvider), isNull);
      expect(container(auth: FakeAuth(user: 'user-1'), license: FakeLicense(null)).read(accountModeProvider),
          isTrue);
      expect(container(auth: const LocalAuthRepository(), license: FakeLicense(null)).read(accountModeProvider),
          isFalse);
    });

    test('the provider follows the license kind', () {
      final license = FakeLicense(LicenseKind.trial);
      final c = container(auth: FakeAuth(), license: license);
      expect(c.read(accountModeProvider), isFalse);
      license.set(LicenseKind.staff);
      expect(c.read(accountModeProvider), isTrue);
    });
  });

  group('router', () {
    late FakeAuth auth;
    late FakeProfileDao dao;
    late FakeLicense license;
    late StreamController<SyncState> status;
    late ProviderContainer container;

    setUp(() {
      auth = FakeAuth();
      dao = FakeProfileDao();
      license = FakeLicense(LicenseKind.trial);
      status = StreamController<SyncState>();
    });
    tearDown(() => status.close());

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> pumpApp(WidgetTester tester) async {
      container = ProviderContainer(overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        businessProfileDaoProvider.overrideWithValue(dao),
        syncStateProvider.overrideWith((_) => status.stream),
        licenseProvider.overrideWith((_) => license),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const BusyBuddyApp()));
      await settle(tester);
    }

    Future<void> signInWithCode(WidgetTester tester) async {
      await tester.enterText(find.byKey(const Key('email')), 'staff@example.com');
      await tester.tap(find.text('Send code'));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('code')), '123456');
      await tester.tap(find.text('Verify'));
      await settle(tester);
    }

    testWidgets('a trial device without a shop starts at onboarding with all three options', (tester) async {
      await pumpApp(tester);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.textContaining('Start a new shop on this phone'), findsOneWidget);
      expect(find.text('Have an invite code?'), findsOneWidget);
      expect(find.text('Sign in'), findsOneWidget);
      expect(find.text('Sign out'), findsNothing);
    });

    testWidgets('an expired trial can still join a shop or sign in', (tester) async {
      license = FakeLicense(LicenseKind.trial, day: 20);
      await pumpApp(tester);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Have an invite code?'), findsOneWidget);
      expect(find.text('Sign in'), findsOneWidget);
    });

    testWidgets('a one-time device has no account options', (tester) async {
      license = FakeLicense(LicenseKind.oneTime);
      await pumpApp(tester);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Have an invite code?'), findsNothing);
      expect(find.text('Sign in'), findsNothing);
    });

    testWidgets('without the backend defines there is no login and no account option', (tester) async {
      auth = FakeAuth(enabled: false);
      license = FakeLicense(LicenseKind.none);
      await pumpApp(tester);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Have an invite code?'), findsNothing);
      expect(find.text('Sign in'), findsNothing);
    });

    for (final kind in [LicenseKind.subscription, LicenseKind.staff, LicenseKind.none]) {
      testWidgets('a signed-out ${kind.dbName} device must sign in, with no way back', (tester) async {
        license = FakeLicense(kind);
        dao.profile = shop;
        await pumpApp(tester);
        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byKey(const Key('loginBack')), findsNothing);
      });
    }

    testWidgets('a signed-in device is in account mode whatever its kind', (tester) async {
      auth = FakeAuth(user: 'user-1');
      dao.profile = shop;
      await pumpApp(tester);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(HomeShell), findsOneWidget);
      expect(find.byType(LoginScreen), findsNothing);
    });

    testWidgets('waits on the start screen while the license loads', (tester) async {
      license = FakeLicense(null);
      await pumpApp(tester);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsNothing);

      license.set(LicenseKind.none);
      await settle(tester);
      expect(find.byType(LoginScreen), findsOneWidget);
    });

    testWidgets('a local shop cannot reach the login screen', (tester) async {
      dao.profile = shop;
      await pumpApp(tester);
      expect(find.byType(HomeShell), findsOneWidget);

      container.read(routerProvider).go('/login');
      await settle(tester);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(HomeShell), findsOneWidget);

      // Not even with a flow left over from onboarding.
      container.read(accountFlowProvider.notifier).start(AccountFlow.signIn);
      container.read(routerProvider).go('/login');
      await settle(tester);
      expect(find.byType(LoginScreen), findsNothing);
    });

    testWidgets('a local device without an account cannot open the invite code screen', (tester) async {
      await pumpApp(tester);
      container.read(routerProvider).go('/onboarding/join');
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
    });

    testWidgets('sign in: back returns to onboarding; a sign-in waits for the first sync', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Sign in'));
      await settle(tester);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.text('Sign in to\nBusyBuddy'), findsOneWidget);

      await tester.tap(find.byKey(const Key('loginBack')));
      await settle(tester);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(container.read(accountFlowProvider), isNull);

      await tester.tap(find.text('Sign in'));
      await settle(tester);
      await signInWithCode(tester);
      expect(find.byType(SyncingScreen), findsOneWidget);

      // The account has no shop: the signed-in onboarding.
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Sign out'), findsOneWidget);
    });

    testWidgets('sign in: an owner whose first sync brings the shop enters it once', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Sign in'));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('email')), 'owner@example.com');
      await tester.tap(find.text('Send code'));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('code')), '123456');
      // As on a device, the profile read takes a while, and the first sync is
      // quicker than a page transition: no settling in between.
      final read = Completer<void>();
      dao.gate = read.future;
      await tester.tap(find.text('Verify'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(HomeShell), findsNothing);
      read.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      dao.profile = shop;
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      }
      expect(find.byType(HomeShell), findsOneWidget);
      expect(find.byType(SyncingScreen), findsNothing);
    });

    for (final codeSent in [false, true]) {
      testWidgets('sign in: system back on the ${codeSent ? 'code' : 'email'} step returns to onboarding',
          (tester) async {
        await pumpApp(tester);
        await tester.tap(find.text('Sign in'));
        await settle(tester);
        if (codeSent) {
          await tester.enterText(find.byKey(const Key('email')), 'staff@example.com');
          await tester.tap(find.text('Send code'));
          await settle(tester);
        }
        expect(find.byKey(Key(codeSent ? 'code' : 'email')), findsOneWidget);

        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(find.byType(LoginScreen), findsNothing);
        expect(find.byType(ProfileTypeScreen), findsOneWidget);
        expect(container.read(accountFlowProvider), isNull);
      });
    }

    testWidgets('join a shop: sign in, the invite code, staff, no trial', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Have an invite code?'));
      await settle(tester);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.text('Sign in to\njoin a shop'), findsOneWidget);

      await signInWithCode(tester);
      expect(find.byType(SyncingScreen), findsOneWidget);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      // Straight to the invite code, not the shop types.
      expect(find.byType(JoinShopScreen), findsOneWidget);

      await tester.enterText(find.byKey(const Key('inviteCode')), 'GOOD');
      await tester.tap(find.text('Join shop'));
      await settle(tester);
      expect(auth.joined, ['GOOD']);
      expect(license.staffMarks, 1);
      expect(container.read(licenseProvider).requireValue.kind, LicenseKind.staff);

      dao.profile = shop;
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 2)));
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsNothing);
      expect(find.byType(HomeShell), findsOneWidget);
      expect(container.read(accountFlowProvider), isNull);
    });

    testWidgets('join a shop: back from the invite code leads to the signed-in onboarding', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Have an invite code?'));
      await settle(tester);
      await signInWithCode(tester);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsOneWidget);

      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
    });

    testWidgets('join a shop: system back ends the flow, so a new shop can be created', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Have an invite code?'));
      await settle(tester);
      await signInWithCode(tester);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(JoinShopScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(container.read(accountFlowProvider), isNull);

      await tester.ensureVisible(find.text('Shoes'));
      await settle(tester);
      await tester.tap(find.text('Shoes'));
      await settle(tester);
      expect(find.byType(BusinessDetailsScreen), findsOneWidget);
      expect(find.byType(JoinShopScreen), findsNothing);
    });

    testWidgets('signing out ends the flow: the device is local again', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Have an invite code?'));
      await settle(tester);
      await signInWithCode(tester);
      status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
      await settle(tester);
      // As SyncSession does on sign-in.
      license.set(LicenseKind.none);

      // Sign-out clears the data; the next license row is a new trial.
      await auth.signOut();
      license.set(LicenseKind.trial);
      await settle(tester);
      expect(container.read(accountFlowProvider), isNull);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.byType(ProfileTypeScreen), findsOneWidget);
      expect(find.text('Sign in'), findsOneWidget);
    });
  });

  group('settings', () {
    Future<void> pumpSettings(WidgetTester tester, AuthRepository auth) async {
      final dao = FakeProfileDao()
        ..profile = shop
        ..role = 'owner';
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          businessProfileDaoProvider.overrideWithValue(dao),
          syncStateProvider.overrideWith((_) => const Stream.empty()),
          licenseProvider.overrideWith((_) => FakeLicense(LicenseKind.trial)),
        ],
        child: MaterialApp(theme: AppTheme.lightTheme, home: const SettingsScreen()),
      ));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    testWidgets('a local device has no account and no sign-out', (tester) async {
      await pumpSettings(tester, FakeAuth());
      await tester.scrollUntilVisible(find.byKey(const Key('licenseTile')), 200);
      expect(find.text('Sign out'), findsNothing);
      expect(find.text('Account'), findsNothing);
      expect(find.text('Invite staff'), findsNothing);
    });

    testWidgets('an account device can sign out', (tester) async {
      await pumpSettings(tester, FakeAuth(user: 'user-1'));
      await tester.scrollUntilVisible(find.text('Sign out'), 200);
      expect(find.text('Sign out'), findsOneWidget);
    });
  });
}
