import 'dart:io';
import 'dart:ui';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:powersync/powersync.dart';
import 'package:share_plus/share_plus.dart';

import '../db/database_helper.dart';
import '../utils/csv.dart';
import '../utils/money.dart';

/// One CSV file of the export.
class ExportFile {
  const ExportFile({required this.label, required this.path, required this.rows});

  /// "Sales", "Stock", ...
  final String label;
  final String path;

  /// Data rows written, without the header.
  final int rows;
}

/// Reports which file is being written and how many rows it has so far.
typedef ExportProgress = void Function(String label, int rows);

/// Opens the system share sheet with [files], anchored at [origin] (the
/// button's global rect; the iPad popover requires one). Replaced in tests.
typedef ShareCsvFiles = Future<void> Function(List<ExportFile> files, Rect? origin);

Future<void> shareCsvFiles(List<ExportFile> files, Rect? origin) async {
  await SharePlus.instance.share(ShareParams(
    subject: 'BusyBuddy data export',
    sharePositionOrigin: origin,
    files: [for (final f in files) XFile(f.path, mimeType: 'text/csv')],
  ));
}

/// Writes the shop's data as CSV files: sales, sale items, stock, expenses,
/// customers and suppliers. It only reads, so it works in read-only mode
/// (see WriteGuard).
///
/// Several files in one share rather than a zip: every spreadsheet and mail
/// app takes a CSV directly, and no archive library or unzip step is needed.
///
/// Rows are read in pages of [pageSize] by keyset (not OFFSET, which rescans)
/// and written as they come, so memory stays flat for a shop with tens of
/// thousands of sales, and the isolate yields between pages.
class CsvExporter {
  CsvExporter({this.pageSize = 1000, DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final int pageSize;
  final DateTime Function() _clock;

  /// Exports [profileId]'s data into [dir] (a fresh temp folder by default).
  /// Amounts are written as decimals at the shop's [money] decimals with a
  /// `currency` column. Money columns are in major units.
  Future<List<ExportFile>> export(
    String profileId,
    MoneyFormat money, {
    Directory? dir,
    ExportProgress? onProgress,
  }) async {
    final db = await DatabaseHelper().database;
    final target = dir ?? await _freshDir();
    final stamp = _stamp(_clock());
    String amount(Object? minor) => minor == null ? '' : money.toInput(minor as int);
    String cur() => csvField(money.currency);

    final specs = <_Spec>[
      _Spec(
        label: 'Sales',
        file: 'sales',
        header: [
          'sale_id', 'date', 'customer_id', 'payment_method', 'subtotal', 'tax', 'discount', 'total', 'currency',
        ],
        sql: "SELECT * FROM sale WHERE profile_id = ?1 AND (COALESCE(created_at, ''), id) > (?2, ?3) "
            "ORDER BY COALESCE(created_at, ''), id LIMIT ?4",
        cursor: (r) => [r['created_at'] ?? '', r['id']],
        row: (r) => [
          csvField(r['id'] as String),
          csvLocalTime(r['created_at'] as String?),
          csvField(r['customer_id'] as String?),
          csvText(r['payment_method'] as String?),
          amount(r['subtotal_minor']),
          amount(r['tax_amount_minor']),
          amount(r['discount_minor']),
          amount(r['total_minor']),
          cur(),
        ],
      ),
      _Spec(
        label: 'Sale items',
        file: 'sale-items',
        header: [
          'sale_item_id', 'sale_id', 'product_id', 'variant_id', 'product_name', 'qty', 'unit_price', 'cost_price',
          'line_total', 'currency',
        ],
        sql: 'SELECT * FROM sale_item WHERE profile_id = ?1 AND id > ?3 ORDER BY id LIMIT ?4',
        cursor: (r) => [null, r['id']],
        row: (r) => [
          csvField(r['id'] as String),
          csvField(r['sale_id'] as String?),
          csvField(r['product_id'] as String?),
          csvField(r['variant_id'] as String?),
          csvText(r['product_name'] as String?),
          '${r['qty'] ?? ''}',
          amount(r['unit_price_minor']),
          amount(r['cost_price_minor']),
          r['unit_price_minor'] == null || r['qty'] == null
              ? ''
              : amount((r['unit_price_minor'] as int) * (r['qty'] as int)),
          cur(),
        ],
      ),
      _Spec(
        label: 'Stock',
        file: 'stock',
        header: [
          'product_id', 'product_name', 'sku', 'barcode', 'category', 'variant_id', 'size', 'color', 'qty',
          'low_stock_threshold', 'price', 'cost_price', 'expiry_date', 'archived', 'currency',
        ],
        // One row per variant, or one for a product without variants: its qty
        // is the variant's stock for a variant row, the product's otherwise.
        sql: 'SELECT p.id AS id, p.name, p.sku, p.barcode, p.category, p.price_minor, p.cost_price_minor, '
            'p.low_stock_threshold, p.expiry_date, p.archived, p.stock_qty AS product_qty, '
            'v.id AS variant_id, v.size, v.color, v.stock_qty AS variant_qty '
            'FROM product p LEFT JOIN product_variant v ON v.product_id = p.id '
            'WHERE p.profile_id = ?1 AND (p.id, COALESCE(v.id, \'\')) > (?3, ?2) '
            'ORDER BY p.id, COALESCE(v.id, \'\') LIMIT ?4',
        cursor: (r) => [r['variant_id'] ?? '', r['id']],
        row: (r) => [
          csvField(r['id'] as String),
          csvText(r['name'] as String?),
          csvText(r['sku'] as String?),
          csvText(r['barcode'] as String?),
          csvText(r['category'] as String?),
          csvField(r['variant_id'] as String?),
          csvText(r['size'] as String?),
          csvText(r['color'] as String?),
          '${(r['variant_id'] == null ? r['product_qty'] : r['variant_qty']) ?? 0}',
          '${r['low_stock_threshold'] ?? ''}',
          amount(r['price_minor']),
          amount(r['cost_price_minor']),
          csvField(r['expiry_date'] as String?),
          r['archived'] == 1 ? 'yes' : 'no',
          cur(),
        ],
      ),
      _Spec(
        label: 'Expenses',
        file: 'expenses',
        header: ['expense_id', 'date', 'category', 'note', 'amount', 'currency', 'created_at'],
        sql: "SELECT * FROM expense WHERE profile_id = ?1 AND (COALESCE(date, ''), id) > (?2, ?3) "
            "ORDER BY COALESCE(date, ''), id LIMIT ?4",
        cursor: (r) => [r['date'] ?? '', r['id']],
        row: (r) => [
          csvField(r['id'] as String),
          csvField(r['date'] as String?),
          csvText(r['category'] as String?),
          csvText(r['note'] as String?),
          amount(r['amount_minor']),
          cur(),
          csvLocalTime(r['created_at'] as String?),
        ],
      ),
      _Spec(
        label: 'Customers',
        file: 'customers',
        header: ['customer_id', 'name', 'phone', 'email', 'created_at'],
        sql: 'SELECT * FROM customer WHERE profile_id = ?1 AND id > ?3 ORDER BY id LIMIT ?4',
        cursor: (r) => [null, r['id']],
        row: (r) => [
          csvField(r['id'] as String),
          csvText(r['name'] as String?),
          csvText(r['phone'] as String?),
          csvText(r['email'] as String?),
          csvLocalTime(r['created_at'] as String?),
        ],
      ),
      _Spec(
        label: 'Suppliers',
        file: 'suppliers',
        header: ['supplier_id', 'name', 'contact', 'email', 'created_at'],
        sql: 'SELECT * FROM supplier WHERE profile_id = ?1 AND id > ?3 ORDER BY id LIMIT ?4',
        cursor: (r) => [null, r['id']],
        row: (r) => [
          csvField(r['id'] as String),
          csvText(r['name'] as String?),
          csvText(r['contact'] as String?),
          csvText(r['email'] as String?),
          csvLocalTime(r['created_at'] as String?),
        ],
      ),
    ];

    final files = <ExportFile>[];
    for (final spec in specs) {
      final path = p.join(target.path, 'busybuddy-${spec.file}-$stamp.csv');
      final count = await _write(db, profileId, spec, File(path), onProgress);
      files.add(ExportFile(label: spec.label, path: path, rows: count));
    }
    return files;
  }

  Future<int> _write(PowerSyncDatabase db, String profileId, _Spec spec, File file, ExportProgress? onProgress) async {
    final sink = file.openWrite(); // UTF-8
    var count = 0;
    try {
      sink.write(csvBom);
      sink.write(csvRow(spec.header));
      Object? afterA = ''; // ?2
      Object? afterB = ''; // ?3
      onProgress?.call(spec.label, 0);
      while (true) {
        final page = await db.getAll(spec.sql, [profileId, afterA, afterB, pageSize]);
        if (page.isEmpty) break;
        final buffer = StringBuffer();
        for (final r in page) {
          buffer.write(csvRow(spec.row(r)));
        }
        sink.write(buffer);
        count += page.length;
        onProgress?.call(spec.label, count);
        final last = spec.cursor(page.last);
        afterA = last[0] ?? '';
        afterB = last[1];
        if (page.length < pageSize) break;
        // Lets the UI paint the progress between pages.
        await Future<void>.delayed(Duration.zero);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    return count;
  }

  /// Old exports are deleted first, so shop data does not pile up in the cache.
  Future<Directory> _freshDir() async {
    final dir = Directory(p.join((await getTemporaryDirectory()).path, 'export'));
    if (await dir.exists()) await dir.delete(recursive: true);
    return dir.create(recursive: true);
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}';
  }
}

class _Spec {
  const _Spec({
    required this.label,
    required this.file,
    required this.header,
    required this.sql,
    required this.cursor,
    required this.row,
  });

  final String label;
  final String file;
  final List<String> header;

  /// `?1` shop id, `?2` and `?3` the keyset position after the last row, `?4`
  /// the page size. Queries that do not use `?2` leave it out.
  final String sql;
  final List<Object?> Function(Map<String, Object?> row) cursor;
  final List<String> Function(Map<String, Object?> row) row;
}
