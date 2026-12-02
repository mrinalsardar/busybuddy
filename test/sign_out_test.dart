import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/image_queue.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth, FakeProfileDao, shop;
import 'test_db.dart';

/// Lets the database's real I/O and the widgets' fake timers both progress.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  useTestDatabase(close: false);

  late FakeAuth auth;

  /// Opens the sign-out dialog from Settings.
  Future<void> openSignOutDialog(WidgetTester tester) async {
    auth = FakeAuth(user: 'user-1');
    final dao = FakeProfileDao()
      ..profile = shop
      ..role = 'owner';
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authRepositoryProvider.overrideWithValue(auth),
        businessProfileDaoProvider.overrideWithValue(dao),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
      ],
      child: MaterialApp(theme: AppTheme.lightTheme, home: const SettingsScreen()),
    ));
    await _settle(tester);
    await tester.scrollUntilVisible(find.text('Sign out'), 200);
    await tester.ensureVisible(find.text('Sign out'));
    await _settle(tester);
    await tester.tap(find.text('Sign out'));
    await _settle(tester);
    expect(find.text('Sign out?'), findsOneWidget);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await _settle(tester);
  }

  testWidgets('with nothing waiting, sign-out says the shop stays online', (tester) async {
    await openSignOutDialog(tester);
    expect(find.textContaining('stays in your shop online'), findsOneWidget);
    await close(tester);
  });

  testWidgets('sign-out warns about a picture that has not uploaded, with no row waiting',
      (tester) async {
    await tester.runAsync(() async => (await DatabaseHelper().database)
        .writeTransaction((tx) => queueImageUpload(tx, 'shop-1/p1/a.jpg')));

    await openSignOutDialog(tester);

    expect(find.textContaining('stays in your shop online'), findsNothing);
    expect(
        find.text('Not uploaded yet: 1 product picture. Signing out loses this for good. '
            'Connect to the internet and wait for the upload first.'),
        findsOneWidget);
    expect(find.text('Sign out anyway'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await _settle(tester);
    expect(auth.signedOut, isFalse);
    await close(tester);
  });

  testWidgets('sign-out counts waiting rows and pictures', (tester) async {
    await tester.runAsync(() async {
      final db = await DatabaseHelper().database;
      await db.execute(
          "INSERT INTO supplier (id, profile_id, name) VALUES ('s1', 'shop-1', 'A'), ('s2', 'shop-1', 'B')");
      await db.writeTransaction((tx) async {
        await queueImageUpload(tx, 'shop-1/p1/a.jpg');
        await queueImageUpload(tx, 'shop-1/p2/b.jpg');
      });
    });

    await openSignOutDialog(tester);

    expect(find.textContaining('2 changes and 2 product pictures'), findsOneWidget);
    await close(tester);
  });

  testWidgets('sign-out counts changes the server did not accept', (tester) async {
    await tester.runAsync(() async => (await DatabaseHelper().database).execute(
        'INSERT INTO upload_error (id, table_name, op, row_id, data, code) '
        "VALUES ('e1', 'customer', 'PUT', 'c1', '{}', '22001'), ('e2', 'supplier', 'PUT', 's1', '{}', '22001')"));

    await openSignOutDialog(tester);

    expect(find.textContaining('stays in your shop online'), findsNothing);
    expect(
        find.text('2 changes the server did not accept will be deleted. '
            'Review them under Not saved online first.'),
        findsOneWidget);
    expect(find.text('Sign out anyway'), findsOneWidget);
    await close(tester);
  });
}
