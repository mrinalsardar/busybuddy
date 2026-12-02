import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/write_guard.dart';
import 'package:busybuddy/core/export/csv_export.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/core/utils/csv.dart';
import 'package:busybuddy/core/utils/money.dart';
import 'package:busybuddy/features/export/screens/export_screen.dart';
import 'package:busybuddy/features/license/screens/license_screen.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:busybuddy/features/sync/providers/rejected_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'auth_test.dart' show FakeAuth;
import 'data_integrity_test.dart' show profile, product, variant, plain, sell;
import 'test_db.dart';

final _t0 = DateTime.utc(2026, 12, 1, 9);

LicenseStatus _status(LicenseKind kind, {int day = 0}) => LicenseStatus(
    kind: kind, trialEndsAt: _t0.add(const Duration(days: 15)), now: _t0.add(Duration(days: day)));

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseStatus status) : super(AsyncValue.data(status));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile() : super(const AsyncValue.data(profile));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Reads an exported file back, checking the BOM and CRLF row endings.
Future<List<List<String>>> _read(ExportFile f) async {
  final bytes = await File(f.path).readAsBytes();
  expect(bytes.sublist(0, 3), [0xEF, 0xBB, 0xBF], reason: '${f.label} starts with a UTF-8 BOM');
  return _parse(utf8.decode(bytes.sublist(3)));
}

/// A small RFC 4180 reader, so the tests check what a spreadsheet would see.
List<List<String>> _parse(String text) {
  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var quoted = false;
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (quoted) {
      if (c == '"' && i + 1 < text.length && text[i + 1] == '"') {
        field.write('"');
        i++;
      } else if (c == '"') {
        quoted = false;
      } else {
        field.write(c);
      }
    } else if (c == '"') {
      quoted = true;
    } else if (c == ',') {
      row.add(field.toString());
      field.clear();
    } else if (c == '\r' && text[i + 1] == '\n') {
      row.add(field.toString());
      field.clear();
      rows.add(row);
      row = [];
      i++;
    } else {
      field.write(c);
    }
  }
  expect(field.isEmpty && row.isEmpty, isTrue, reason: 'every row ends with CRLF');
  return rows;
}

void main() {
  tearDown(() => WriteGuard.allowed = true);

  group('CSV formatting', () {
    test('quotes commas, quotes, CR and LF, and doubles inner quotes', () {
      expect(csvField('plain'), 'plain');
      expect(csvField('a,b'), '"a,b"');
      expect(csvField('say "hi"'), '"say ""hi"""');
      expect(csvField('two\nlines'), '"two\nlines"');
      expect(csvField('cr\rlf'), '"cr\rlf"');
      expect(csvField(' padded'), '" padded"');
      expect(csvField(null), '');
      expect(csvField(''), '');
      expect(csvRow(['a', csvField('b,c')]), 'a,"b,c"\r\n');
    });

    test('free text that a spreadsheet would run as a formula is defused; numbers are not touched', () {
      expect(csvText('=SUM(A1)'), "'=SUM(A1)");
      expect(csvText('+919876543210'), '+919876543210');
      expect(csvText('+1 (555) 010-0199'), "'+1 (555) 010-0199");
      expect(csvText('+1-555-0100'), "'+1-555-0100");
      expect(csvText('-1-1'), "'-1-1");
      expect(csvText('-1.2.3'), "'-1.2.3");
      expect(csvText('-5'), '-5');
      expect(csvText('-12.50'), '-12.50');
      expect(csvText('+'), "'+");
      expect(csvText('-1+1'), "'-1+1");
      expect(csvText('+1 SUM(A1)'), "'+1 SUM(A1)");
      expect(csvText('-x'), "'-x");
      expect(csvText('@a'), "'@a");
      expect(csvText('Shirt - blue'), 'Shirt - blue');
      expect(csvText('=a,b'), '"\'=a,b"');
    });

    test('money is a plain decimal at the shop decimals, negatives included', () {
      expect(const MoneyFormat('INR', 2).toInput(123456), '1234.56');
      expect(const MoneyFormat('INR', 2).toInput(5), '0.05');
      expect(const MoneyFormat('JPY', 0).toInput(1500), '1500');
      expect(const MoneyFormat('KWD', 3).toInput(1500), '1.500');
      expect(const MoneyFormat('INR', 2).toInput(-250), '-2.50'); // a negative stock-style value stays numeric
    });

    test('timestamps are local ISO-8601 with the offset, and round-trip to the same instant', () {
      const stored = '2026-12-01T21:30:15.123Z';
      final text = csvLocalTime(stored);
      expect(text, matches(r'^2026-12-0[12]T\d\d:\d\d:15\.123[+-]\d\d:\d\d$'));
      expect(DateTime.parse(text).toUtc(), DateTime.parse(stored));
      expect(csvLocalTime(null), '');
      expect(csvLocalTime('not a date'), 'not a date');
    });
  });

  group('export of a shop', () {
    useTestDatabase();
    late Directory out;

    setUp(() async {
      out = await Directory.systemTemp.createTemp('busybuddy_export');
      await BusinessProfileDao().insert(profile.copyWith(name: 'Shop'));
    });
    tearDown(() => out.delete(recursive: true));

    Future<Map<String, List<List<String>>>> exportAll({int pageSize = 1000}) async {
      final files = await CsvExporter(pageSize: pageSize, clock: () => DateTime(2026, 12, 2, 10, 5))
          .export(profile.id, profile.money, dir: out);
      return {for (final f in files) f.label: await _read(f)};
    }

    test('writes the six files with headers, an empty shop included', () async {
      final tables = await exportAll();
      expect(tables.keys, ['Sales', 'Sale items', 'Stock', 'Expenses', 'Customers', 'Suppliers']);
      for (final rows in tables.values) {
        expect(rows, hasLength(1)); // header only
      }
      expect(tables['Sales']!.single, contains('currency'));
      expect(out.listSync().map((e) => e.path.split('/').last), contains('busybuddy-sales-20261202-1005.csv'));
    });

    test('sales, items, stock, expenses: amounts, currency, names with commas, quotes, newlines, unicode', () async {
      const nasty = 'Chai, "special"\nघी 🧈';
      await ProductDao().saveWithVariants(product.copyWith(name: nasty), isNew: true, variants: [variant]);
      await ProductDao().saveWithVariants(plain, isNew: true);
      await sell(product.copyWith(name: nasty), variantId: variant.id, qty: 2, at: DateTime.utc(2026, 11, 20, 8));
      await ExpenseDao().insert(Expense(
          id: 'e-1', profileId: profile.id, amountMinor: 123456, category: '=cmd', note: 'rent, "Nov"', date: DateTime(2026, 11, 3)));
      await CustomerDao().insert(const Customer(id: 'c-1', profileId: 'profile-1', name: 'Asha'));

      final t = await exportAll();

      final sale = t['Sales']![1];
      expect(sale[0], 'sale-1');
      expect(DateTime.parse(sale[1]).toUtc(), DateTime.utc(2026, 11, 20, 8));
      expect(t['Sales']![0].sublist(4), ['subtotal', 'tax', 'discount', 'total', 'currency']);
      expect(sale[7], '200.00'); // 2 x 100.00
      expect(sale.last, 'INR');

      final item = t['Sale items']![1];
      expect(item[4], nasty); // survives the quoting round trip
      expect(item.sublist(5), ['2', '100.00', '0.00', '200.00', 'INR']);

      final stock = t['Stock']!;
      expect(stock, hasLength(3)); // header + variant row + plain product
      final variantRow = stock.firstWhere((r) => r[5] == variant.id);
      expect(variantRow[1], nasty);
      expect(variantRow[6], '42');
      expect(variantRow[8], '3'); // 5 in stock, 2 sold
      final plainRow = stock.firstWhere((r) => r[0] == plain.id);
      expect(plainRow[5], '');
      expect(plainRow[8], '${plain.stockQty}');

      final expense = t['Expenses']![1];
      expect(expense.sublist(0, 6), ['e-1', '2026-11-03', "'=cmd", 'rent, "Nov"', '1234.56', 'INR']);

      expect(t['Customers']![1][1], 'Asha');
    });

    test('currencies with 0 and 3 decimals', () async {
      const jpy = BusinessProfile(id: 'p-jpy', name: 'Tokyo', type: BusinessType.general, currency: 'JPY', currencyDecimals: 0);
      await BusinessProfileDao().insert(jpy);
      await ExpenseDao().insert(Expense(id: 'e-j', profileId: 'p-jpy', amountMinor: 1500, date: DateTime(2026, 11, 3)));
      final files = await CsvExporter().export('p-jpy', jpy.money, dir: out);
      final rows = await _read(files.firstWhere((f) => f.label == 'Expenses'));
      expect(rows[1][4], '1500');
      expect(rows[1][5], 'JPY');
    });

    test('only the given shop is exported', () async {
      await BusinessProfileDao().insert(profile.copyWith(id: 'p-2', name: 'Other'));
      await ExpenseDao().insert(Expense(id: 'e-other', profileId: 'p-2', amountMinor: 100, date: DateTime(2026, 11, 3)));
      final t = await exportAll();
      expect(t['Expenses'], hasLength(1));
    });

    test('pages through more rows than one page, in order, without gaps or repeats', () async {
      final at = DateTime.utc(2026, 11, 20, 8);
      final stocked = plain.copyWith(stockQty: 100);
      await ProductDao().saveWithVariants(stocked, isNew: true);
      for (var i = 0; i < 25; i++) {
        await sell(stocked, saleId: 'sale-${i.toString().padLeft(2, '0')}', at: at.add(Duration(minutes: i % 5)));
      }
      final progress = <int>[];
      final files = await CsvExporter(pageSize: 4).export(profile.id, profile.money,
          dir: out, onProgress: (label, rows) => label == 'Sales' ? progress.add(rows) : null);
      final sales = await _read(files.first);
      final items = await _read(files[1]);
      expect(files.first.rows, 25);
      expect(sales.skip(1).map((r) => r[0]).toSet(), hasLength(25));
      expect(items.skip(1).map((r) => r[0]).toSet(), hasLength(25));
      final times = sales.skip(1).map((r) => DateTime.parse(r[1])).toList();
      expect([...times]..sort(), times, reason: 'chronological');
      expect(progress, [0, 4, 8, 12, 16, 20, 24, 25]);
    });

    test('works in read-only mode: it only reads', () async {
      await ProductDao().saveWithVariants(plain, isNew: true);
      await sell(plain);
      WriteGuard.allowed = false;
      final t = await exportAll();
      expect(t['Sales'], hasLength(2));
      expect(t['Stock'], hasLength(2));
      // Nothing was written by the export.
      expect(await SaleDao().count(), 1);
    });
  });

  group('screens', () {
    final shared = <List<ExportFile>>[];
    final origins = <Rect?>[];

    setUp(() {
      shared.clear();
      origins.clear();
    });

    Widget app(Widget home, {required LicenseStatus status, required bool isOwner, CsvExporter? exporter}) {
      final router = GoRouter(routes: [
        GoRoute(path: '/', builder: (_, _) => home),
        GoRoute(path: '/settings', builder: (_, _) => const SettingsScreen()),
        GoRoute(path: '/settings/export', builder: (_, _) => const ExportScreen()),
        GoRoute(path: '/settings/license', builder: (_, _) => const LicenseScreen()),
      ]);
      addTearDown(router.dispose);
      return ProviderScope(
        overrides: [
          licenseProvider.overrideWith((_) => _FakeLicense(status)),
          activeProfileProvider.overrideWith((_) => _FakeProfile()),
          shopRoleProvider.overrideWith((_) async => isOwner ? ShopRole.owner : ShopRole.staff),
          authRepositoryProvider.overrideWithValue(FakeAuth(enabled: false)),
          unsentCountProvider.overrideWithValue(0),
          shareCsvFilesProvider.overrideWithValue((files, origin) async {
            shared.add(files);
            origins.add(origin);
          }),
          if (exporter != null) csvExporterProvider.overrideWithValue(exporter),
        ],
        child: MaterialApp.router(theme: AppTheme.lightTheme, routerConfig: router),
      );
    }

    final expired = _status(LicenseKind.trial, day: 20);

    testWidgets('owner, read-only: Settings offers Export and it shares the files', (tester) async {
      tester.view.physicalSize = const Size(1080, 3000);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      final exporter = _FakeExporter();
      await tester.pumpWidget(app(const SettingsScreen(), status: expired, isOwner: true, exporter: exporter));
      await tester.pumpAndSettle();

      // Writing is off, exporting is not.
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged, isNull);
      expect(tester.widget<ListTile>(find.byKey(const Key('exportTile'))).enabled, isTrue);

      await tester.tap(find.byKey(const Key('exportTile')));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(find.byKey(const Key('exportButton'))).onPressed, isNotNull);

      await tester.tap(find.byKey(const Key('exportButton')));
      await tester.pump();
      expect(find.byKey(const Key('exportProgress')), findsOneWidget); // spinner while running
      expect(tester.widget<FilledButton>(find.byKey(const Key('exportButton'))).onPressed, isNull);
      exporter.finish();
      await tester.pumpAndSettle();

      expect(shared, hasLength(1));
      expect(shared.single.map((f) => f.label), ['Sales']);
      // The share sheet is anchored at the button (the iPad popover needs it).
      expect(origins.single, tester.getRect(find.byKey(const Key('exportButton'))));
      expect(find.byKey(const Key('exportDone')), findsOneWidget);
      expect(find.byKey(const Key('exportProgress')), findsNothing);
    });

    testWidgets('a failed export shows the error and shares nothing', (tester) async {
      await tester.pumpWidget(app(const ExportScreen(), status: expired, isOwner: true, exporter: _FakeExporter(fail: true)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('exportButton')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('exportError')), findsOneWidget);
      expect(shared, isEmpty);
    });

    testWidgets('the license screen links to Export when read-only', (tester) async {
      await tester.pumpWidget(app(const LicenseScreen(), status: expired, isOwner: true));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('licenseExport')));
      await tester.pumpAndSettle();
      expect(find.byType(ExportScreen), findsOneWidget);
    });

    testWidgets('staff are not offered Export: no Settings tile, no license link, screen refuses', (tester) async {
      await tester.pumpWidget(app(const SettingsScreen(), status: expired, isOwner: false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('exportTile')), findsNothing);

      await tester.pumpWidget(app(const LicenseScreen(), status: expired, isOwner: false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('licenseExport')), findsNothing);

      // A deep link to the screen still exports nothing.
      await tester.pumpWidget(app(const ExportScreen(), status: expired, isOwner: false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('exportOwnerOnly')), findsOneWidget);
      expect(find.byKey(const Key('exportButton')), findsNothing);
    });

    testWidgets('a local or trial device (no account) is the owner and can export', (tester) async {
      final container = ProviderContainer(overrides: [
        activeProfileProvider.overrideWith((_) => _FakeProfile()),
        authRepositoryProvider.overrideWithValue(FakeAuth(enabled: false)),
        syncStateProvider.overrideWith((_) => const Stream.empty()),
      ]);
      addTearDown(container.dispose);
      expect(await container.read(shopRoleProvider.future), ShopRole.owner);
      expect(container.read(isOwnerProvider), isTrue);
    });
  });
}

/// Finishes on demand, so a test can look at the running state.
class _FakeExporter extends CsvExporter {
  _FakeExporter({this.fail = false});

  final bool fail;
  final _gate = Completer<void>();

  void finish() => _gate.complete();

  @override
  Future<List<ExportFile>> export(String profileId, MoneyFormat money,
      {Directory? dir, ExportProgress? onProgress}) async {
    if (fail) throw const FileSystemException('disk full');
    onProgress?.call('Sales', 10);
    await _gate.future;
    return [const ExportFile(label: 'Sales', path: '/x/sales.csv', rows: 10)];
  }
}
