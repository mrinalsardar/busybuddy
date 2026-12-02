import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:powersync/powersync.dart';

import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/data_exceptions.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/db_time.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/router/app_router.dart';
import 'package:busybuddy/features/inventory/providers/inventory_providers.dart';
import 'package:busybuddy/features/sales/providers/sales_providers.dart';

import 'test_db.dart';

const profile = BusinessProfile(id: 'profile-1', name: 'Shop', type: BusinessType.shoes);
// Has one variant; its stored stock becomes the variant total (5), not 10.
const product = Product(id: 'product-1', profileId: 'profile-1', name: 'Sneaker', priceMinor: 10000, stockQty: 10);
const variant = ProductVariant(id: 'variant-1', productId: 'product-1', profileId: 'profile-1', size: '42', stockQty: 5);
// No variants.
const plain = Product(
    id: 'product-2', profileId: 'profile-1', name: 'Laces', priceMinor: 9999, costPriceMinor: 6000, stockQty: 10);

Future<PowerSyncDatabase> get db => DatabaseHelper().database;

Future<void> sell(Product p, {String? variantId, int qty = 1, String saleId = 'sale-1', DateTime? at}) =>
    SaleDao().recordSale(
      Sale(id: saleId, profileId: profile.id, createdAt: at ?? DateTime.now(), totalMinor: qty * p.priceMinor),
      [
        SaleItem(
          id: '$saleId-item',
          saleId: saleId,
          profileId: profile.id,
          productId: p.id,
          productName: p.name,
          variantId: variantId,
          qty: qty,
          unitPriceMinor: p.priceMinor,
        ),
      ],
    );

Future<int> stockOf(String productId) async => (await ProductDao().getById(productId))!.stockQty;
Future<int> variantStock() async => (await ProductVariantDao().getById(variant.id))!.stockQty;

Future<List<StockMovement>> movements(String productId) => StockMovementDao().getByProduct(productId);

void main() {
  useTestDatabase();

  setUp(() async {
    await BusinessProfileDao().insert(profile);
    await ProductDao().saveWithVariants(product, isNew: true, variants: [variant]);
    await ProductDao().saveWithVariants(plain, isNew: true);
  });

  group('product delete (F-01)', () {
    test('hard delete of a sold product is blocked, sale items survive', () async {
      await sell(product, variantId: variant.id);

      await expectLater(ProductDao().delete(product.id), throwsA(isA<RecordInUseException>()));
      expect(await SaleItemDao().getBySale('sale-1'), hasLength(1));
    });

    test('archive hides product from lists but keeps sale history', () async {
      await sell(product, variantId: variant.id);

      await ProductDao().archive(product.id);

      final ids = (await ProductDao().getByProfile(profile.id)).map((p) => p.id);
      expect(ids, [plain.id]);
      expect(await ProductDao().getLowStock(profile.id), isEmpty);
      final items = await SaleItemDao().getBySale('sale-1');
      expect(items.single.productName, 'Sneaker');
    });

    test('a product never sold can be deleted, with its variants', () async {
      await ProductDao().delete(product.id);

      expect(await ProductDao().getById(product.id), isNull);
      expect(await ProductVariantDao().getById(variant.id), isNull);
    });

    test('a shop cannot be deleted; clearing local data removes every row', () async {
      await sell(product, variantId: variant.id);

      expect(() => BusinessProfileDao().delete(profile.id), throwsUnsupportedError);
      expect(await BusinessProfileDao().getById(profile.id), isNotNull);

      await DatabaseHelper().deleteDb();

      for (final table in ['business_profile', 'product', 'product_variant', 'sale', 'sale_item', 'stock_movement']) {
        expect(await (await db).getAll('SELECT * FROM $table'), isEmpty, reason: table);
      }
      expect(await (await db).getNextCrudTransaction(), isNull);
    });
  });

  group('insert never replaces (F-03)', () {
    test('inserting an existing id throws and leaves child rows intact', () async {
      await sell(product, variantId: variant.id);

      await expectLater(BusinessProfileDao().insert(profile), throwsA(isA<DuplicateIdException>()));
      expect(await ProductDao().getByProfile(profile.id), hasLength(2));
      expect(await SaleItemDao().getBySale('sale-1'), hasLength(1));
    });

    test('editing a product keeps sale items linked to their variant', () async {
      await sell(product, variantId: variant.id);

      await ProductDao().saveWithVariants(
        product.copyWith(name: 'Sneaker v2'),
        isNew: false,
        variants: [variant.copyWith(stockQty: 9)],
      );

      final item = (await SaleItemDao().getBySale('sale-1')).single;
      expect(item.variantId, variant.id);
      expect(await variantStock(), 9);
    });
  });

  group('transactional product save (F-08)', () {
    test('variants removed from the form are deleted, new ones inserted', () async {
      const added = ProductVariant(id: 'variant-2', productId: 'product-1', profileId: 'profile-1', size: '43');

      await ProductDao().saveWithVariants(product, isNew: false, variants: [added]);

      final ids = (await ProductVariantDao().getByProduct(product.id)).map((v) => v.id);
      expect(ids, ['variant-2']);
    });

    test('failed product write rolls back variant writes', () async {
      const added = ProductVariant(id: 'variant-2', productId: 'product-1', profileId: 'profile-1', size: '43');

      // isNew with an existing id -> product insert fails inside the transaction.
      await expectLater(
        ProductDao().saveWithVariants(product, isNew: true, variants: [added]),
        throwsA(isA<DuplicateIdException>()),
      );
      expect(await ProductVariantDao().getById('variant-2'), isNull);
    });
  });

  group('stock (F-05, F-06)', () {
    test('a product with variants stores the variant total as its stock', () async {
      expect(await stockOf(product.id), 5);

      await ProductDao().saveWithVariants(product, isNew: false, variants: [
        variant.copyWith(stockQty: 2),
        const ProductVariant(id: 'variant-2', productId: 'product-1', profileId: 'profile-1', size: '43', stockQty: 4),
      ]);

      expect(await stockOf(product.id), 6);
    });

    test('selling a variant decrements variant and product stock', () async {
      await sell(product, variantId: variant.id, qty: 2);

      expect(await variantStock(), 3);
      expect(await stockOf(product.id), 3);
    });

    test('overselling is rejected and nothing is written', () async {
      await expectLater(sell(product, variantId: variant.id, qty: 6), throwsA(isA<SaleRejectedException>()));
      await expectLater(sell(plain, qty: 11), throwsA(isA<SaleRejectedException>()));

      expect(await SaleDao().getByProfile(profile.id), isEmpty);
      expect(await variantStock(), 5);
      expect(await stockOf(product.id), 5);
      expect(await stockOf(plain.id), 10);
    });

    test('selling a variant product without picking a variant is rejected', () async {
      await expectLater(sell(product), throwsA(isA<SaleRejectedException>()));
      expect(await SaleDao().getByProfile(profile.id), isEmpty);
    });

    test('with oversells allowed, a sale takes stock negative', () async {
      await BusinessProfileDao().update(profile.copyWith(allowOversell: true), profile.id);

      await sell(product, variantId: variant.id, qty: 7);

      expect(await variantStock(), -2);
      expect(await stockOf(product.id), -2);
      // A variant is still required.
      await expectLater(sell(product, saleId: 'sale-2'), throwsA(isA<SaleRejectedException>()));
    });

    test('with oversells allowed, the cart can go above stock', () {
      final cart = CartNotifier(allowOversell: () => true);
      for (var i = 0; i < 11; i++) {
        expect(cart.addItem(plain), isTrue);
      }
      expect(cart.updateQty(plain.id, 20), isTrue);
      expect(cart.addItem(plain.copyWith(id: 'none', stockQty: 0)), isTrue);
    });

    test('cart will not go above the stock on hand', () {
      final cart = CartNotifier();
      for (var i = 0; i < 10; i++) {
        expect(cart.addItem(plain), isTrue);
      }
      expect(cart.addItem(plain), isFalse);
      expect(cart.updateQty(plain.id, 11), isFalse);
      expect(cart.items.single.qty, 10);
      expect(cart.addItem(plain.copyWith(id: 'none', stockQty: 0)), isFalse);
    });
  });

  group('stock ledger', () {
    test('opening stock is an initial movement of a product that starts at 0', () async {
      final m = (await movements(plain.id)).single;
      expect((m.reason, m.delta, m.variantId), (StockMovementReason.initial, 10, null));

      // For a product with variants, each variant gets its own.
      final v = (await movements(product.id)).single;
      expect((v.reason, v.delta, v.variantId), (StockMovementReason.initial, 5, variant.id));
    });

    test('a changed stock is a count: the counted number and the difference', () async {
      await sell(plain, qty: 3);
      // The form shows 7 and the user enters 9.
      await ProductDao().saveWithVariants(plain.copyWith(stockQty: 9), isNew: false);
      await ProductDao().updateStock(plain.id, 4);

      expect((await movements(plain.id)).map((m) => (m.reason, m.delta, m.countedQty)), [
        (StockMovementReason.initial, 10, null),
        (StockMovementReason.correction, 2, 9),
        (StockMovementReason.correction, -5, 4),
      ]);
      expect(await stockOf(plain.id), 4);
    });

    // Movements another device recorded, as sync brings them.
    Future<void> synced(String id, {int delta = 0, int? countedQty, required String reason, required DateTime at}) async =>
        (await db).execute(
            'INSERT INTO stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?)',
            [id, profile.id, plain.id, delta, countedQty, reason, toDbTime(at)]);

    test('a count sets the stock to the counted number plus the changes recorded after it', () async {
      // Another device whose clock is ahead restocked "later".
      await synced('other-restock', delta: 4, reason: 'restock', at: DateTime.now().add(const Duration(hours: 1)));

      await ProductDao().updateStock(plain.id, 6);

      expect(await stockOf(plain.id), 10);
    });

    test('a change recorded before the latest count changes nothing on the device', () async {
      await synced('other-count',
          delta: -2, countedQty: 8, reason: 'correction', at: DateTime.now().add(const Duration(hours: 1)));
      await (await db).execute('UPDATE product SET stock_qty = 8 WHERE id = ?', [plain.id]);

      await StockMovementDao().record(
          profileId: profile.id, productId: plain.id, delta: 3, reason: StockMovementReason.restock);

      expect(await stockOf(plain.id), 8);
    });

    // In a shop with variant support the form always passes a variant list,
    // empty for a product without variants (#47).
    test('saving a product without variants records only a real stock change', () async {
      Future<List<(StockMovementReason, int)>> ledger() async =>
          [for (final m in await movements(plain.id)) (m.reason, m.delta)];

      await ProductDao().saveWithVariants(plain.copyWith(name: 'Laces v2'), isNew: false, variants: []);

      expect(await ledger(), [(StockMovementReason.initial, 10)]);
      expect(await stockOf(plain.id), 10);

      await ProductDao().saveWithVariants(plain.copyWith(stockQty: 7), isNew: false, variants: []);

      expect(await ledger(), [(StockMovementReason.initial, 10), (StockMovementReason.correction, -3)]);
      expect(await stockOf(plain.id), 7);
    });

    test('a new product with an empty variant list gets one initial movement', () async {
      await ProductDao().saveWithVariants(plain.copyWith(id: 'new'), isNew: true, variants: []);

      expect((await movements('new')).map((m) => (m.reason, m.delta)), [(StockMovementReason.initial, 10)]);
      expect(await stockOf('new'), 10);
    });

    test("adding a first variant records only the variant's stock", () async {
      const first = ProductVariant(id: 'variant-2', productId: 'product-2', profileId: 'profile-1', size: 'L', stockQty: 3);

      await ProductDao().saveWithVariants(plain, isNew: false, variants: [first]);

      expect((await movements(plain.id)).map((m) => (m.reason, m.delta, m.variantId)), [
        (StockMovementReason.initial, 10, null),
        (StockMovementReason.initial, 3, first.id),
      ]);
      expect(await stockOf(plain.id), 3);
    });

    test('a first variant with no stock leaves the product at 0', () async {
      const first = ProductVariant(id: 'variant-2', productId: 'product-2', profileId: 'profile-1', size: 'L');

      await ProductDao().saveWithVariants(plain, isNew: false, variants: [first]);

      expect(await movements(plain.id), hasLength(1));
      expect(await stockOf(plain.id), 0);
    });

    test('saving a product with variants records only the changed difference', () async {
      await ProductDao().saveWithVariants(product.copyWith(name: 'Sneaker v2'), isNew: false, variants: [variant]);

      expect(await movements(product.id), hasLength(1));
      expect(await stockOf(product.id), 5);

      await ProductDao().saveWithVariants(product, isNew: false, variants: [variant.copyWith(stockQty: 8)]);

      expect((await movements(product.id)).skip(1).map((m) => (m.reason, m.delta, m.countedQty, m.variantId)),
          [(StockMovementReason.correction, 3, 8, variant.id)]);
      expect(await stockOf(product.id), 8);
    });

    test('a restock adds to the stock', () async {
      await StockMovementDao().record(
          profileId: profile.id, productId: product.id, variantId: variant.id, delta: 3, reason: StockMovementReason.restock);

      expect(await variantStock(), 8);
      expect(await stockOf(product.id), 8);
    });

    test('removing the last variant turns the entered stock into a conversion', () async {
      await ProductDao().saveWithVariants(product.copyWith(stockQty: 12), isNew: false, variants: []);

      expect(await ProductVariantDao().getByProduct(product.id), isEmpty);
      expect((await movements(product.id)).last.reason, StockMovementReason.conversion);
      expect((await movements(product.id)).last.delta, 12);
      expect(await stockOf(product.id), 12);
    });

    // Another device may convert the same product: the server applies only
    // the first conversion, so one of 0 must reach it too.
    test('removing the last variant records the conversion even at 0', () async {
      await ProductDao().saveWithVariants(product.copyWith(stockQty: 0), isNew: false, variants: []);

      final last = (await movements(product.id)).last;
      expect((last.reason, last.delta), (StockMovementReason.conversion, 0));
      expect(await stockOf(product.id), 0);
    });

    test('a sale changes stock locally but records no movement (the server does)', () async {
      await sell(plain, qty: 2);

      expect(await movements(plain.id), hasLength(1));
      expect(await stockOf(plain.id), 8);
    });

    test('deleting a variant keeps its sale lines, without the variant', () async {
      await sell(product, variantId: variant.id);

      await ProductVariantDao().delete(variant.id);

      expect((await SaleItemDao().getBySale('sale-1')).single.variantId, isNull);
      expect(await stockOf(product.id), 0);
    });
  });

  group('schema rules (F-13, F-18)', () {
    test('negative prices are rejected', () async {
      await expectLater(ProductDao().insert(plain.copyWith(id: 'neg-price', priceMinor: -1)),
          throwsA(isA<DataValidationException>()));
      await expectLater(ProductDao().insert(plain.copyWith(id: 'neg-cost', costPriceMinor: -1)),
          throwsA(isA<DataValidationException>()));
      expect(await ProductDao().getById('neg-price'), isNull);
    });

    test('a low stock threshold beyond the server\'s 32-bit column is rejected', () async {
      await expectLater(ProductDao().insert(plain.copyWith(id: 'big-low', lowStockThreshold: 3000000000)),
          throwsA(isA<DataValidationException>()));
      expect(await ProductDao().getById('big-low'), isNull);
      await ProductDao().insert(plain.copyWith(id: 'max-low', lowStockThreshold: 2147483647));
    });

    test('a sale line needs a quantity of at least 1', () async {
      await expectLater(sell(plain, qty: 0), throwsA(isA<DataValidationException>()));
      expect(await SaleDao().getByProfile(profile.id), isEmpty);
    });

    test('barcode is unique per profile among active products', () async {
      await ProductDao().insert(plain.copyWith(id: 'a', barcode: '890'));

      await expectLater(
          ProductDao().insert(plain.copyWith(id: 'b', barcode: '890')), throwsA(isA<DuplicateCodeException>()));
      expect(await ProductDao().getById('b'), isNull);

      await ProductDao().archive('a');
      await ProductDao().insert(plain.copyWith(id: 'b', barcode: '890'));
    });

    test('a duplicate code that came from another device does not block other edits', () async {
      await ProductDao().insert(plain.copyWith(id: 'a', sku: 'S1'));
      // Synced down from a device that was offline: the server accepted it.
      await (await db).execute(
          "INSERT INTO product (id, profile_id, name, sku, archived, stock_qty) VALUES ('b', ?, 'B', 'S1', 0, 0)",
          [profile.id]);
      final b = (await ProductDao().getById('b'))!;

      await ProductDao().saveWithVariants(b.copyWith(name: 'B renamed'), isNew: false);
      expect((await ProductDao().getById('b'))!.name, 'B renamed');

      await expectLater(ProductDao().saveWithVariants(plain.copyWith(sku: 'S1'), isNew: false),
          throwsA(isA<DuplicateCodeException>()));
    });

    test("today's total counts today only, in minor units", () async {
      await sell(plain, saleId: 'today');
      await sell(plain, saleId: 'yesterday', at: DateTime.now().subtract(const Duration(days: 1)));

      expect(await SaleDao().getTodayTotalMinor(profile.id), 9999);
    });

    test("a customer's total spent is calculated from their sales", () async {
      const customer = Customer(id: 'c1', profileId: 'profile-1', name: 'Asha');
      await CustomerDao().insert(customer);
      await sell(plain, saleId: 's1');
      await sell(plain, saleId: 's2');
      await sell(plain, saleId: 's3');
      await (await db).execute("UPDATE sale SET customer_id = 'c1' WHERE id IN ('s1', 's2')");

      expect(await CustomerDao().getTotalSpentMinor('c1'), 2 * 9999);
    });

    test('timestamps are stored as UTC', () async {
      await sell(plain);
      final row = (await (await db).getAll('SELECT * FROM sale')).single;
      expect(row['created_at'] as String, endsWith('Z'));
    });
  });

  group('checkout (F-02, F-07)', () {
    late ProviderContainer container;

    setUp(() async {
      container = ProviderContainer();
      container.read(activeProfileProvider);
      while (container.read(activeProfileProvider).isLoading) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    });

    tearDown(() => container.dispose());

    test('two overlapping checkouts record a single sale', () async {
      container.read(cartProvider).addItem(plain);
      final checkout = container.read(checkoutProvider);

      await Future.wait([checkout(), checkout()]);

      expect(await SaleDao().getByProfile(profile.id), hasLength(1));
      expect(await stockOf(plain.id), 9);
      expect(container.read(cartProvider).items, isEmpty);
      expect(container.read(cartProvider).isCheckingOut, isFalse);
    });

    test('sale item stores the product name, price and cost', () async {
      container.read(cartProvider).addItem(plain);

      await container.read(checkoutProvider)();

      final sale = (await SaleDao().getByProfile(profile.id)).single;
      final item = (await SaleItemDao().getBySale(sale.id)).single;
      expect(item.productName, 'Laces');
      expect(item.unitPriceMinor, 9999);
      expect(item.costPriceMinor, 6000);
    });

    test('sale records the price set at the counter, not the suggested price', () async {
      final cart = container.read(cartProvider)..addItem(plain)..addItem(plain);
      cart.updatePrice(plain.id, 8500, suggestedMinor: 9999);
      expect(cart.subtotalMinor, 17000);

      await container.read(checkoutProvider)();

      final sale = (await SaleDao().getByProfile(profile.id)).single;
      expect(sale.totalMinor, 17000);
      expect((await SaleItemDao().getBySale(sale.id)).single.unitPriceMinor, 8500);
      expect((await ProductDao().getById(plain.id))!.priceMinor, 9999);
    });

    for (final isVariant in [false, true]) {
      test(
          'a sync just before checkout records the current name and cost at the line price '
          '(${isVariant ? 'variant' : 'plain'} line)', () async {
        const shirt = Product(id: 'shirt', profileId: 'profile-1', name: 'Shirt', priceMinor: 500);
        const medium = ProductVariant(
            id: 'm', productId: 'shirt', profileId: 'profile-1', size: 'M', stockQty: 5);
        if (isVariant) {
          await ProductDao().saveWithVariants(shirt, isNew: true, variants: [medium]);
        }
        final cart = container.read(cartProvider);
        isVariant ? cart.addItem(shirt, variant: medium) : cart.addItem(plain);
        final id = isVariant ? shirt.id : plain.id;
        final database = await DatabaseHelper().database;
        await database.execute(
            "UPDATE product SET name = 'Renamed', price_minor = 12000, cost_price_minor = 7000 "
            'WHERE id = ?', [id]);
        await database.execute("UPDATE product_variant SET size = 'L' WHERE id = 'm'");

        // No wait: the change notification has not reached the cart.
        await container.read(checkoutProvider)();

        final sale = (await SaleDao().getByProfile(profile.id)).single;
        final item = (await SaleItemDao().getBySale(sale.id)).single;
        final price = isVariant ? 500 : 9999;
        expect(item.productName, isVariant ? 'Renamed (L)' : 'Renamed');
        expect(item.costPriceMinor, 7000);
        expect(item.unitPriceMinor, price);
        expect(sale.subtotalMinor, price);
        expect(sale.totalMinor, price);
      });
    }

    for (final (change, isVariant, sql) in [
      ('archived product', false, "UPDATE product SET archived = 1 WHERE id = 'product-2'"),
      ('archived product', true, "UPDATE product SET archived = 1 WHERE id = 'product-1'"),
      ('deleted product', false, "DELETE FROM product WHERE id = 'product-2'"),
      ('deleted product', true, "DELETE FROM product WHERE id = 'product-1'"),
      ('deleted variant', true, "DELETE FROM product_variant WHERE id = 'variant-1'"),
    ]) {
      for (final oversell in [false, true]) {
        test(
            'a ${isVariant ? 'variant' : 'plain'} line with a $change just before checkout '
            'is refused with oversell ${oversell ? 'on' : 'off'}', () async {
          final notifier = container.read(activeProfileProvider.notifier);
          await notifier.updateProfile(
              container.read(activeProfileProvider).value!.copyWith(allowOversell: oversell));
          final cart = container.read(cartProvider);
          // An available line first: it must not be recorded or lose stock either.
          cart.addItem(plain.copyWith(id: 'other', name: 'Other', stockQty: 3));
          await ProductDao()
              .insert(plain.copyWith(id: 'other', name: 'Other', stockQty: 3));
          isVariant ? cart.addItem(product, variant: variant) : cart.addItem(plain);
          await (await db).execute(sql);

          // No wait: the change notification has not reached the cart.
          await expectLater(
              container.read(checkoutProvider)(),
              throwsA(isA<SaleRejectedException>().having(
                  (e) => e.message, 'message', contains('is no longer available'))));

          expect(await SaleDao().getByProfile(profile.id), isEmpty);
          expect(await (await db).getAll('SELECT * FROM sale_item'), isEmpty);
          expect(await stockOf('other'), 3);
          expect([for (final i in cart.items) (i.qty, i.unitPriceMinor)],
              [(1, 9999), (1, isVariant ? 10000 : 9999)]);
          // The line can't grow, from the stepper or by adding it again.
          final line = cart.items.last;
          expect(cart.updateQty(line.cartKey, 2), isFalse);
          expect(
              isVariant ? cart.addItem(product, variant: variant) : cart.addItem(plain), isFalse);
          expect(line.qty, 1);

          cart.removeItem(line.cartKey);
          await container.read(checkoutProvider)();
          expect(await SaleDao().getByProfile(profile.id), hasLength(1));
        });
      }
    }

    test('sale detail lists the items, and hides cost from staff', () async {
      container.read(cartProvider).addItem(plain);
      await container.read(checkoutProvider)();
      final sale = (await SaleDao().getByProfile(profile.id)).single;

      final staff = ProviderContainer(overrides: [isOwnerProvider.overrideWithValue(false)]);
      addTearDown(staff.dispose);
      final asStaff = await staff.read(saleItemsProvider(sale.id).future);
      expect(asStaff.single.productName, 'Laces');
      expect(asStaff.single.qty, 1);
      expect(asStaff.single.unitPriceMinor, 9999);
      expect(asStaff.single.lineTotalMinor, 9999);
      expect(asStaff.single.costPriceMinor, 0);

      final owner = ProviderContainer(overrides: [isOwnerProvider.overrideWithValue(true)]);
      addTearDown(owner.dispose);
      expect((await owner.read(saleItemsProvider(sale.id).future)).single.costPriceMinor, 6000);
    });

    test('average selling price is qty-weighted over past sales', () async {
      container.read(cartProvider)
        ..addItem(plain)
        ..addItem(plain)
        ..updatePrice(plain.id, 9000, suggestedMinor: 9999);
      await container.read(checkoutProvider)();
      container.read(cartProvider)
        ..addItem(plain)
        ..updatePrice(plain.id, 9901, suggestedMinor: 9999);
      await container.read(checkoutProvider)();

      final avg = await container.read(avgSellingPriceProvider.future);
      // (2 * 9000 + 9901) / 3 = 9300.33 -> 9300
      expect(avg[plain.id], 9300);
      expect(avg.containsKey(product.id), isFalse);
    });

    test('currency and decimals are fixed once the shop is created', () async {
      final notifier = container.read(activeProfileProvider.notifier);
      await DatabaseHelper().deleteDb();
      // Even a shop with no products or sales.
      const empty = BusinessProfile(id: 'p2', name: 'New', type: BusinessType.general);
      await notifier.setProfile(empty);
      for (final changed in [
        empty.copyWith(currency: 'KWD', currencyDecimals: 3),
        empty.copyWith(currency: 'JPY'),
        empty.copyWith(currencyDecimals: 0),
      ]) {
        await expectLater(notifier.updateProfile(changed), throwsA(isA<StateError>()));
      }
      final saved = (await BusinessProfileDao().getById('p2'))!;
      expect((saved.currency, saved.currencyDecimals), ('INR', 2));
      expect(container.read(activeProfileProvider).value, empty);

      // Other settings still save.
      await notifier.updateProfile(empty.copyWith(allowOversell: true, name: 'Renamed'));
      final renamed = (await BusinessProfileDao().getById('p2'))!;
      expect((renamed.allowOversell, renamed.name), (true, 'Renamed'));
    });

    test('the router is built once, not rebuilt on profile changes (F-15)', () async {
      final router = container.read(routerProvider);
      final current = container.read(activeProfileProvider).value!;

      await container.read(activeProfileProvider.notifier).updateProfile(current.copyWith(allowOversell: true));

      expect(container.read(routerProvider), same(router));
    });

    test('POS list ignores the inventory search and shows stock after a sale', () async {
      container.read(inventorySearchProvider.notifier).state = 'no match';
      expect(await container.read(productListProvider.future), isEmpty);

      container.read(cartProvider).addItem(plain);
      await container.read(checkoutProvider)();

      final pos = await container.read(posProductListProvider.future);
      expect(pos.firstWhere((p) => p.id == plain.id).stockQty, 9);
    });
  });
}
