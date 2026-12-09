import 'package:busybuddy/core/auth/auth_repository.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/write_guard.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/license/screens/license_screen.dart';
import 'package:busybuddy/features/license/widgets/read_only_banner.dart';
import 'package:busybuddy/features/settings/screens/staff_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth, FakeProfileDao, shop;

/// The Staff screen's seat counter and choice of who stays, and what a lapsed
/// subscription shows the owner (renew) and staff (ask the owner).
final _t0 = DateTime.utc(2026, 12, 1, 9);

LicenseStatus _status(LicenseKind kind, {DateTime? lapsedAt, int day = 0}) => LicenseStatus(
      kind: kind,
      trialEndsAt: _t0.add(trialLength),
      now: _t0.add(Duration(days: day)),
      signedIn: true,
      lapsedAt: lapsedAt,
    );

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseStatus status) : super(AsyncValue.data(status));

  var refreshed = 0;

  @override
  Future<void> refresh() async => refreshed++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile(BusinessProfile? profile) : super(AsyncValue.data(profile));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  tearDown(() => WriteGuard.allowed = true);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  group('staff screen seats', () {
    late FakeAuth auth;
    late FakeProfileDao dao;
    final staff = [
      StaffMember(userId: 'user-1', email: 'owner@example.com', role: 'owner', joinedAt: DateTime.utc(2026, 1, 1)),
      StaffMember(userId: 's1', email: 'asha@example.com', role: 'staff', joinedAt: DateTime.utc(2026, 1, 2)),
      StaffMember(userId: 's2', email: 'ravi@example.com', role: 'staff', joinedAt: DateTime.utc(2026, 1, 3)),
      StaffMember(userId: 's3', email: 'meena@example.com', role: 'staff', joinedAt: DateTime.utc(2026, 1, 4)),
    ];

    setUp(() {
      auth = FakeAuth(user: 'user-1');
      dao = FakeProfileDao()
        ..profile = shop
        ..role = 'owner';
    });

    Future<void> pump(WidgetTester tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          businessProfileDaoProvider.overrideWithValue(dao),
          syncStateProvider.overrideWith((_) => const Stream.empty()),
        ],
        child: MaterialApp.router(
          theme: AppTheme.lightTheme,
          routerConfig: GoRouter(routes: [
            GoRoute(path: '/', builder: (_, _) => const StaffScreen()),
            GoRoute(path: '/settings/license/subscribe', builder: (_, _) => const Text('Subscribe screen')),
          ]),
        ),
      ));
      await settle(tester);
    }

    String counter(WidgetTester tester) =>
        ((tester.widget<ListTile>(find.byKey(const Key('seatCounter'))).title!) as Text).data!;

    testWidgets('the counter counts staff and unused codes against the seats', (tester) async {
      // FakeAuth: one staff member and one unused code, two seats.
      await pump(tester);
      expect(counter(tester), '2 of 2 seats used');
      expect(find.text('1 staff member · 1 unused code'), findsOneWidget);
      expect(find.byKey(const Key('downgradeWarning')), findsNothing);
      expect(find.byKey(const Key('chooseWhoStays')), findsNothing);
    });

    testWidgets('Add seats opens the subscription', (tester) async {
      auth.seats = const ShopSeats(staffSeats: 5, staff: 1);
      await pump(tester);
      expect(counter(tester), '1 of 5 seats used');
      await tester.tap(find.byKey(const Key('addSeats')));
      await settle(tester);
      expect(find.text('Subscribe screen'), findsOneWidget);
    });

    testWidgets('a pending downgrade warns with its date, and the owner picks who stays', (tester) async {
      auth.members
        ..clear()
        ..addAll(staff);
      auth.seats = ShopSeats(staffSeats: 5, staff: 3, pendingStaffSeats: 2, pendingFrom: DateTime.utc(2027, 1, 9, 12));
      await pump(tester);
      final date = DateFormat('dd MMM yyyy').format(DateTime.utc(2027, 1, 9, 12).toLocal());
      expect(find.text('From $date you have 2 seats; 3 staff'), findsOneWidget);

      await tester.tap(find.byKey(const Key('chooseWhoStays')));
      await settle(tester);
      CheckboxListTile box(String id) => tester.widget<CheckboxListTile>(find.byKey(Key('keep-$id')));
      // Starts from those with a seat now, up to the coming seats.
      expect([box('s1').value, box('s2').value, box('s3').value], [true, true, false]);
      expect(box('s3').onChanged, isNull, reason: 'no more than the coming seats');
      await tester.tap(find.byKey(const Key('keep-s1')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keep-s3')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keepSave')));
      await settle(tester);
      expect(auth.kept.single.toSet(), {'s2', 's3'});
      expect(find.text('Saved who keeps a seat'), findsOneWidget);
    });

    testWidgets('a removed member still named in keepStaff does not block saving', (tester) async {
      auth.members
        ..clear()
        ..addAll(staff);
      auth.seats = ShopSeats(
          staffSeats: 5, staff: 3, pendingStaffSeats: 2, pendingFrom: DateTime.utc(2027, 1, 9, 12), keepStaff: const ['gone', 's2']);
      await pump(tester);
      await tester.tap(find.byKey(const Key('chooseWhoStays')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keep-s1')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('keepSave')));
      await settle(tester);
      expect(auth.kept.single.toSet(), {'s1', 's2'});
    });

    testWidgets('staff without a seat are marked and the owner can swap them in', (tester) async {
      auth.members
        ..clear()
        ..addAll([
          staff[0],
          staff[1],
          StaffMember(
              userId: 's2',
              email: 'ravi@example.com',
              role: 'staff',
              joinedAt: DateTime.utc(2026, 1, 3),
              suspendedAt: DateTime.utc(2026, 12, 1)),
        ]);
      auth.seats = const ShopSeats(staffSeats: 1, staff: 1, suspended: 1);
      await pump(tester);
      expect(find.byKey(const Key('suspendedNotice')), findsOneWidget);
      expect(find.textContaining('no seat, cannot use the shop'), findsOneWidget);
      expect(find.byKey(const Key('chooseWhoStays')), findsOneWidget);
    });

    testWidgets('a server without seats still lists the staff', (tester) async {
      auth.seats = null;
      await pump(tester);
      expect(find.byKey(const Key('seatCounter')), findsNothing);
      expect(find.text('asha@example.com'), findsOneWidget);
    });
  });

  group('lapse', () {
    late FakeAuth auth;
    late _FakeLicense license;

    Future<void> pump(WidgetTester tester, LicenseStatus status, Widget home) async {
      license = _FakeLicense(status);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          licenseProvider.overrideWith((_) => license),
          activeProfileProvider.overrideWith((_) => _FakeProfile(shop)),
          shopRoleProvider.overrideWith(
              (_) async => status.kind == LicenseKind.staff ? ShopRole.staff : ShopRole.owner),
          uploadQueueCountProvider.overrideWith((_) => Stream.value(0)),
        ],
        child: MaterialApp.router(
          theme: AppTheme.lightTheme,
          routerConfig: GoRouter(routes: [
            GoRoute(path: '/', builder: (_, _) => Scaffold(body: home)),
            GoRoute(path: '/settings/license', builder: (_, _) => const Text('License screen')),
            GoRoute(path: '/settings/license/subscribe', builder: (_, _) => const Text('Subscribe screen')),
          ]),
        ),
      ));
      await settle(tester);
    }

    setUp(() => auth = FakeAuth(user: 'user-1'));

    String bannerText(WidgetTester tester) => tester
        .widgetList<Text>(find.descendant(of: find.byType(ReadOnlyBanner), matching: find.byType(Text)))
        .first
        .data!;

    testWidgets("owner in the grace period: a warning with the last day, the app still records", (tester) async {
      await pump(tester, _status(LicenseKind.subscription, lapsedAt: _t0, day: 2), const ReadOnlyBanner());
      expect(find.byKey(const Key('lapseGraceBanner')), findsOneWidget);
      final until = DateFormat('d MMM').format(_t0.add(subscriptionGracePeriod).toLocal());
      expect(bannerText(tester), 'Your subscription has ended. You can record until $until');
      expect(find.text('Renew'), findsOneWidget);
      expect(WriteGuard.allowed, isTrue);
    });

    testWidgets('owner after the grace period: read-only, renew', (tester) async {
      await pump(tester, _status(LicenseKind.subscription, lapsedAt: _t0, day: 8), const ReadOnlyBanner());
      expect(find.byKey(const Key('readOnlyBanner')), findsOneWidget);
      expect(bannerText(tester), 'Read-only: your subscription has ended. Renew it to record again');
      expect(WriteGuard.allowed, isFalse);
      await tester.tap(find.byKey(const Key('readOnlyBanner')));
      await settle(tester);
      expect(find.text('License screen'), findsOneWidget);
    });

    testWidgets('staff: read-only at once, ask the owner', (tester) async {
      await pump(tester, _status(LicenseKind.staff, lapsedAt: _t0), const ReadOnlyBanner());
      expect(bannerText(tester), "Read-only: the shop's subscription has ended. Ask the owner to renew");
      expect(find.text('Renew'), findsNothing);
    });

    testWidgets('no lapse, licensed: no banner', (tester) async {
      await pump(tester, _status(LicenseKind.subscription), const ReadOnlyBanner());
      expect(find.byKey(const Key('readOnlyBanner')), findsNothing);
      expect(find.byKey(const Key('lapseGraceBanner')), findsNothing);
    });

    testWidgets('license screen: the owner renews from the lapse', (tester) async {
      await pump(tester, _status(LicenseKind.subscription, lapsedAt: _t0, day: 8), const LicenseScreen());
      expect(find.byKey(const Key('licenseLapsed')), findsOneWidget);
      expect(find.byKey(const Key('licenseCheckAgain')), findsNothing);
      expect(find.byKey(const Key('licenseChangePlan')), findsNothing);
      await tester.tap(find.byKey(const Key('licenseRenew')));
      await settle(tester);
      expect(find.text('Subscribe screen'), findsOneWidget);
    });

    testWidgets('license screen: staff ask the owner and can check again', (tester) async {
      await pump(tester, _status(LicenseKind.staff, lapsedAt: _t0), const LicenseScreen());
      expect(find.byKey(const Key('licenseRenew')), findsNothing);
      await tester.tap(find.byKey(const Key('licenseCheckAgain')));
      await settle(tester);
      expect(auth.resumed, 1);
      expect(license.refreshed, 1);
    });

    testWidgets('license screen: an active subscription offers a plan change', (tester) async {
      await pump(tester, _status(LicenseKind.subscription), const LicenseScreen());
      expect(find.text('Monthly subscription'), findsOneWidget);
      expect(find.byKey(const Key('licenseLapsed')), findsNothing);
      await tester.tap(find.byKey(const Key('licenseChangePlan')));
      await settle(tester);
      expect(find.text('Subscribe screen'), findsOneWidget);
    });

    testWidgets('license screen: changes waiting to upload are counted', (tester) async {
      license = _FakeLicense(_status(LicenseKind.subscription));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          licenseProvider.overrideWith((_) => license),
          activeProfileProvider.overrideWith((_) => _FakeProfile(shop)),
          uploadQueueCountProvider.overrideWith((_) => Stream.value(42)),
        ],
        child: MaterialApp(theme: AppTheme.lightTheme, home: const LicenseScreen()),
      ));
      await settle(tester);
      expect(find.text('42 changes left to upload.'), findsOneWidget);
    });
  });
}
