import 'dart:convert';

import 'package:powersync/powersync.dart';
import 'package:sqlite_async/sqlite_async.dart' show SqliteReadContext, SqliteWriteContext;

import '../images/product_image_store.dart' show productImageBucket;
import '../models/product.dart';
import '../models/product_variant.dart';
import 'data_exceptions.dart';
import 'image_queue.dart';

/// Changes made on this device that are not saved on the server, kept in the
/// local-only `upload_error` table until the user sends them again or deletes
/// them:
///
/// - rejected: the server refused the change for good;
/// - waiting: not sent, because it depends on a new row the server does not
///   have (see [referencedRows]). Sent on its own, the server would refuse it,
///   or accept it and silently do nothing.
///
/// Sending again puts the stored changes back in PowerSync's upload queue as
/// they were, with the same ids. The local tables are not touched: the synced
/// rows bring the result back.

/// `upload_error.table_name` of a rejected product picture upload or removal.
const storageErrorTable = 'storage.$productImageBucket';

/// Columns kept on the device but never uploaded, per table.
const localColumns = {
  'product': {'stock_qty'},
  'product_variant': {'stock_qty'},
  'business_profile': {'google_account_id'},
};

/// A row of a synced table.
typedef RowKey = (String table, String id);

/// The rows a change needs on the server: the row an edit or removal is for,
/// the product of a sale line, variant or stock change, and the variant of a
/// stock change. A sale line's variant is not needed: the server records the
/// sale without it. Nor is a sale's customer.
Set<RowKey> referencedRows(String table, String op, String rowId, Map<String, dynamic>? data) {
  final productId = data?['product_id'];
  final variantId = data?['variant_id'];
  return {
    if (op != 'PUT') (table, rowId),
    if (productId is String && const {'sale_item', 'stock_movement', 'product_variant'}.contains(table))
      ('product', productId),
    if (variantId is String && table == 'stock_movement') ('product_variant', variantId),
  };
}

/// The new rows that are not on the server: later changes that need one of
/// them wait for it.
Future<Set<RowKey>> unsavedRows(SqliteReadContext ctx) async => {
      for (final r in await ctx.getAll(
          "SELECT table_name, row_id FROM upload_error WHERE op = 'PUT' AND table_name <> 'sale_item'"))
        (r['table_name'] as String, r['row_id'] as String),
    };

/// One `upload_error` row.
class UnsentOp {
  UnsentOp.fromRow(Map<String, dynamic> row)
      : entryId = row['id'] as String,
        table = row['table_name'] as String,
        op = row['op'] as String,
        rowId = row['row_id'] as String,
        data = _decode(row['data'] as String?),
        code = row['code'] as String?,
        message = row['message'] as String?,
        label = row['label'] as String?,
        waiting = row['waiting'] == 1,
        // Rows of an older app version have no crud_id: they came first.
        order = row['crud_id'] as int? ?? 0,
        createdAt = row['created_at'] as String? ?? '';

  static Map<String, dynamic>? _decode(String? json) =>
      json == null ? null : jsonDecode(json) as Map<String, dynamic>?;

  final String entryId;
  final String table;

  /// PUT, PATCH or DELETE; for [storageErrorTable], upload or delete.
  final String op;

  /// The row id; for [storageErrorTable], the picture's path.
  final String rowId;
  final Map<String, dynamic>? data;
  final String? code;
  final String? message;

  /// The name of the changed row when the change was recorded, if it had one.
  final String? label;
  final bool waiting;
  final int order;
  final String createdAt;
}

/// What uploads as one request: a row change, or a new sale with its lines.
class UnsentChange {
  UnsentChange(this.main, [List<UnsentOp>? items]) : items = items ?? [];

  final UnsentOp main;

  /// The lines of a sale; empty for any other change.
  final List<UnsentOp> items;

  List<UnsentOp> get ops => [main, ...items];
  String get id => main.entryId;
  bool get waiting => main.waiting;
  bool get isNewSale => main.table == 'sale' && main.op == 'PUT';
  bool get isNewProduct => main.table == 'product' && main.op == 'PUT';
  bool get isPicture => main.table == storageErrorTable;

  /// The new rows this change creates.
  Set<RowKey> get creates => {
        for (final o in ops)
          if (o.op == 'PUT' && o.table != 'sale_item') (o.table, o.rowId),
      };

  Set<RowKey> get references => {
        for (final o in ops) ...referencedRows(o.table, o.op, o.rowId, o.data),
      };

  bool dependsOn(UnsentChange other) =>
      !identical(this, other) && references.any(other.creates.contains);
}

/// One problem for the user: a change that depends on no other unsaved one,
/// with the changes that depend on it.
class RejectedCard {
  RejectedCard(this.root, this._all);

  final UnsentChange root;
  final List<UnsentChange> dependents = [];

  /// Every unsaved change.
  final List<UnsentChange> _all;

  /// See [ProductDraft.soldBeforeSizesRemoved].
  bool get soldBeforeSizesRemoved =>
      isRejectedProduct && productDraft(root.main.rowId, _all).soldBeforeSizesRemoved;

  String get id => root.id;
  List<UnsentChange> get changes => [root, ...dependents];

  /// Whether the root is a rejected new product.
  bool get isRejectedProduct => root.isNewProduct && !root.waiting;

  /// Only a rejected new product can be corrected and sent.
  bool get canFix => isRejectedProduct && !soldBeforeSizesRemoved;
}

int _byAge(UnsentChange a, UnsentChange b) {
  final byOrder = a.main.order.compareTo(b.main.order);
  return byOrder != 0 ? byOrder : a.main.createdAt.compareTo(b.main.createdAt);
}

/// Every unsaved change, oldest first. A refused removal of a picture file is
/// left out: nothing of the user's is lost with it.
Future<List<UnsentChange>> loadUnsentChanges(SqliteReadContext ctx) async {
  final ops = [
    for (final row in await ctx.getAll('SELECT * FROM upload_error')) UnsentOp.fromRow(row),
  ].where((o) => !(o.table == storageErrorTable && o.op != imageUpload)).toList();
  final sales = {
    for (final o in ops)
      if (o.table == 'sale' && o.op == 'PUT') o.rowId: UnsentChange(o),
  };
  final changes = <UnsentChange>[...sales.values];
  for (final o in ops) {
    if (o.table == 'sale' && o.op == 'PUT') continue;
    final sale = o.table == 'sale_item' && o.op == 'PUT' ? sales[o.data?['sale_id']] : null;
    if (sale != null) {
      sale.items.add(o);
    } else {
      changes.add(UnsentChange(o));
    }
  }
  return changes..sort(_byAge);
}

/// [changes] as cards. A change that depends on several others is listed under
/// the oldest.
List<RejectedCard> buildCards(List<UnsentChange> changes) {
  UnsentChange? parentOf(UnsentChange c) {
    for (final other in changes) {
      if (c.dependsOn(other)) return other;
    }
    return null;
  }

  final cards = <UnsentChange, RejectedCard>{
    for (final c in changes)
      if (parentOf(c) == null) c: RejectedCard(c, changes),
  };
  for (final c in changes) {
    if (cards.containsKey(c)) continue;
    var root = c;
    for (var parent = parentOf(root); parent != null; parent = parentOf(root)) {
      root = parent;
    }
    cards[root]!.dependents.add(c);
  }
  return cards.values.toList();
}

Future<List<RejectedCard>> loadRejectedCards(SqliteReadContext ctx) async =>
    buildCards(await loadUnsentChanges(ctx));

/// Every change that needs [roots], directly or through another, with [roots].
List<UnsentChange> withDependents(Iterable<UnsentChange> roots, List<UnsentChange> all) {
  final found = {...roots};
  var grew = true;
  while (grew) {
    grew = false;
    for (final c in all) {
      if (!found.contains(c) && found.any(c.dependsOn)) grew = found.add(c);
    }
  }
  return [for (final c in all) if (found.contains(c)) c];
}

/// Queued changes that need one of [rows] have not been set aside yet. Acting
/// now would miss them: sent after their parent was resent or deleted, they
/// could do nothing on the server without any error.
class ChangesStillQueuedException extends DataException {
  const ChangesStillQueuedException()
      : super('Related changes are still waiting to upload. Try again after they have synced.');
}

/// The card was resolved or changed since it was shown.
class RejectedChangeGoneException extends DataException {
  const RejectedChangeGoneException() : super('The list has changed. Check it and try again.');
}

/// Throws [ChangesStillQueuedException] if the upload queue holds a change
/// that needs one of the new rows of [changes].
Future<void> requireNotQueued(SqliteReadContext ctx, Iterable<UnsentChange> changes) async {
  final rows = {for (final c in changes) ...c.creates};
  if (rows.isEmpty) return;
  for (final queued in await ctx.getAll('SELECT data FROM ps_crud')) {
    final op = jsonDecode(queued['data'] as String) as Map<String, dynamic>;
    final table = op['type'] as String;
    final data = (op['data'] as Map?)?.cast<String, dynamic>();
    // An edit of device-only columns uploads nothing.
    if (op['op'] == 'PATCH' && (data?.keys.every((localColumns[table] ?? const {}).contains) ?? true)) continue;
    if (referencedRows(table, op['op'] as String, op['id'] as String, data).any(rows.contains)) {
      throw const ChangesStillQueuedException();
    }
  }
}

Future<void> forgetChanges(SqliteWriteContext tx, Iterable<UnsentChange> changes) async {
  for (final c in changes) {
    for (final o in c.ops) {
      await tx.execute('DELETE FROM upload_error WHERE id = ?', [o.entryId]);
    }
  }
}

/// The [changes] that sending them would queue: one that also needs an unsaved
/// change outside them stays in the list. [all] is every unsaved change.
List<UnsentChange> sendableChanges(List<UnsentChange> changes, List<UnsentChange> all) {
  final send = [...changes];
  final outside = {for (final c in all) if (!changes.contains(c)) c};
  // Whatever is held back holds back the changes that need it.
  var held = true;
  while (held) {
    final blocked = send.where((c) => outside.any(c.dependsOn)).toList();
    send.removeWhere(blocked.contains);
    outside.addAll(blocked);
    held = blocked.isNotEmpty;
  }
  return send;
}

/// Puts the [sendableChanges] of [changes] back in the upload queue, parents
/// before the changes that need them, otherwise oldest first.
Future<void> requeueChanges(SqliteWriteContext tx, List<UnsentChange> changes, List<UnsentChange> all) async {
  final send = sendableChanges(changes, all);
  final ordered = <UnsentChange>[];
  while (send.isNotEmpty) {
    final next = send.firstWhere((c) => !send.any(c.dependsOn), orElse: () => send.first);
    send.remove(next);
    ordered.add(next);
  }
  await forgetChanges(tx, ordered);
  for (final c in ordered) {
    if (c.isPicture) {
      await _requeuePicture(tx, c.main.rowId);
      continue;
    }
    for (final o in c.ops) {
      // The label goes along: the rows that named the change may be gone if it
      // is recorded again.
      await tx.execute('INSERT INTO powersync_crud (op, id, type, data, metadata) VALUES (?, ?, ?, ?, ?)',
          [o.op, o.rowId, o.table, o.data == null ? null : jsonEncode(o.data), o.label]);
    }
  }
}

Future<void> _requeuePicture(SqliteWriteContext tx, String path) async {
  await queueImageUpload(tx, path);
  // Picture files upload when the row queue does, so queue the product's path
  // again; it changes nothing on the server.
  final product = await tx.getOptional('SELECT id FROM product WHERE image_path = ?', [path]);
  if (product == null) return;
  await tx.execute("INSERT INTO powersync_crud (op, id, type, data) VALUES ('PATCH', ?, 'product', ?)",
      [product['id'], jsonEncode({'image_path': path})]);
}

/// Sends the card [cardId] again, unchanged. If the server refuses it again,
/// it comes back to the list. [shown] holds the ids of the changes the user saw
/// as going; if more would be sent now, nothing is and
/// [RejectedChangeGoneException] is thrown.
Future<void> sendRejectedAgain(PowerSyncDatabase db, String cardId, Set<String> shown) =>
    db.writeTransaction((tx) async {
      final all = await loadUnsentChanges(tx);
      final card = _cardById(all, cardId);
      if (sendableChanges(card.changes, all).any((c) => !shown.contains(c.id))) {
        throw const RejectedChangeGoneException();
      }
      await requireNotQueued(tx, card.changes);
      await requeueChanges(tx, card.changes, all);
    });

/// Everything that deleting the card [card] removes: its changes, and any
/// listed elsewhere that need one of them, as they could never be saved.
List<UnsentChange> deletedWith(RejectedCard card, List<RejectedCard> cards) =>
    withDependents(card.changes, [for (final c in cards) ...c.changes]..sort(_byAge));

/// Deletes the card [cardId] for good. [shown] holds the ids of the changes
/// the user was told would go; if that no longer matches, nothing is deleted
/// and [RejectedChangeGoneException] is thrown.
Future<void> deleteRejected(PowerSyncDatabase db, String cardId, Set<String> shown) =>
    db.writeTransaction((tx) async {
      final all = await loadUnsentChanges(tx);
      final doomed = withDependents(_cardById(all, cardId).changes, all);
      if (doomed.any((c) => !shown.contains(c.id))) throw const RejectedChangeGoneException();
      await requireNotQueued(tx, doomed);
      await forgetChanges(tx, doomed);
    });

RejectedCard _cardById(List<UnsentChange> all, String cardId) =>
    buildCards(all).firstWhere((c) => c.id == cardId, orElse: () => throw const RejectedChangeGoneException());

const fixUnavailableReason = 'Fix and send is not available: this product was sold before its sizes '
    'were removed, so its stock would come out wrong.';

/// The product's draft cannot be sent: see [ProductDraft.soldBeforeSizesRemoved].
class FixUnavailableException extends DataException {
  const FixUnavailableException() : super(fixUnavailableReason);
}

/// A rejected new product as the user last left it, to correct and send.
class ProductDraft {
  ProductDraft._(this.product, this.variants, this.replaced, this.family,
      {required this.soldBeforeSizesRemoved});

  /// With the later edits, and the stock its waiting stock changes add up to.
  /// Sales are not subtracted: they are sent after the product.
  final Product product;
  final List<ProductVariant> variants;

  /// The changes the corrected product stands for: the product's own, its
  /// variants' and its stock changes.
  final List<UnsentChange> replaced;

  /// [replaced] and everything else that needs the product, such as its sales.
  final List<UnsentChange> family;

  bool get hasWaitingSales => family.any((c) => c.isNewSale);

  /// A waiting sale is older than a removal of all the product's sizes, so
  /// [product]'s stock must not be shown or sent.
  final bool soldBeforeSizesRemoved;
}

/// The [productDraft] to correct and send. Throws [FixUnavailableException] if
/// it cannot be.
Future<ProductDraft> loadProductDraft(SqliteReadContext ctx, String productId) async {
  final draft = productDraft(productId, await loadUnsentChanges(ctx));
  if (draft.soldBeforeSizesRemoved) throw const FixUnavailableException();
  return draft;
}

/// The draft of the rejected new product [productId] among [all] unsaved
/// changes. Throws [RejectedChangeGoneException] if it is not one of them.
ProductDraft productDraft(String productId, List<UnsentChange> all) {
  final root = all.firstWhere((c) => c.isNewProduct && !c.waiting && c.main.rowId == productId,
      orElse: () => throw const RejectedChangeGoneException());
  final family = withDependents([root], all);

  final row = <String, dynamic>{...?root.main.data, 'id': productId};
  final variants = <String, Map<String, dynamic>>{};
  final variantIds = <String>{};
  final variantStock = <String, int>{};
  var plainStock = 0;
  var sold = false;
  var soldBeforeSizesRemoved = false;
  final replaced = [root];
  for (final c in family) {
    if (identical(c, root)) continue;
    sold = sold || c.isNewSale;
    final o = c.main;
    if (o.table == 'product' && o.rowId == productId) {
      row.addAll(o.data ?? const {});
    } else if (o.table == 'product_variant' &&
        (variantIds.contains(o.rowId) || o.data?['product_id'] == productId)) {
      variantIds.add(o.rowId);
      // A product's stock restarts when it gains or loses its variants.
      final had = variants.isNotEmpty;
      if (o.op == 'DELETE') {
        variants.remove(o.rowId);
      } else {
        (variants[o.rowId] ??= {'id': o.rowId}).addAll(o.data ?? const {});
      }
      if (had != variants.isNotEmpty) plainStock = 0;
      if (had && variants.isEmpty && sold) soldBeforeSizesRemoved = true;
    } else if (o.table == 'stock_movement' && o.data?['product_id'] == productId) {
      final delta = o.data!['delta'] as int;
      final variantId = o.data!['variant_id'] as String?;
      if (variantId == null) {
        plainStock += delta;
      } else {
        variantStock[variantId] = (variantStock[variantId] ?? 0) + delta;
      }
    } else {
      continue;
    }
    replaced.add(c);
  }

  final variantList = [
    for (final v in variants.values) ProductVariant.fromMap({...v, 'stock_qty': variantStock[v['id']] ?? 0}),
  ];
  final stock = variantList.isEmpty ? plainStock : variantList.fold(0, (sum, v) => sum + v.stockQty);
  return ProductDraft._(Product.fromMap({...row, 'stock_qty': stock}), variantList, replaced, family,
      soldBeforeSizesRemoved: soldBeforeSizesRemoved);
}
