import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:uuid/uuid.dart';
import '../../../core/dao/product_dao.dart';
import '../../../core/models/product.dart';
import '../../../core/models/product_variant.dart';
import '../../../core/models/sale.dart';
import '../../../core/models/sale_item.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/watch_tables.dart';
import '../../inventory/providers/inventory_providers.dart';

/// A single item in the POS cart.
class CartItem {
  /// The product and variant as last read; see [CartNotifier.refresh].
  Product product;
  ProductVariant? variant;
  int qty;

  /// Actual price per unit for this sale. Starts at the product's suggested
  /// price and can be changed at the counter.
  int unitPriceMinor;

  /// The product price the line's price was last chosen against. A line price
  /// that differs from it is deliberate, not a price change.
  int _knownPriceMinor;

  /// Current stock on hand. Checkout re-checks it in the DB.
  int available;

  /// The product is archived or deleted, or the variant is deleted. The line
  /// can't grow or be sold until that is undone.
  bool unavailable = false;

  CartItem({required this.product, this.variant, this.qty = 1})
      : unitPriceMinor = product.priceMinor,
        _knownPriceMinor = product.priceMinor,
        available = variant?.stockQty ?? product.stockQty;

  int get lineTotalMinor => qty * unitPriceMinor;

  /// The product's price if it has changed and the line doesn't use it, else
  /// null. The line keeps its price until the cashier sets another.
  int? get changedPriceMinor {
    final current = product.priceMinor;
    return current == unitPriceMinor || current == _knownPriceMinor ? null : current;
  }

  String get displayName {
    if (variant != null && variant!.displayName.isNotEmpty) {
      return '${product.name} (${variant!.displayName})';
    }
    return product.name;
  }

  /// Unique key for deduplication in cart.
  String get cartKey => variant != null ? '${product.id}_${variant!.id}' : product.id;
}

/// The cart state notifier.
class CartNotifier extends ChangeNotifier {
  CartNotifier({bool Function()? allowOversell})
      : _allowOversell = allowOversell ?? (() => false);

  /// Read on every add, so a settings change applies to the open cart.
  final bool Function() _allowOversell;
  final List<CartItem> _items = [];
  int _discountMinor = 0;
  String _paymentMethod = 'cash';
  bool _checkingOut = false;

  List<CartItem> get items => List.unmodifiable(_items);

  /// True while a checkout is being written; the Charge button is disabled
  /// and further checkouts are ignored so a double tap can't record twice.
  bool get isCheckingOut => _checkingOut;

  void _setCheckingOut(bool value) {
    _checkingOut = value;
    notifyListeners();
  }
  int get discountMinor => _discountMinor;
  String get paymentMethod => _paymentMethod;

  int get subtotalMinor =>
      _items.fold(0, (sum, item) => sum + item.lineTotalMinor);

  int get totalMinor {
    final total = subtotalMinor - _discountMinor;
    return total < 0 ? 0 : total;
  }

  int get itemCount => _items.fold(0, (sum, item) => sum + item.qty);

  /// Adds one unit. Returns false (and changes nothing) if the line is
  /// unavailable, or that would exceed the stock on hand and oversells aren't
  /// allowed.
  bool addItem(Product product, {ProductVariant? variant}) {
    final key = variant != null ? '${product.id}_${variant.id}' : product.id;
    final idx = _items.indexWhere((i) => i.cartKey == key);
    if (idx >= 0) {
      if (_items[idx].unavailable) return false;
      if (!_allowOversell() && _items[idx].qty >= _items[idx].available) return false;
      _items[idx].qty++;
    } else {
      final item = CartItem(product: product, variant: variant);
      if (!_allowOversell() && item.available < 1) return false;
      _items.add(item);
    }
    notifyListeners();
    return true;
  }

  void removeItem(String cartKey) {
    _items.removeWhere((i) => i.cartKey == cartKey);
    notifyListeners();
  }

  /// Sets a line's quantity; 0 or less removes it. Returns false (and changes
  /// nothing) if raising it to [qty] is on an unavailable line, or exceeds the
  /// stock on hand and oversells aren't allowed.
  bool updateQty(String cartKey, int qty) {
    final idx = _items.indexWhere((i) => i.cartKey == cartKey);
    if (idx < 0) return true;
    if (qty <= 0) {
      _items.removeAt(idx);
    } else {
      final item = _items[idx];
      if (qty > item.qty &&
          (item.unavailable || (!_allowOversell() && qty > item.available))) {
        return false;
      }
      _items[idx].qty = qty;
    }
    notifyListeners();
    return true;
  }

  /// Takes the current products, variants and stock into the lines; a line no
  /// longer stored has no stock. A deleted product or variant leaves the line's
  /// copy as it was. Quantities and line prices stay.
  void refresh(ShopStock stock) {
    for (final item in _items) {
      final product = stock.products[item.product.id];
      final variant = stock.variants[item.variant?.id];
      item.available =
          (item.variant == null ? product?.stockQty : variant?.stockQty) ?? 0;
      item.unavailable = product == null ||
          product.archived ||
          (item.variant != null && variant == null);
      if (product == null) continue;
      if (item.variant != null) {
        if (variant == null) continue;
        item.variant = variant;
      }
      item.product = product;
    }
    notifyListeners();
  }

  /// Sets the actual unit price of a line. [suggestedMinor] is the product
  /// price shown when it was chosen. Negative prices are ignored.
  void updatePrice(String cartKey, int unitPriceMinor, {required int suggestedMinor}) {
    final idx = _items.indexWhere((i) => i.cartKey == cartKey);
    if (idx < 0 || unitPriceMinor < 0) return;
    final item = _items[idx];
    if (unitPriceMinor == item.unitPriceMinor) return;
    item.unitPriceMinor = unitPriceMinor;
    item._knownPriceMinor = suggestedMinor;
    notifyListeners();
  }

  void setDiscountMinor(int d) {
    _discountMinor = d;
    notifyListeners();
  }

  void setPaymentMethod(String m) {
    _paymentMethod = m;
    notifyListeners();
  }

  void clear() {
    _items.clear();
    _discountMinor = 0;
    _paymentMethod = 'cash';
    notifyListeners();
  }
}

final cartProvider = ChangeNotifierProvider((ref) {
  final cart = CartNotifier(
      allowOversell: () => ref.read(activeProfileProvider).value?.allowOversell ?? false);
  ref.listen(authProvider, (_, _) => cart.clear());
  ref.listen(shopStockProvider, (_, next) {
    final stock = next.value;
    if (!next.isLoading && stock != null) cart.refresh(stock);
  });
  return cart;
});

// ── Today's total (minor units) ────────────────────────
final todayTotalProvider = FutureProvider<int>((ref) async {
  watchTables(ref, {'sale'});
  final profileId = ref.watch(activeProfileIdProvider);
  if (profileId == null) return 0;
  return ref.read(saleDaoProvider).getTodayTotalMinor(profileId);
});

// ── Recent sales ───────────────────────────────────────
final recentSalesProvider = FutureProvider<List<Sale>>((ref) async {
  watchTables(ref, {'sale'});
  final profileId = ref.watch(activeProfileIdProvider);
  if (profileId == null) return [];
  return ref.read(saleDaoProvider).getByProfile(profileId, limit: 50);
});

/// Line items of one sale, from the local DB (so it works offline and for
/// sales synced from another device). Cost prices are for the owner only: for
/// staff they are zeroed here, so no screen can show them.
final saleItemsProvider = FutureProvider.family<List<SaleItem>, String>((ref, saleId) async {
  watchTables(ref, {'sale_item'});
  final items = await ref.read(saleItemDaoProvider).getBySale(saleId);
  if (ref.watch(isOwnerProvider)) return items;
  return [for (final i in items) i.copyWith(costPriceMinor: 0)];
});

// ── Checkout logic ─────────────────────────────────────
/// Call as `ref.read(checkoutProvider)()`. Throws if the sale can't be saved
/// (e.g. `SaleRejectedException` when stock ran out); the cart is left intact
/// in that case.
final checkoutProvider =
    Provider<Future<void> Function()>((ref) => () => _checkout(ref));

Future<void> _checkout(Ref ref) async {
  final cart = ref.read(cartProvider);
  final profile = ref.read(activeProfileProvider).value;
  if (profile == null || cart.items.isEmpty || cart.isCheckingOut) return;

  cart._setCheckingOut(true);
  try {
    await _recordCart(ref, cart, profile.id);
  } finally {
    cart._setCheckingOut(false);
    // Refresh stock on success, and on failure too so the POS shows what
    // is actually left.
    invalidateProductViews(ref.invalidate);
  }
}

Future<void> _recordCart(Ref ref, CartNotifier cart, String profileId) async {
  // A sync may not have reached the lines yet: the sale records the current
  // names and cost prices.
  cart.refresh(await ref.read(productDaoProvider).getShopStock(profileId));
  if (cart.items.isEmpty) return;

  const uuid = Uuid();
  final saleId = uuid.v4();
  final now = DateTime.now();

  final sale = Sale(
    id: saleId,
    profileId: profileId,
    createdAt: now,
    subtotalMinor: cart.subtotalMinor,
    taxAmountMinor: 0, // Phase 2 will add tax calculation
    discountMinor: cart.discountMinor,
    totalMinor: cart.totalMinor,
    paymentMethod: cart.paymentMethod,
  );

  final saleItems = cart.items.map((ci) {
    return SaleItem(
      id: uuid.v4(),
      saleId: saleId,
      profileId: profileId,
      productId: ci.product.id,
      productName: ci.displayName,
      variantId: ci.variant?.id,
      qty: ci.qty,
      unitPriceMinor: ci.unitPriceMinor,
      costPriceMinor: ci.product.costPriceMinor,
    );
  }).toList();

  await ref.read(saleDaoProvider).recordSale(sale, saleItems);

  cart.clear();
  ref.invalidate(todayTotalProvider);
  ref.invalidate(recentSalesProvider);
}
