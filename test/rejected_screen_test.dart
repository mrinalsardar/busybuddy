import 'dart:async';

import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/rejected_changes.dart';
import 'package:busybuddy/core/db/supabase_connector.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/router/app_router.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth, FakeProfileDao;
import 'supabase_connector_test.dart' show FakeSupabase, signIn;
import 'test_db.dart';

const _shop = BusinessProfile(id: 'shop-1', name: 'Shop', type: BusinessType.general);

/// Lets the database's real I/O and the widgets' fake timers both progress.
Future<void> _settle(WidgetTester tester, {int turns = 15}) async {
  for (var i = 0; i < turns; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// What SupabaseConnector records when the server refuses the new product
/// "Big" and sets aside its opening stock and, [withSale], a sale of it.
Future<void> _recordRejectedProduct({bool withSale = true}) async {
  final db = await DatabaseHelper().database;
  Future<void> record(int order, String table, String rowId, String data,
          {String? code, String? message, bool waiting = false}) =>
      db.execute(
          'INSERT INTO upload_error (id, table_name, op, row_id, data, code, message, created_at, crud_id, waiting) '
          "VALUES (?, ?, 'PUT', ?, ?, ?, ?, '2026-11-01T09:30:00.000Z', ?, ?)",
          ['e$order', table, rowId, data, code, message, order, waiting ? 1 : 0]);
  await record(1, 'product', 'big',
      '{"profile_id":"shop-1","name":"Big","price_minor":500,"cost_price_minor":321,"low_stock_threshold":3000000000,"archived":0}',
      code: '22003', message: 'value "3000000000" is out of range for type integer');
  await record(2, 'stock_movement', 'm1',
      '{"profile_id":"shop-1","product_id":"big","delta":10,"reason":"initial"}',
      waiting: true);
  if (!withSale) return;
  await record(3, 'sale', 's1',
      '{"profile_id":"shop-1","total_minor":1000,"payment_method":"cash","created_at":"2026-11-01T09:30:00.000Z"}',
      waiting: true);
  await record(4, 'sale_item', 'i1',
      '{"sale_id":"s1","profile_id":"shop-1","product_id":"big","product_name":"Big","qty":2,"unit_price_minor":500}',
      waiting: true);
}

/// A refused edit of a product's price and cost.
Future<void> _recordRejectedEdit() async {
  final db = await DatabaseHelper().database;
  await db.execute(
      'INSERT INTO upload_error (id, table_name, op, row_id, data, code, label, created_at, crud_id, waiting) '
      "VALUES ('e1', 'product', 'PATCH', 'laces', ?, '42501', 'Laces', '2026-11-01T09:30:00.000Z', 1, 0)",
      ['{"price_minor":700,"cost_price_minor":321,"image_path":null}']);
}

void main() {
  useTestDatabase(close: false);

  Future<ProviderContainer> pumpApp(WidgetTester tester, {String role = 'owner'}) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(overrides: [
      // A signed-in device without a license row is kind none, so read-only.
      canWriteProvider.overrideWithValue(true),
      authRepositoryProvider.overrideWithValue(FakeAuth(user: 'user-1')),
      businessProfileDaoProvider.overrideWithValue(FakeProfileDao()
        ..profile = _shop
        ..role = role),
      syncStateProvider.overrideWith((_) => const Stream.empty()),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: Consumer(
          builder: (_, ref, _) =>
              MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: ref.watch(routerProvider))),
    ));
    await _settle(tester);
    return container;
  }

  void screenTest(String name, Future<void> Function(WidgetTester tester) body) {
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
    });
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await _settle(tester);
  }

  screenTest('a banner appears on every tab once a change is refused', (tester) async {
    await pumpApp(tester);
    expect(find.textContaining('not saved online'), findsNothing);

    await tester.runAsync(_recordRejectedProduct);
    await _settle(tester);

    for (final path in ['/', '/inventory', '/sales', '/settings']) {
      GoRouter.of(tester.element(find.byType(Scaffold).first)).go(path);
      await _settle(tester);
      expect(find.text('3 changes were not saved online'), findsOneWidget, reason: path);
    }
    expect(find.widgetWithText(ListTile, 'Not saved online'), findsOneWidget);

    await tap(tester, find.text('Review'));
    expect(find.text('New product: Big'), findsOneWidget);
    expect(find.textContaining('A value is not allowed'), findsOneWidget);
    expect(find.textContaining('22003'), findsOneWidget);
    expect(find.textContaining('Stock 10 before waiting sales'), findsOneWidget);
    // Recorded after the row had left the device, so without a name of its own.
    expect(find.text('Big · opening stock'), findsOneWidget);
    expect(find.textContaining('Cost INR 3.21'), findsOneWidget);
    expect(find.textContaining('Sale: INR 10.00'), findsOneWidget);
    expect(find.textContaining('2 × Big at INR 5.00'), findsOneWidget);
    expect(find.text('Waiting for new product: Big'), findsNWidgets(2));
  });

  screenTest('a currency change from an older version, refused by the server, is listed', (tester) async {
    await tester.runAsync(() async => (await DatabaseHelper().database).execute(
        'INSERT INTO upload_error (id, table_name, op, row_id, data, code, message, label, created_at, crud_id, waiting) '
        "VALUES ('e1', 'business_profile', 'PATCH', 'shop-1', ?, '23514', "
        "'Currency is fixed once the shop is created', 'Shop', '2026-11-01T09:30:00.000Z', 1, 0)",
        ['{"currency":"JPY","currency_decimals":0}']));
    await pumpApp(tester);
    expect(find.text('1 change was not saved online'), findsOneWidget);

    await tap(tester, find.text('Review'));
    expect(find.text('Change to shop settings: Shop'), findsOneWidget);
    expect(find.textContaining('Currency: JPY'), findsOneWidget);
    expect(find.textContaining('23514'), findsOneWidget);
  });

  screenTest('staff do not see cost prices', (tester) async {
    await tester.runAsync(_recordRejectedProduct);
    await pumpApp(tester, role: 'staff');
    await tap(tester, find.text('Review'));

    expect(find.text('New product: Big'), findsOneWidget);
    expect(find.textContaining('3.21'), findsNothing);
  });

  screenTest('delete names what goes and removes nothing until confirmed', (tester) async {
    await tester.runAsync(_recordRejectedProduct);
    await pumpApp(tester);
    await tap(tester, find.text('Review'));

    await tap(tester, find.text('Delete'));
    final dialog = find.byType(AlertDialog);
    for (final text in ['New product: Big', 'Stock change: +10', 'Sale: INR 10.00', '1 sale totalling INR 10.00']) {
      expect(find.descendant(of: dialog, matching: find.textContaining(text)), findsOneWidget, reason: text);
    }
    await tap(tester, find.text('Cancel'));
    expect(find.text('3 changes were not saved online'), findsOneWidget);

    await tap(tester, find.text('Delete'));
    await tap(tester, find.descendant(of: dialog, matching: find.text('Delete for good')));

    expect(find.textContaining('not saved online'), findsNothing);
    expect(find.text('Nothing here. Every refused change has been dealt with.'), findsOneWidget);
  });

  screenTest('send again empties the list and queues the changes', (tester) async {
    await tester.runAsync(_recordRejectedProduct);
    await pumpApp(tester);
    await tap(tester, find.text('Review'));

    await tap(tester, find.text('Send again'));
    // A turn of real I/O for each of the transaction's statements.
    await _settle(tester, turns: 60);

    expect(find.text('New product: Big'), findsNothing);
    final queued = await tester.runAsync(
        () async => (await DatabaseHelper().database).getNextCrudTransaction());
    expect(queued!.crud.map((c) => c.table), ['product', 'stock_movement', 'sale', 'sale_item']);
  });

  screenTest('with no waiting sales, nothing mentions them', (tester) async {
    await tester.runAsync(() => _recordRejectedProduct(withSale: false));
    await pumpApp(tester);
    await tap(tester, find.text('Review'));

    expect(find.textContaining('Stock 10'), findsOneWidget);
    expect(find.textContaining('waiting sales'), findsNothing);

    await tap(tester, find.text('Fix and send'));

    expect(find.text('Fix Product'), findsOneWidget);
    expect(find.textContaining('waiting sales'), findsNothing);
  });

  for (final role in ['owner', 'staff']) {
    screenTest('send again of an edit asks the $role first and cancel changes nothing', (tester) async {
      await tester.runAsync(_recordRejectedEdit);
      await pumpApp(tester, role: role);
      await tap(tester, find.text('Review'));
      Future<List<String>> queued() async => (await tester.runAsync(() async {
            final db = await DatabaseHelper().database;
            return [for (final r in await db.getAll('SELECT data FROM ps_crud')) r['data'] as String];
          }))!;

      await tap(tester, find.text('Send again'));
      final dialog = find.byType(AlertDialog);
      Finder inDialog(String text) => find.descendant(of: dialog, matching: find.textContaining(text));
      expect(inDialog('may replace newer changes'), findsOneWidget);
      expect(inDialog('Change to product: Laces'), findsOneWidget);
      expect(inDialog('Price: INR 7.00'), findsOneWidget);
      expect(inDialog('Picture removed'), findsOneWidget);
      expect(inDialog('3.21'), role == 'owner' ? findsOneWidget : findsNothing);

      await tap(tester, inDialog('Cancel'));
      expect(dialog, findsNothing);
      expect(find.text('Change to product: Laces'), findsOneWidget);
      expect(await queued(), isEmpty);

      await tap(tester, find.text('Send again'));
      await tap(tester, find.descendant(of: dialog, matching: find.text('Send again')));
      await _settle(tester, turns: 60);

      expect(find.text('Change to product: Laces'), findsNothing);
      expect((await queued()).single, contains('PATCH'));
    });
  }

  for (final role in ['owner', 'staff']) {
    screenTest('delete shows the $role what an edit changes', (tester) async {
      await tester.runAsync(_recordRejectedEdit);
      await pumpApp(tester, role: role);
      await tap(tester, find.text('Review'));
      expect(find.text('Picture removed'), findsOneWidget);

      await tap(tester, find.text('Delete'));

      Finder inDialog(String text) =>
          find.descendant(of: find.byType(AlertDialog), matching: find.textContaining(text));
      expect(inDialog('Change to product: Laces'), findsOneWidget);
      expect(inDialog('Picture removed'), findsOneWidget);
      expect(inDialog('3.21'), role == 'owner' ? findsOneWidget : findsNothing);
      await tap(tester, inDialog('Cancel'));
    });
  }

  screenTest('names stay on the card and in both confirmations after a second refusal', (tester) async {
    // A refused new variant with its waiting removal, and a refused product
    // edit. No rows are left to name them from.
    await tester.runAsync(() async {
      final db = await DatabaseHelper().database;
      for (final (order, table, op, rowId, data, label, waiting) in [
        (1, 'product_variant', 'PUT', 'v42', '{"product_id":"shoe","size":"42"}', 'Shoe, 42', 0),
        (2, 'product_variant', 'DELETE', 'v42', null, 'Shoe, 42', 1),
        (3, 'product', 'PATCH', 'laces', '{"price_minor":700,"cost_price_minor":321}', 'Laces', 0),
      ]) {
        await db.execute(
            'INSERT INTO upload_error (id, table_name, op, row_id, data, label, code, crud_id, waiting) '
            "VALUES (?, ?, ?, ?, ?, ?, '42501', ?, ?)",
            ['e$order', table, op, rowId, data, label, order, waiting]);
      }
    });
    await pumpApp(tester, role: 'staff');
    await tap(tester, find.text('Review'));
    Finder button(String card, String text) => find.descendant(
        of: find.ancestor(of: find.text(card), matching: find.byWidgetPredicate((w) => w.key is ValueKey<String>)),
        matching: find.text(text));
    Finder inDialog(String text) => find.descendant(of: find.byType(AlertDialog), matching: find.textContaining(text));
    const cardTitles = {
      'New variant: Shoe, 42': ['New variant: Shoe, 42', 'Removal of variant: Shoe, 42'],
      'Change to product: Laces': ['Change to product: Laces'],
    };

    for (final card in cardTitles.keys) {
      await tap(tester, button(card, 'Send again'));
      if (find.byType(AlertDialog).evaluate().isNotEmpty) {
        await tap(tester, find.descendant(of: find.byType(AlertDialog), matching: find.text('Send again')));
      }
      await _settle(tester, turns: 60);
    }
    expect(find.text('Nothing here. Every refused change has been dealt with.'), findsOneWidget);
    await tester.runAsync(() async {
      final server = FakeSupabase()..reply = (_) => (code: '42501', status: 403);
      await signIn(server.client);
      await SupabaseConnector(server.client, powerSyncUrl: 'http://powersync.test')
          .uploadData(await DatabaseHelper().database);
    });
    await _settle(tester);

    for (final MapEntry(key: card, value: titles) in cardTitles.entries) {
      for (final title in titles) {
        expect(find.text(title), findsOneWidget, reason: 'card: $title');
      }
      for (final action in ['Send again', 'Delete']) {
        await tap(tester, button(card, action));
        for (final title in titles) {
          expect(inDialog(title), findsOneWidget, reason: '$action: $title');
        }
        expect(inDialog('3.21'), findsNothing);
        await tap(tester, inDialog('Cancel'));
      }
    }
  });

  screenTest('a product sold before its sizes were removed says why it cannot be fixed', (tester) async {
    await tester.runAsync(() async {
      await _recordRejectedProduct();
      final db = await DatabaseHelper().database;
      // Sizes added before the sale, and removed after it.
      for (final (order, op, data) in [
        (2, 'PUT', '{"profile_id":"shop-1","product_id":"big","size":"42"}'),
        (5, 'DELETE', null),
      ]) {
        await db.execute(
            'INSERT INTO upload_error (id, table_name, op, row_id, data, created_at, crud_id, waiting) '
            "VALUES (?, 'product_variant', ?, 'v42', ?, '2026-11-01T09:30:00.000Z', ?, 1)",
            ['v$order', op, data, order]);
      }
    });
    await pumpApp(tester);
    await tap(tester, find.text('Review'));

    expect(find.textContaining('sold before its sizes were removed'), findsOneWidget);
    expect(find.text('Fix and send'), findsNothing);
    expect(find.textContaining('Stock 10'), findsNothing);
    expect(find.text('Send again'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);

    // Opened from elsewhere, the form turns back with the reason.
    GoRouter.of(tester.element(find.byType(Scaffold).first)).go('/settings/rejected/fix/big');
    await _settle(tester, turns: 30);

    expect(find.text('Fix Product'), findsNothing);
    expect(find.text('Send again'), findsOneWidget);
  });

  screenTest('fix and send opens the form with the refused values and saves the same product', (tester) async {
    await tester.runAsync(_recordRejectedProduct);
    await pumpApp(tester);
    await tap(tester, find.text('Review'));

    await tap(tester, find.text('Fix and send'));

    String text(String hint) => tester
        .widget<TextField>(find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == hint))
        .controller!
        .text;
    expect(find.text('Fix Product'), findsOneWidget);
    expect(text('Product Name'), 'Big');
    expect(text('Suggested Price'), '5.00');
    expect(text('Cost Price'), '3.21');
    expect(text('Quantity'), '10');
    expect(find.textContaining('stock before the waiting sales'), findsOneWidget);
    expect(text('Low Stock Alert'), '3000000000');
    // The refused value is marked before the user does anything.
    expect(find.text('At most 2147483647'), findsOneWidget);

    await tester.enterText(
        find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == 'Low Stock Alert'), '3');
    await tap(tester, find.text('Fix and Send'));
    await _settle(tester, turns: 90);

    expect(find.text('Fix Product'), findsNothing);
    expect(find.text('Nothing here. Every refused change has been dealt with.'), findsOneWidget);
    final saved = await tester.runAsync(() => ProductDao().getById('big'));
    expect(saved!.lowStockThreshold, 3);
    expect(saved.stockQty, 10);
    final left = await tester.runAsync(
        () async => (await DatabaseHelper().database).readTransaction(loadUnsentChanges));
    expect(left, isEmpty);
  });

  screenTest('after removal from a shop, its waiting sales keep the shop\'s currency format', (tester) async {
    final status = StreamController<SyncState>();
    addTearDown(status.close);
    final dao = FakeProfileDao()
      ..profile = const BusinessProfile(
          id: 'shop-1', name: 'Shop', type: BusinessType.general, currency: 'JPY', currencyDecimals: 0)
      ..role = 'staff';
    final container = ProviderContainer(overrides: [
      authRepositoryProvider.overrideWithValue(FakeAuth(user: 'user-1')),
      businessProfileDaoProvider.overrideWithValue(dao),
      syncStateProvider.overrideWith((_) => status.stream),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: Consumer(
          builder: (_, ref, _) =>
              MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: ref.watch(routerProvider))),
    ));
    status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 1)));
    await _settle(tester);
    await tester.runAsync(_recordRejectedProduct);

    // The owner removed the user: the next sync takes the shop off the device.
    dao.profile = null;
    status.add(SyncState(lastSyncedAt: DateTime(2026, 1, 2)));
    await _settle(tester);
    expect(find.textContaining('You no longer have access to Shop'), findsOneWidget);

    await tap(tester, find.text('Review'));
    expect(find.textContaining('Sale: JPY 1000'), findsOneWidget);
    expect(find.textContaining('2 × Big at JPY 500'), findsOneWidget);
    expect(find.textContaining('INR'), findsNothing);
  });
}
