import 'package:sqlite_async/sqlite_async.dart' show SqliteWriteContext;
import 'package:uuid/uuid.dart';
import '../db/base_dao.dart';
import '../models/stock_movement.dart';

/// The stock ledger. Stock is never set directly: every change (opening
/// stock, restock, count, variant-to-plain conversion) is a new
/// stock_movement row, which uploads with a unique id so the server applies it
/// exactly once. The server computes stock_qty from the movements; the client
/// never uploads it.
///
/// Opening stock, restocks and sales are relative, so they add up whatever
/// other devices did. A count (a correction with countedQty) sets the stock
/// to the counted number plus the relative movements recorded at or after
/// it, so two devices counting the same shelf agree. A conversion also sets
/// the stock; the server applies it once per removal of the variants. A
/// relative movement or count older than the latest count or conversion
/// changes nothing: that count already includes it. See supabase/README.md
/// ("Stock ledger").
///
/// So the device shows a change at once, [recordStockMovement] also applies
/// the movement to the local stock_qty by the same rule, as the server's
/// stock_movement_apply trigger does. The next sync replaces the local value
/// with the server's.
class StockMovementDao extends BaseDao<StockMovement> {
  @override
  String get tableName => 'stock_movement';

  @override
  Map<String, dynamic> toMap(StockMovement item) => item.toMap();

  @override
  StockMovement fromMap(Map<String, dynamic> map) => StockMovement.fromMap(map);

  /// Records [item] and applies it to the local stock.
  @override
  Future<int> insert(StockMovement item) async {
    await (await db).writeTransaction((tx) => _insertAndApply(tx, item));
    return 1;
  }

  /// Records a stock change, e.g. a restock (positive [delta]) or a count
  /// ([countedQty]), for [variantId] or, if null, a product without variants.
  Future<void> record({
    required String profileId,
    required String productId,
    String? variantId,
    required int delta,
    int? countedQty,
    required StockMovementReason reason,
  }) async {
    await (await db).writeTransaction((tx) => recordStockMovement(tx,
        profileId: profileId,
        productId: productId,
        variantId: variantId,
        delta: delta,
        countedQty: countedQty,
        reason: reason));
  }

  @override
  Future<int> update(StockMovement item, String id) =>
      throw UnsupportedError('Stock movements are never updated; record a new one');

  @override
  Future<int> delete(String id) =>
      throw UnsupportedError('Stock movements are never deleted; record a new one');

  Future<List<StockMovement>> getByProduct(String productId) =>
      query(where: 'product_id = ?', whereArgs: [productId], orderBy: 'created_at ASC');
}

/// Inserts a movement and applies it to the local stock (see
/// [StockMovementDao]). A count passes the counted stock as [countedQty] and
/// the difference from the local stock as [delta]. For use inside a write
/// transaction.
Future<void> recordStockMovement(
  SqliteWriteContext tx, {
  required String profileId,
  required String productId,
  String? variantId,
  required int delta,
  int? countedQty,
  required StockMovementReason reason,
}) =>
    _insertAndApply(
        tx,
        StockMovement(
          id: const Uuid().v4(),
          profileId: profileId,
          productId: productId,
          variantId: variantId,
          delta: delta,
          countedQty: countedQty,
          reason: reason,
          createdAt: DateTime.now(),
        ));

/// The same test as the server's private.is_stock_reset, in SQL over a
/// stock_movement row.
const _isReset = "(reason = 'conversion' OR (reason = 'correction' AND counted_qty IS NOT NULL))";

Future<void> _insertAndApply(SqliteWriteContext tx, StockMovement m) async {
  final row = m.toMap();
  await insertRow(tx, 'stock_movement', row);

  // Mirrors stock_movement_apply: a movement for a variant of the product
  // changes that variant, and the product total follows; one without a
  // variant changes a product that has no variants. Anything else changes
  // nothing (the server flags it in stock_alert).
  final product = await tx.getOptional(
      'SELECT id FROM product WHERE id = ? AND profile_id = ?', [m.productId, m.profileId]);
  if (product == null) return;
  if (m.variantId != null) {
    final variant = await tx.getOptional(
        'SELECT id FROM product_variant WHERE id = ? AND product_id = ?', [m.variantId, m.productId]);
    if (variant == null) return;
  } else if (await hasVariants(tx, m.productId)) {
    return;
  }

  // The movements of the same variant, or of the product without variants.
  const target = 'product_id = ? AND variant_id IS ? AND id <> ?';
  final targetArgs = [m.productId, m.variantId, m.id];
  final at = row['created_at'] as String;
  final reset = m.reason == StockMovementReason.conversion ||
      (m.reason == StockMovementReason.correction && m.countedQty != null);
  // Times are toDbTime text, so they compare as text.
  final newer = await tx.getOptional(
      'SELECT 1 FROM stock_movement WHERE $target AND $_isReset AND '
      '(created_at > ? OR (? AND created_at = ? AND id > ?))',
      [...targetArgs, at, reset ? 1 : 0, at, m.id]);
  if (newer != null) return; // An already recorded count includes it.

  final String set;
  final List<Object?> args;
  if (reset) {
    final after = (await tx.get(
        'SELECT COALESCE(SUM(delta), 0) AS sum FROM stock_movement WHERE $target AND NOT $_isReset '
        'AND created_at >= ?',
        [...targetArgs, at]))['sum'] as int;
    set = 'stock_qty = ?';
    args = [(m.countedQty ?? m.delta) + after];
  } else {
    set = 'stock_qty = stock_qty + ?';
    args = [m.delta];
  }
  if (m.variantId != null) {
    await tx.execute('UPDATE product_variant SET $set WHERE id = ?', [...args, m.variantId]);
    await syncVariantStockTotal(tx, m.productId);
  } else {
    await tx.execute('UPDATE product SET $set WHERE id = ?', [...args, m.productId]);
  }
}

Future<bool> hasVariants(SqliteWriteContext tx, String productId) async =>
    await tx.getOptional('SELECT 1 FROM product_variant WHERE product_id = ?', [productId]) != null;

/// Sets a product's stock to the sum of its variants' stock (0 if it has
/// none), as the server's product_variant_stock trigger does after every
/// variant insert, delete or stock change.
///
/// Stock writes leave updated_at alone, so they add nothing to the upload
/// beyond stock_qty, which the connector drops.
Future<void> syncVariantStockTotal(SqliteWriteContext tx, String productId) async {
  await tx.execute(
    'UPDATE product SET stock_qty = '
    '(SELECT COALESCE(SUM(stock_qty), 0) FROM product_variant WHERE product_id = ?) '
    'WHERE id = ?',
    [productId, productId],
  );
}
