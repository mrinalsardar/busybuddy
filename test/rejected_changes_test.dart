import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/db/rejected_changes.dart';
import 'package:busybuddy/core/db/supabase_connector.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/utils/money.dart';
import 'package:busybuddy/features/sync/screens/change_description.dart';
import 'package:powersync/powersync.dart';

import 'supabase_connector_test.dart' show FakeSupabase, Sent, sell, signIn;
import 'test_db.dart';

const profile = BusinessProfile(id: 'profile-1', name: 'Shop', type: BusinessType.shoes, variantSupport: true);
const good = Product(id: 'good', profileId: 'profile-1', name: 'Laces', priceMinor: 100, stockQty: 10);
const big = Product(
    id: 'big', profileId: 'profile-1', name: 'Big', priceMinor: 500, stockQty: 10, lowStockThreshold: 3000000000);

/// Queues values the app now refuses, as an older version could.
class UncheckedProductDao extends ProductDao {
  @override
  void validate(Product item) {}
}

/// A sale of one of each of [products].
Future<void> sellAll(String saleId, List<Product> products) => SaleDao().recordSale(
      Sale(id: saleId, profileId: profile.id, createdAt: DateTime.utc(2026, 11, 1, 9, 30), totalMinor: 600),
      [
        for (final p in products)
          SaleItem(
              id: '$saleId-${p.id}', saleId: saleId, profileId: profile.id, productId: p.id,
              productName: p.name, qty: 1, unitPriceMinor: p.priceMinor),
      ],
    );

void main() {
  useTestDatabase();

  late FakeSupabase server;
  late SupabaseConnector connector;

  /// Ids of the products the server refuses.
  late Set<String> refused;

  /// Like the real server: a refused product is out of range, and a sale of a
  /// product it does not have breaks a foreign key.
  ({String code, int status})? refuse(Sent s) {
    if (s.method == 'POST' && s.path == 'product' && refused.contains((s.body as Map)['id'])) {
      return (code: '22003', status: 400);
    }
    if (s.path == 'rpc/record_sale' &&
        ((s.body as Map)['items'] as List).any((i) => refused.contains(i['product_id']))) {
      return (code: '23503', status: 409);
    }
    return null;
  }

  Future<PowerSyncDatabase> database() => DatabaseHelper().database;
  Future<void> upload() async => connector.uploadData(await database());
  Future<List<RejectedCard>> cards() async => (await database()).readTransaction(loadRejectedCards);
  Future<bool> queueEmpty() async => await (await database()).getNextCrudTransaction() == null;
  Future<void> sendAgain(RejectedCard card) async =>
      sendRejectedAgain(await database(), card.id, {for (final c in card.changes) c.id});
  Future<ProductDraft> draft(String id) async =>
      (await database()).readTransaction((tx) => loadProductDraft(tx, id));

  String describe(UnsentChange c) => '${c.waiting ? 'waiting' : 'rejected'} ${c.main.op} ${c.main.table}';
  List<Object?> bodies(String path) => [for (final s in server.to(path)) s.body];
  List<String> movements() => [
        for (final b in bodies('stock_movement').cast<Map>()) '${b['product_id']} ${b['reason']} ${b['delta']}'
      ];
  List<Map> sales() => [for (final b in bodies('rpc/record_sale').cast<Map>()) b];

  setUp(() async {
    refused = {big.id};
    server = FakeSupabase()..reply = refuse;
    connector = SupabaseConnector(server.client, powerSyncUrl: 'http://powersync.test');
    await signIn(server.client);
    await BusinessProfileDao().insert(profile);
    await ProductDao().insert(good);
    await upload();
    server.sent.clear();
  });

  group('changes that need a rejected new product', () {
    setUp(() async {
      await UncheckedProductDao().insert(big);
      await sellAll('mixed', [good, big]);
      await UncheckedProductDao().update(big.copyWith(name: 'Big renamed', stockQty: 12), big.id);
      await sellAll('unrelated', [good]);
    });

    test('are set aside without being sent', () async {
      await upload();

      // Sent, any of these would be lost: the server takes a stock change or
      // an edit of a product it does not have, and does nothing.
      expect(server.to('stock_movement'), isEmpty);
      expect(server.to('product').map((s) => s.method), ['POST']);
      expect(sales().map((b) => b['sale']['id']), ['unrelated']);
      expect(await queueEmpty(), isTrue);

      final card = (await cards()).single;
      expect(describe(card.root), 'rejected PUT product');
      expect(card.root.main.code, '22003');
      expect(card.dependents.map(describe), [
        'waiting PUT stock_movement',
        'waiting PUT sale',
        'waiting PATCH product',
        'waiting PUT stock_movement',
      ]);
      // The whole sale waits, the good line with it.
      expect(card.dependents[1].items.map((i) => i.data!['product_id']), [good.id, big.id]);
      expect(card.dependents[2].main.label, 'Big renamed');
    });

    test('send again queues them as they were, in order, with the same ids', () async {
      await upload();
      final held = (await cards()).single.changes;
      refused = {};
      server.sent.clear();

      await sendAgain((await cards()).single);
      expect(await cards(), isEmpty);
      await upload();

      expect(server.sent.map((s) => s.path),
          ['product', 'stock_movement', 'rpc/record_sale', 'product', 'stock_movement']);
      expect((bodies('stock_movement').first as Map)['id'], held[1].main.rowId);
      final sale = sales().single;
      expect(sale['sale']['id'], 'mixed');
      expect(sale['sale']['created_at'], '2026-11-01T09:30:00.000Z');
      expect((sale['items'] as List).map((i) => i['id']), ['mixed-good', 'mixed-big']);
      expect(jsonEncode([for (final s in server.sent) s.body]), isNot(contains('stock_qty')));
      expect(await queueEmpty(), isTrue);
    });

    test('a change refused again comes back to the list', () async {
      await upload();
      server.sent.clear();

      await sendAgain((await cards()).single);
      await upload();

      expect(server.sent.map((s) => s.path), ['product']);
      final card = (await cards()).single;
      expect(describe(card.root), 'rejected PUT product');
      expect(card.dependents, hasLength(4));
    });

    test('delete removes the card with its waiting sales, and only what was shown', () async {
      await upload();
      final card = (await cards()).single;
      final shown = {for (final c in card.changes) c.id};

      await expectLater(deleteRejected(await database(), card.id, {card.id}),
          throwsA(isA<RejectedChangeGoneException>()));
      expect((await cards()).single.changes, hasLength(5));

      await deleteRejected(await database(), card.id, shown);

      expect(await cards(), isEmpty);
      expect(await queueEmpty(), isTrue);
    });

    test('a retried upload records each change once', () async {
      server.reply = (s) =>
          s.path == 'rpc/record_sale' ? throw http.ClientException('offline') : refuse(s);
      await expectLater(upload(), throwsA(isA<http.ClientException>()));
      await expectLater(upload(), throwsA(isA<http.ClientException>()));
      server.reply = refuse;
      await upload();

      expect((await cards()).single.changes, hasLength(5));
    });

    test('no action while a change that needs the card is still queued', () async {
      // The connection drops right after the product is refused.
      server.reply = (s) {
        if (s.path == 'product') return refuse(s);
        throw http.ClientException('offline');
      };
      // The opening stock waits without a request; the next sale cannot go.
      await sellAll('later', [big]);
      await expectLater(upload(), throwsA(isA<http.ClientException>()));
      final card = (await cards()).single;

      await expectLater(sendAgain(card), throwsA(isA<ChangesStillQueuedException>()));
      await expectLater(deleteRejected(await database(), card.id, {for (final c in card.changes) c.id}),
          throwsA(isA<ChangesStillQueuedException>()));

      server.reply = refuse;
      await upload();
      await sendAgain((await cards()).single);
    });

    test('a sale of two rejected products waits until both are sent', () async {
      const other = Product(id: 'other', profileId: 'profile-1', name: 'Other', priceMinor: 100, stockQty: 5);
      refused = {big.id, other.id};
      await ProductDao().insert(other);
      await sellAll('both', [big, other]);
      await upload();
      var list = await cards();
      expect(list.map((c) => c.root.main.rowId), [big.id, other.id]);
      expect(list.first.dependents.map((c) => c.main.rowId), contains('both'));

      refused = {other.id};
      server.sent.clear();
      await sendAgain(list.first);
      await upload();

      expect(sales().map((b) => b['sale']['id']), ['mixed']);
      list = await cards();
      expect(list.single.root.main.rowId, other.id);
      expect(list.single.dependents.map((c) => c.main.rowId), contains('both'));

      refused = {};
      server.sent.clear();
      await sendAgain(list.single);
      await upload();
      expect(sales().map((b) => b['sale']['id']), ['both']);
      expect(await cards(), isEmpty);
    });

    for (final deleted in [0, 1]) {
      test('deleting rejected product ${deleted + 1} of two also removes the sale of both', () async {
        const other = Product(id: 'other', profileId: 'profile-1', name: 'Other', priceMinor: 100, stockQty: 5);
        refused = {big.id, other.id};
        await ProductDao().insert(other);
        await sellAll('both', [big, other]);
        await upload();
        final list = await cards();
        // The sale of both is listed under the first card only.
        expect(list.map((c) => c.changes.any((x) => x.main.rowId == 'both')), [true, false]);
        final kept = list[1 - deleted];
        final keptIds = [
          for (final c in kept.changes)
            if (c.main.rowId != 'both') c.id
        ];
        final doomed = deletedWith(list[deleted], list);

        await deleteRejected(await database(), list[deleted].id, {for (final c in doomed) c.id});

        final left = (await cards()).single;
        expect(left.root.main.rowId, kept.root.main.rowId);
        expect(left.changes.map((c) => c.id), keptIds);
      });
    }

    test('send again sends nothing the user has not seen', () async {
      await upload();
      final card = (await cards()).single;

      await expectLater(sendRejectedAgain(await database(), card.id, {card.id}),
          throwsA(isA<RejectedChangeGoneException>()));

      expect(await queueEmpty(), isTrue);
      expect((await cards()).single.changes, hasLength(5));
    });

    test('rejected changes alone count before the device is cleared', () async {
      await upload();
      final db = await database();

      expect(await LocalOwner.hasPendingUploads(db), isTrue);
      expect(await LocalOwner.unsentCounts(db), (changes: 0, pictures: 0, rejected: 5));
    });

    test('another account gets the conflict screen, and the changes are kept', () async {
      await upload();
      await LocalOwner.write(await database(), 'user-1', 'one@example.com');
      await signIn(server.client, userId: 'user-2');
      final sync = SyncSession(server.client, connector, connectDatabase: () async {});
      await sync.init();
      await sync.idle;

      expect(sync.conflict, isNotNull);
      expect((await cards()).single.changes, hasLength(5));
    });
  });

  group('fix and send', () {
    const shoe = Product(
        id: 'shoe', profileId: 'profile-1', name: 'Shoe', priceMinor: 500, lowStockThreshold: 3000000000);
    const v42 = ProductVariant(id: 'v42', productId: 'shoe', profileId: 'profile-1', size: '42', stockQty: 5);
    const v43 = ProductVariant(id: 'v43', productId: 'shoe', profileId: 'profile-1', size: '43', stockQty: 2);

    test('the draft is the product as last left, with the stock before its sales', () async {
      await UncheckedProductDao().insert(big);
      await sellAll('s1', [big]);
      await UncheckedProductDao().update(big.copyWith(name: 'Big 2', stockQty: 20), big.id);
      await upload();

      final d = await draft(big.id);

      expect(d.product.name, 'Big 2');
      expect(d.product.lowStockThreshold, 3000000000);
      // 10 opening, 1 sold (9 shown), corrected to 20: 21 before the sale.
      expect(d.product.stockQty, 21);
      expect(d.variants, isEmpty);
    });

    test('the draft has the variants and their stock', () async {
      refused = {shoe.id};
      await UncheckedProductDao().saveWithVariants(shoe, isNew: true, variants: [v42, v43]);
      await sell(shoe, saleId: 's1', variantId: v42.id);
      await UncheckedProductDao().saveWithVariants(shoe, isNew: false,
          variants: [v42.copyWith(stockQty: 8, color: 'Red')]);
      await upload();

      final d = await draft(shoe.id);

      expect(d.variants.map((v) => (v.id, v.size, v.color, v.stockQty)), [('v42', '42', 'Red', 9)]);
      expect(d.product.stockQty, 9);
      expect(server.to('product_variant'), isEmpty);
    });

    test('sends the corrected product under the same id, then the waiting sale unchanged', () async {
      await UncheckedProductDao().insert(big);
      await sellAll('mixed', [good, big]);
      await upload();
      refused = {};
      server.sent.clear();
      final d = await draft(big.id);

      await ProductDao().sendFixed(d.product.copyWith(lowStockThreshold: 3), d);

      expect(await cards(), isEmpty);
      await upload();
      expect(server.sent.map((s) => s.path), ['product', 'stock_movement', 'rpc/record_sale']);
      expect(server.sent.first.method, 'POST');
      expect((server.sent.first.body as Map)['id'], big.id);
      expect((server.sent.first.body as Map)['low_stock_threshold'], 3);
      expect(movements(), ['big initial 10']);
      expect(sales().single['sale']['created_at'], '2026-11-01T09:30:00.000Z');
      expect((await ProductDao().getById(big.id))!.stockQty, 10);
    });

    test('creates the product again after a sync removed it from the device', () async {
      await UncheckedProductDao().insert(big);
      await upload();
      final db = await database();
      await db.execute('DELETE FROM product WHERE id = ?', [big.id]);
      await upload();
      refused = {};
      server.sent.clear();
      final d = await draft(big.id);

      await ProductDao().sendFixed(d.product.copyWith(lowStockThreshold: 3), d);
      await upload();

      expect(server.sent.map((s) => '${s.method} ${s.path}'), ['POST product', 'POST stock_movement']);
    });

    test('sends variants the device still has as new rows', () async {
      refused = {shoe.id};
      await UncheckedProductDao().saveWithVariants(shoe, isNew: true, variants: [v42, v43]);
      await sell(shoe, saleId: 's1', variantId: v42.id);
      await upload();
      refused = {};
      server.sent.clear();
      final d = await draft(shoe.id);

      await ProductDao().sendFixed(d.product.copyWith(lowStockThreshold: 3), d, variants: [d.variants.first]);
      await upload();

      expect(server.to('product_variant').where((s) => s.method == 'POST').map((s) => (s.body as Map)['id']),
          ['v42']);
      expect(movements(), ['shoe initial 5']);
      final paths = server.sent.map((s) => s.path).toList();
      expect(paths.last, 'rpc/record_sale');
      expect(await cards(), isEmpty);
    });

    group('a product sold before its sizes were removed', () {
      Future<void> removeSizes(int stock) => UncheckedProductDao()
          .saveWithVariants(shoe.copyWith(stockQty: stock), isNew: false, variants: const []);

      /// Sizes with 10 in stock, 4 sold, then no sizes and a count of 6.
      Future<void> newProductWithSizes() async {
        await UncheckedProductDao()
            .saveWithVariants(shoe, isNew: true, variants: [v42.copyWith(stockQty: 10)]);
        await sell(shoe, saleId: 's1', variantId: v42.id, qty: 4);
        await removeSizes(6);
      }

      /// No sizes and 10 in stock, 4 sold, then sizes, then none and a count of 6.
      Future<void> plainProductThatGainedAndLostSizes() async {
        await UncheckedProductDao().insert(shoe.copyWith(stockQty: 10));
        await sell(shoe, saleId: 's1', qty: 4);
        await UncheckedProductDao()
            .saveWithVariants(shoe, isNew: false, variants: [v42.copyWith(stockQty: 6)]);
        await removeSizes(6);
      }

      setUp(() => refused = {shoe.id});

      for (final (name, sequence) in [
        ('a new product with sizes', newProductWithSizes),
        ('a plain product that gained and lost sizes', plainProductThatGainedAndLostSizes),
      ]) {
        test('cannot be fixed: $name', () async {
          await sequence();
          await upload();

          final card = (await cards()).single;
          expect(card.canFix, isFalse);
          expect(card.soldBeforeSizesRemoved, isTrue);
          await expectLater(draft(shoe.id), throwsA(isA<FixUnavailableException>()));
          final all = await (await database()).readTransaction(loadUnsentChanges);
          final description = describeChange(card.root, all, money: MoneyFormat.fallback, showCost: false);
          expect(description.details, ['Price INR 5.00', 'Low stock alert 3000000000']);
        });
      }

      test('is sent again in the original order, also after another refusal', () async {
        await newProductWithSizes();
        await upload();
        await sendAgain((await cards()).single);
        await upload();
        expect((await cards()).single.canFix, isFalse);
        refused = {};
        server.sent.clear();

        await sendAgain((await cards()).single);
        await upload();

        // The sale comes before the removal, so the count of 6 is what is left.
        final sent = [
          for (final s in server.sent)
            if (s.path == 'stock_movement')
              '${(s.body as Map)['reason']} ${(s.body as Map)['delta']}'
            else if (s.path != 'sale_item')
              '${s.method} ${s.path}'
        ];
        expect(sent.where((s) => s != 'PATCH product'), [
          'POST product',
          'POST product_variant',
          'initial 10',
          'POST rpc/record_sale',
          'DELETE product_variant',
          'conversion 6',
        ]);
      });

      test('can be fixed when the sale came after the sizes were removed', () async {
        await UncheckedProductDao().saveWithVariants(shoe, isNew: true, variants: [v42]);
        await removeSizes(6);
        await sell(shoe, saleId: 's1', qty: 4);
        await upload();
        expect((await cards()).single.canFix, isTrue);
        refused = {};
        server.sent.clear();
        final d = await draft(shoe.id);
        expect(d.product.stockQty, 6);

        await ProductDao().sendFixed(d.product.copyWith(lowStockThreshold: 3), d);
        await upload();

        expect(movements(), ['shoe initial 6']);
        expect(sales().single['sale']['id'], 's1');
      });

      test('is refused at send time if the sizes were removed while it was being fixed', () async {
        await UncheckedProductDao().saveWithVariants(shoe, isNew: true, variants: [v42]);
        await sell(shoe, saleId: 's1', variantId: v42.id);
        await upload();
        final d = await draft(shoe.id);
        await removeSizes(4);
        await upload();
        final held = (await cards()).single.changes.length;

        await expectLater(ProductDao().sendFixed(d.product.copyWith(lowStockThreshold: 3), d, variants: d.variants),
            throwsA(isA<FixUnavailableException>()));

        expect(await queueEmpty(), isTrue);
        expect((await cards()).single.changes, hasLength(held));
      });
    });

    test('writes nothing if the list changed since the draft was loaded', () async {
      await UncheckedProductDao().insert(big);
      await upload();
      final d = await draft(big.id);
      await UncheckedProductDao().update(big.copyWith(stockQty: 30), big.id);
      await upload();

      await expectLater(ProductDao().sendFixed(d.product.copyWith(lowStockThreshold: 3), d),
          throwsA(isA<RejectedChangeGoneException>()));

      expect(await queueEmpty(), isTrue);
      expect((await cards()).single.changes, hasLength(4));
    });

    test('still refuses a value the server cannot store', () async {
      await UncheckedProductDao().insert(big);
      await upload();
      final d = await draft(big.id);

      await expectLater(ProductDao().sendFixed(d.product, d), throwsA(isA<Exception>()));

      expect(await queueEmpty(), isTrue);
      expect(await cards(), hasLength(1));
    });
  });

  test('a sale of a rejected variant is sent, and the variant stock change waits', () async {
    const shoe = Product(id: 'shoe', profileId: 'profile-1', name: 'Shoe', priceMinor: 500);
    const v = ProductVariant(id: 'v42', productId: 'shoe', profileId: 'profile-1', size: '42', stockQty: 5);
    server.reply = (s) => s.path == 'product_variant' ? (code: '23514', status: 400) : null;
    await ProductDao().saveWithVariants(shoe, isNew: true, variants: [v]);
    await sell(shoe, saleId: 's1', variantId: v.id);

    await upload();

    expect(sales().single['sale']['id'], 's1');
    expect(server.to('stock_movement'), isEmpty);
    expect((await cards()).single.changes.map(describe),
        ['rejected PUT product_variant', 'waiting PUT stock_movement']);
  });

  group('what a refused edit is called', () {
    const shoe = Product(id: 'shoe', profileId: 'profile-1', name: 'Shoe', priceMinor: 500);
    const red = ProductVariant(
        id: 'v42', productId: 'shoe', profileId: 'profile-1', size: '42', color: 'Red', stockQty: 5);
    const plain = ProductVariant(id: 'v43', productId: 'shoe', profileId: 'profile-1', size: '43', stockQty: 2);

    Future<List<ChangeDescription>> refusedEdits(Future<void> Function() edit) async {
      await ProductDao().saveWithVariants(shoe, isNew: true, variants: [red, plain]);
      await upload();
      server.reply = (s) => s.method == 'PATCH' || s.method == 'DELETE' ? (code: '42501', status: 403) : null;
      await edit();
      await upload();
      final all = await (await database()).readTransaction(loadUnsentChanges);
      return [
        for (final c in all)
          if (c.main.table != 'stock_movement')
            describeChange(c, all, money: MoneyFormat.fallback, showCost: false)
      ];
    }

    List<String> variantTitles(List<ChangeDescription> list) =>
        [for (final d in list) if (d.title.contains('variant')) d.title];

    test('two removed variants are told apart by product, size and colour', () async {
      final list = await refusedEdits(
          () => ProductDao().saveWithVariants(shoe, isNew: false, variants: const []));

      expect(variantTitles(list),
          unorderedEquals(['Removal of variant: Shoe, 42 / Red', 'Removal of variant: Shoe, 43']));
    });

    test('an edited variant is named as it is after the edit', () async {
      final list = await refusedEdits(() => ProductDao()
          .saveWithVariants(shoe, isNew: false, variants: [red.copyWith(color: 'Blue'), plain]));

      expect(variantTitles(list), ['Change to variant: Shoe, 42 / Blue']);
    });

    test('a variant edited and then removed before uploading keeps its name', () async {
      final list = await refusedEdits(() async {
        await ProductDao().saveWithVariants(shoe, isNew: false, variants: [red.copyWith(color: 'Blue'), plain]);
        await ProductDao().saveWithVariants(shoe, isNew: false, variants: [plain]);
      });

      expect(variantTitles(list),
          ['Change to variant: Shoe, 42 / Blue', 'Removal of variant: Shoe, 42 / Blue']);
    });

    test('a changed and a removed picture say so', () async {
      final list = await refusedEdits(() async {
        await ProductDao().update(good.copyWith(imagePath: 'profile-1/good/a.jpg'), good.id);
        await ProductDao().update(good, good.id);
      });

      expect(list.map((d) => (d.title, d.details.join())), [
        ('Change to product: Laces', 'Picture changed'),
        ('Change to product: Laces', 'Picture removed'),
      ]);
    });

    group('after a second refusal', () {
      Future<List<String>> titles() async {
        final all = await (await database()).readTransaction(loadUnsentChanges);
        return [
          for (final c in all)
            if (c.main.table != 'stock_movement')
              describeChange(c, all, money: MoneyFormat.fallback, showCost: false).title
        ];
      }

      /// As after a sync: [tables] lose their rows and nothing new is queued.
      Future<void> removeRows(List<String> tables) async {
        final db = await database();
        for (final table in tables) {
          await db.execute('DELETE FROM $table');
        }
        await db.execute('DELETE FROM ps_crud');
      }

      Future<void> refusedAgain() async {
        for (final card in await cards()) {
          await sendAgain(card);
        }
        expect(await cards(), isEmpty);
        await upload();
      }

      test('removals of variants the server never had keep their names', () async {
        await ProductDao().saveWithVariants(shoe, isNew: true, variants: const []);
        await upload();
        server.reply = (s) => s.path == 'product_variant' ? (code: '42501', status: 403) : null;
        await ProductDao().saveWithVariants(shoe, isNew: false, variants: [red, plain]);
        await ProductDao().saveWithVariants(shoe, isNew: false, variants: const []);
        await upload();
        final before = await titles();
        expect(before, containsAll(['Removal of variant: Shoe, 42 / Red', 'Removal of variant: Shoe, 43']));

        await refusedAgain();

        expect(await titles(), unorderedEquals(before));
      });

      test('variants of a refused product keep their names once their rows are gone', () async {
        refused = {shoe.id};
        await ProductDao().saveWithVariants(shoe, isNew: true, variants: [red]);
        await upload();
        await ProductDao().saveWithVariants(shoe, isNew: false, variants: [red.copyWith(color: 'Blue')]);
        await upload();
        await removeRows(['product', 'product_variant']);
        final before = await titles();
        expect(before, [
          'New product: Shoe',
          'New variant: Shoe, 42 / Red',
          'Change to product: Shoe',
          'Change to variant: Shoe, 42 / Blue',
        ]);

        // The first round trip and a later one.
        for (var i = 0; i < 2; i++) {
          await refusedAgain();
          expect(await titles(), before);
        }
      });

      test('a product edit without its name keeps it once the row is gone', () async {
        server.reply = (s) => s.method == 'PATCH' ? (code: '42501', status: 403) : null;
        await ProductDao().update(good.copyWith(priceMinor: 200), good.id);
        await upload();
        await removeRows(['product']);

        await refusedAgain();

        expect(await titles(), ['Change to product: Laces']);
      });
    });

    test('a variant nothing is known about is just a variant', () async {
      final db = await database();
      await db.execute('INSERT INTO powersync_crud (op, id, type) VALUES (?, ?, ?)',
          ['DELETE', 'unknown', 'product_variant']);
      server.reply = (_) => (code: '42501', status: 403);

      await upload();

      final all = await db.readTransaction(loadUnsentChanges);
      expect(describeChange(all.single, all, money: MoneyFormat.fallback, showCost: false).title,
          'Removal of variant');
    });
  });

  test('a currency change queued by an older version is refused and listed, not retried', () async {
    // As the server refuses it: the currency is fixed once the shop exists.
    server.reply = (s) => s.path == 'rpc/update_profile' ? (code: '23514', status: 400) : null;
    // An older version saved the change without the check the app now makes.
    await BusinessProfileDao().update(profile.copyWith(currency: 'JPY', currencyDecimals: 0), profile.id);
    await upload();

    final sent = (server.to('rpc/update_profile').single.body as Map)['profile'] as Map;
    expect([sent['id'], sent['currency'], sent['currency_decimals']], [profile.id, 'JPY', 0]);
    expect(await queueEmpty(), isTrue);
    final card = (await cards()).single;
    expect(describe(card.root), 'rejected PATCH business_profile');
    expect(card.root.main.code, '23514');
    expect(card.dependents, isEmpty);
    final all = await (await database()).readTransaction(loadUnsentChanges);
    final description = describeChange(all.single, all, money: MoneyFormat.fallback, showCost: false);
    expect(description.title, 'Change to shop settings: Shop');
    expect(description.details, containsAll(['Currency: JPY', 'Currency decimals: 0']));

    // Later changes still upload.
    server.sent.clear();
    await ProductDao().update(good.copyWith(name: 'Laces 2'), good.id);
    await upload();
    expect(server.to('product').single.method, 'PATCH');
    expect((await cards()).single.id, card.id);
  });

  test('a rejected edit is sent again even when the row has left the device', () async {
    server.reply = (s) => s.method == 'PATCH' ? (code: '42501', status: 403) : null;
    await ProductDao().update(good.copyWith(name: 'Laces 2'), good.id);
    await upload();
    final card = (await cards()).single;
    expect(describe(card.root), 'rejected PATCH product');
    expect(card.root.main.label, 'Laces 2');
    expect(card.canFix, isFalse);
    final db = await database();
    await db.execute('DELETE FROM product');
    await db.execute('DELETE FROM ps_crud');
    server.reply = (_) => null;
    server.sent.clear();

    await sendAgain(card);
    await upload();

    expect(server.sent.single.method, 'PATCH');
    expect((server.sent.single.body as Map)['name'], 'Laces 2');
  });

  test('a rejected picture upload counts and can be sent again; a refused removal does not', () async {
    final db = await database();
    await db.execute("UPDATE product SET image_path = 'profile-1/good/a.jpg' WHERE id = 'good'");
    await upload();
    server.sent.clear();
    for (final (id, op, path) in [('e1', 'upload', 'profile-1/good/a.jpg'), ('e2', 'delete', 'profile-1/good/b.jpg')]) {
      await db.execute(
          'INSERT INTO upload_error (id, table_name, op, row_id, code, message) VALUES (?, ?, ?, ?, ?, ?)',
          [id, storageErrorTable, op, path, '413', 'too large']);
    }
    expect((await LocalOwner.unsentCounts(db)).rejected, 1);

    await sendAgain((await cards()).single);

    expect((await db.getAll('SELECT op, path FROM image_queue')).map((r) => (r['op'], r['path'])),
        [('upload', 'profile-1/good/a.jpg')]);
    await upload();
    expect(server.to('product').single.body, {'image_path': 'profile-1/good/a.jpg'});
    expect(await cards(), isEmpty);
  });

  test('records of an older version, without an order, still group under their product', () async {
    final db = await database();
    Future<void> legacy(String id, String table, String rowId, Map<String, Object?> data, String at) => db.execute(
        'INSERT INTO upload_error (id, table_name, op, row_id, data, code, created_at) '
        "VALUES (?, ?, 'PUT', ?, ?, '23503', ?)",
        [id, table, rowId, jsonEncode(data), at]);
    await legacy('e2', 'sale', 's1', {'total_minor': 500}, '2026-11-01T00:00:02.000Z');
    await legacy('e3', 'sale_item', 'i1', {'sale_id': 's1', 'product_id': 'big'}, '2026-11-01T00:00:02.000Z');
    await legacy('e1', 'product', 'big', {'name': 'Big'}, '2026-11-01T00:00:01.000Z');

    final card = (await cards()).single;

    expect(card.root.main.table, 'product');
    expect(card.dependents.single.items.single.rowId, 'i1');
  });
}
