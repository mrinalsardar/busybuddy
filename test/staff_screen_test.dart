import 'package:busybuddy/core/auth/auth_repository.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/settings/screens/staff_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth, FakeProfileDao, shop;

void main() {
  late FakeAuth auth;
  late FakeProfileDao dao;

  setUp(() {
    auth = FakeAuth(user: 'user-1');
    dao = FakeProfileDao()
      ..profile = shop
      ..role = 'owner';
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> pumpStaff(WidgetTester tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        businessProfileDaoProvider.overrideWithValue(dao),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
      ],
      child: MaterialApp(theme: AppTheme.lightTheme, home: const StaffScreen()),
    ));
    await settle(tester);
  }

  Finder removeButtonOf(String email) =>
      find.descendant(of: find.widgetWithText(ListTile, email), matching: find.text('Remove'));

  testWidgets('the owner sees the members and the unused invite codes', (tester) async {
    await pumpStaff(tester);
    expect(find.text('owner@example.com'), findsOneWidget);
    expect(find.text('asha@example.com'), findsOneWidget);
    expect(find.text('WXYZ234567'), findsOneWidget);
    // The owner cannot be removed.
    expect(removeButtonOf('owner@example.com'), findsNothing);
    expect(removeButtonOf('asha@example.com'), findsOneWidget);
  });

  testWidgets('removing a staff member asks first, then takes them off the list', (tester) async {
    await pumpStaff(tester);
    await tester.tap(removeButtonOf('asha@example.com'));
    await settle(tester);
    expect(find.text('Remove asha@example.com?'), findsOneWidget);
    expect(find.textContaining('next time their device syncs'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(auth.members.map((m) => m.userId), contains('user-2'));
    expect(find.text('asha@example.com'), findsOneWidget);

    await tester.tap(removeButtonOf('asha@example.com'));
    await settle(tester);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Remove')));
    await settle(tester);
    expect(auth.members.map((m) => m.userId), isNot(contains('user-2')));
    expect(find.text('asha@example.com'), findsNothing);
  });

  testWidgets('cancelling an invite code asks first, then takes it off the list', (tester) async {
    await pumpStaff(tester);
    await tester.tap(find.text('Cancel code'));
    await settle(tester);
    expect(find.text('Cancel invite code WXYZ234567?'), findsOneWidget);

    await tester.tap(find.text('Keep'));
    await settle(tester);
    expect(auth.openInvites, hasLength(1));

    await tester.tap(find.text('Cancel code'));
    await settle(tester);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel code')));
    await settle(tester);
    expect(auth.openInvites, isEmpty);
    expect(find.text('WXYZ234567'), findsNothing);
    expect(find.text('No unused invite codes.'), findsOneWidget);
  });

  testWidgets('offline, the list says why and can be retried', (tester) async {
    auth.listFailure = const AuthFailure('Could not reach the server. Check your connection.');
    await pumpStaff(tester);
    expect(find.text('Could not reach the server. Check your connection.'), findsOneWidget);

    auth.listFailure = null;
    await tester.tap(find.text('Try again'));
    await settle(tester);
    expect(find.text('asha@example.com'), findsOneWidget);
  });

  testWidgets('a failed reload after a removal says the list may be out of date', (tester) async {
    await pumpStaff(tester);
    await tester.tap(removeButtonOf('asha@example.com'));
    await settle(tester);
    auth.listFailure = const AuthFailure('Could not reach the server. Check your connection.');
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Remove')));
    await settle(tester);
    expect(auth.members.map((m) => m.userId), isNot(contains('user-2')));
    expect(find.textContaining('may be out of date'), findsOneWidget);

    auth.listFailure = null;
    await tester.fling(find.byType(ListView), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();
    expect(find.textContaining('may be out of date'), findsNothing);
    expect(find.text('asha@example.com'), findsNothing);
  });

  testWidgets('staff get no staff list and no controls', (tester) async {
    dao.role = 'staff';
    await pumpStaff(tester);
    expect(find.text('Only the shop owner can manage staff.'), findsOneWidget);
    expect(find.text('asha@example.com'), findsNothing);
    expect(find.text('Remove'), findsNothing);
    expect(find.text('Cancel code'), findsNothing);
  });
}
