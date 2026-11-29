import 'package:intl/intl.dart';

import '../../../core/db/db_time.dart';
import '../../../core/db/rejected_changes.dart';
import '../../../core/utils/money.dart';

/// An unsaved change in the user's words.
class ChangeDescription {
  const ChangeDescription(this.title, [this.details = const []]);

  final String title;
  final List<String> details;
}

const _nouns = {
  'business_profile': 'shop settings',
  'product': 'product',
  'product_variant': 'variant',
  'customer': 'customer',
  'supplier': 'supplier',
  'expense': 'expense',
  'sale': 'sale',
  'sale_item': 'sale line',
};

const _fieldNames = {
  'price_minor': 'Price',
  'cost_price_minor': 'Cost',
  'amount_minor': 'Amount',
  'low_stock_threshold': 'Low stock alert',
  'sku': 'SKU',
};

/// Columns that mean nothing to the user.
const _hiddenFields = {'id', 'profile_id', 'product_id', 'created_at', 'updated_at', 'image_path', 'stock_qty'};

const _movementReasons = {
  'initial': 'opening stock',
  'restock': 'restock',
  'correction': 'correction',
  'conversion': 'change from variants',
};

/// What [change] holds, for the list. [all] is every unsaved change. Cost
/// prices are left out unless [showCost].
ChangeDescription describeChange(
  UnsentChange change,
  List<UnsentChange> all, {
  required MoneyFormat money,
  required bool showCost,
}) {
  if (change.isPicture) return const ChangeDescription('Product picture');
  final o = change.main;
  final data = o.data ?? const <String, dynamic>{};

  if (change.isNewProduct && !change.waiting) {
    // As the user last left it, with its stock.
    final draft = productDraft(o.rowId, all);
    final p = draft.product;
    final beforeSales = draft.hasWaitingSales ? ' before waiting sales' : '';
    final showStock = !draft.soldBeforeSizesRemoved;
    return ChangeDescription('New product: ${p.name}', [
      [
        'Price ${money.format(p.priceMinor)}',
        if (showStock) 'Stock ${p.stockQty}$beforeSales',
      ].join(' · '),
      if (showCost && p.costPriceMinor > 0) 'Cost ${money.format(p.costPriceMinor)}',
      if (p.sku != null) 'SKU ${p.sku}',
      if (p.barcode != null) 'Barcode ${p.barcode}',
      'Low stock alert ${p.lowStockThreshold}',
      for (final v in draft.variants)
        'Variant ${v.displayName}${showStock ? ': stock ${v.stockQty}$beforeSales' : ''}',
    ]);
  }

  if (change.isNewSale) {
    final at = fromDbTime(data['created_at']);
    return ChangeDescription('Sale: ${money.format(data['total_minor'] as int? ?? 0)}', [
      [
        if (at != null) DateFormat('dd MMM yyyy, hh:mm a').format(at.toLocal()),
        '${data['payment_method'] ?? 'cash'}'.toUpperCase(),
      ].join(' · '),
      for (final i in change.items)
        '${i.data?['qty']} × ${i.data?['product_name']} at '
            '${money.format(i.data?['unit_price_minor'] as int? ?? 0)}',
    ]);
  }

  if (o.table == 'stock_movement') {
    final delta = data['delta'] as int? ?? 0;
    return ChangeDescription('Stock change: ${delta > 0 ? '+' : ''}$delta', [
      [
        // A new product's name is known even once its row has left the device.
        ?o.label ?? _newProductName(data['product_id'], all),
        _movementReasons[data['reason']] ?? '${data['reason']}',
      ].join(' · '),
    ]);
  }

  final noun = _nouns[o.table] ?? o.table;
  final name = (data['name'] ?? o.label) as String?;
  final kind = switch (o.op) { 'PUT' => 'New $noun', 'DELETE' => 'Removal of $noun', _ => 'Change to $noun' };
  return ChangeDescription(name == null ? kind : '$kind: $name', [
    if (o.op == 'PATCH' && data.containsKey('image_path'))
      data['image_path'] == null ? 'Picture removed' : 'Picture changed',
    for (final e in data.entries)
      if (!_hiddenFields.contains(e.key) && (showCost || e.key != 'cost_price_minor'))
        '${_fieldNames[e.key] ?? _sentence(e.key)}: '
            '${e.key.endsWith('_minor') && e.value is int ? money.format(e.value as int) : e.value ?? 'none'}',
  ]);
}

String? _newProductName(Object? productId, List<UnsentChange> all) {
  for (final c in all) {
    if (c.isNewProduct && c.main.rowId == productId) return c.main.data?['name'] as String?;
  }
  return null;
}

String _sentence(String column) {
  final words = column.replaceAll('_', ' ');
  return '${words[0].toUpperCase()}${words.substring(1)}';
}

/// Why [change] is not saved.
List<String> describeReason(
  UnsentChange change,
  List<UnsentChange> all, {
  required MoneyFormat money,
}) {
  final o = change.main;
  if (change.waiting) {
    for (final parent in all) {
      if (change.dependsOn(parent)) {
        final title = describeChange(parent, all, money: money, showCost: false).title;
        return ['Waiting for ${title[0].toLowerCase()}${title.substring(1)}'];
      }
    }
    return const ['Not sent yet. Send it again.'];
  }
  final code = o.code ?? '';
  final short = change.isPicture
      ? 'The picture was not accepted'
      : switch (code) {
          '42501' => 'No permission',
          '23503' => 'It depends on something that is not saved online',
          '23505' => 'It clashes with something already saved online',
          _ when code.startsWith('22') || code == '23514' => 'A value is not allowed',
          _ => 'The server did not accept it',
        };
  final server = [if (code.isNotEmpty) code, if (o.message != null) o.message!].join(': ');
  return [short, if (server.isNotEmpty) server];
}
