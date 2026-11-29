import 'dart:io';

import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/core/utils/money.dart';
import 'package:busybuddy/features/inventory/providers/inventory_providers.dart';
import 'package:busybuddy/features/sales/providers/sales_providers.dart';
import 'package:busybuddy/features/sales/screens/pos_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _shop = BusinessProfile(id: 'shop-1', name: 'Shop', type: BusinessType.general);

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>>
    implements ActiveProfileNotifier {
  _FakeProfile() : super(const AsyncValue.data(_shop));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Product _product(int i, int priceMinor) => Product(
    id: '$i',
    profileId: 'shop-1',
    name: '${String.fromCharCode(65 + i)}lmond biscuits family pack',
    priceMinor: priceMinor,
    stockQty: 5000);

String _money(int minor) => MoneyFormat.fallback.format(minor);

/// Like Android 14: small text doubles, large sizes barely grow.
class _NonLinearScaler extends TextScaler {
  const _NonLinearScaler();

  @override
  double scale(double fontSize) => fontSize <= 14
      ? fontSize * 2
      : (fontSize < 100 ? 28 + (fontSize - 14) * 72 / 86 : fontSize);

  @override
  double get textScaleFactor => 2;
}

/// A phone with a status bar and the shell's bottom navigation bar, so the POS
/// gets the height it has in the app.
Future<void> _pump(WidgetTester tester,
    {required Size size,
    required double textScale,
    required CartNotifier cart,
    required List<Product> products,
    TextScaler? scaler}) async {
  tester.view.physicalSize = size * 3;
  tester.view.devicePixelRatio = 3;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      activeProfileProvider.overrideWith((ref) => _FakeProfile()),
      cartProvider.overrideWith((ref) => cart),
      posProductListProvider.overrideWith((ref) async => products),
      shopStockProvider.overrideWith((ref) async => (
            products: <String, Product>{},
            variants: <String, ProductVariant>{},
          )),
      todayTotalProvider.overrideWith((ref) async => 999999900),
    ],
    child: MaterialApp(
      theme: AppTheme.lightTheme,
      builder: scaler == null
          ? null
          : (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: scaler),
              child: child!),
      home: Scaffold(
        body: const PosScreen(),
        bottomNavigationBar: BottomNavigationBar(items: const [
          BottomNavigationBarItem(icon: Icon(Icons.point_of_sale), label: 'Sell'),
          BottomNavigationBarItem(icon: Icon(Icons.inventory_2), label: 'Inventory'),
        ]),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

/// [finder]'s text is laid out whole: not ellipsized or wrapped mid-amount.
void _expectWholeLine(WidgetTester tester, Finder finder) {
  final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: finder, matching: find.byType(RichText)));
  expect(paragraph.didExceedMaxLines, isFalse);
  final needed = paragraph.getMaxIntrinsicWidth(double.infinity);
  expect(paragraph.size.width, greaterThanOrEqualTo(needed - 0.5));
}

void main() {
  setUpAll(() async {
    final inter = FontLoader('Inter');
    for (final weight in ['Regular', 'Medium', 'SemiBold', 'Bold', 'ExtraBold']) {
      final bytes = File('assets/fonts/Inter-$weight.ttf').readAsBytesSync();
      inter.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await inter.load();
  });

  const sizes = [Size(320, 640), Size(360, 740)];
  const scales = [1.0, 1.3, 2.0];
  // (lines, unit price in minor units); several lines add up past 9999999.
  const carts = [(1, 1000), (1, 999999900), (4, 1000), (4, 249999975)];

  for (final size in sizes) {
    for (final scale in scales) {
      for (final (lines, price) in carts) {
        testWidgets(
            '${size.width.toInt()}x${size.height.toInt()} at $scale, '
            '$lines x $price: the sale can be charged', (tester) async {
          final products = [for (var i = 0; i < lines; i++) _product(i, price)];
          final cart = CartNotifier();
          for (final p in products) {
            cart.addItem(p);
          }
          // No overflow: a layout error would fail the test here.
          await _pump(tester,
              size: size, textScale: scale, cart: cart, products: products);

          final screen = Offset.zero & size;
          final charge = find.widgetWithText(ElevatedButton, 'Charge');
          final chargeRect = tester.getRect(charge);
          expect(screen.contains(chargeRect.topLeft), isTrue, reason: '$chargeRect');
          expect(chargeRect.right, lessThanOrEqualTo(size.width - 16));
          expect(chargeRect.bottom,
              lessThanOrEqualTo(tester.getRect(find.byType(BottomNavigationBar)).top));
          expect(chargeRect.height, greaterThanOrEqualTo(48));
          expect(charge.hitTestable(), findsOneWidget);
          _expectWholeLine(tester, find.descendant(of: charge, matching: find.text('Charge')));
          final label = tester.getRect(find.text('Charge'));
          expect(chargeRect.contains(label.topLeft), isTrue);
          expect(chargeRect.contains(label.bottomRight), isTrue);

          // The total is the one 22pt amount: whole, on screen, not tiny.
          final total = find.byWidgetPredicate((w) =>
              w is Text && w.data == _money(cart.totalMinor) && w.style?.fontSize == 22);
          _expectWholeLine(tester, total);
          final totalRect = tester.getRect(total);
          expect(totalRect.left, greaterThanOrEqualTo(16));
          expect(totalRect.right, lessThanOrEqualTo(size.width - 16 + 0.5));
          expect(totalRect.height, greaterThanOrEqualTo(22));

          // Clear is a separate target, and never right of or over Charge.
          final clear = tester.getRect(find.byIcon(Icons.delete_sweep_outlined));
          final clearButton = tester.getRect(
              find.ancestor(
                  of: find.byIcon(Icons.delete_sweep_outlined),
                  matching: find.byType(IconButton)));
          expect(clearButton.overlaps(chargeRect), isFalse);
          expect(clear.center.dx, lessThan(chargeRect.left));
          expect(chargeRect.left - clearButton.right, greaterThanOrEqualTo(8));
          expect(chargeRect.right, size.width - 16);

          // The first cart line shows enough of its name to tell it apart.
          final name = find.byWidgetPredicate((w) =>
              w is Text && w.data == products.first.name && w.style?.fontSize == 13);
          expect(tester.getRect(name).width, greaterThanOrEqualTo(120));

          await tester.tap(find.byIcon(Icons.add).first);
          await tester.pumpAndSettle();
          expect(cart.itemCount, lines + 1);
        });
      }

      testWidgets(
          '${size.width.toInt()}x${size.height.toInt()} at $scale: '
          'product tiles fit their content', (tester) async {
        final products = [
          _product(0, 999999900),
          _product(1, 1000),
          _product(2, 249999975),
        ];
        await _pump(tester,
            size: size, textScale: scale, cart: CartNotifier(), products: products);
        for (final p in products) {
          final tile = find.ancestor(of: find.text(p.name), matching: find.byType(InkWell));
          final tileRect = tester.getRect(tile);
          final price = find.descendant(of: tile, matching: find.text(_money(p.priceMinor)));
          _expectWholeLine(tester, price);
          expect(tileRect.contains(tester.getRect(price).topLeft), isTrue);
          expect(tester.getRect(price).right, lessThanOrEqualTo(tileRect.right));
          expect(tester.getRect(price).bottom, lessThanOrEqualTo(tileRect.bottom));
        }
      });
    }
  }

  testWidgets('non-linear large text widens the tiles and cart names',
      (tester) async {
    final products = [for (var i = 0; i < 3; i++) _product(i, 249999975)];
    final cart = CartNotifier()..addItem(products.first);
    await _pump(tester,
        size: const Size(320, 640),
        textScale: 1.0,
        scaler: const _NonLinearScaler(),
        cart: cart,
        products: products);

    final tile = tester.getRect(
        find
            .ancestor(
                of: find.byIcon(Icons.shopping_bag_outlined),
                matching: find.byType(InkWell))
            .first);
    expect(tile.width, closeTo((320 - 24 - 10) / 2, 0.01));
    final name = tester.getRect(
        find.byWidgetPredicate((w) =>
            w is Text && w.data == products.first.name && w.style?.fontSize == 13));
    expect(name.width, greaterThanOrEqualTo(240));
  });

  testWidgets('a wide screen keeps the one-row layouts and tile shape', (tester) async {
    final products = [_product(0, 1000)];
    final cart = CartNotifier()..addItem(products.first);
    await _pump(tester,
        size: const Size(411, 891), textScale: 1.0, cart: cart, products: products);

    final charge = tester.getRect(find.widgetWithText(ElevatedButton, 'Charge'));
    expect(charge.height, 48);
    final count = tester.getRect(find.text('1 item'));
    expect(count.top, lessThan(charge.bottom));
    expect(count.bottom, greaterThan(charge.top - 12));
    final plus = tester.getRect(find.byIcon(Icons.add));
    final name = tester.getRect(
        find.byWidgetPredicate((w) =>
            w is Text && w.data == products.first.name && w.style?.fontSize == 13));
    expect(plus.top, lessThan(name.bottom + 12));
    expect(plus.left, greaterThan(name.right));
    final tile = tester.getRect(
        find.ancestor(
            of: find.byIcon(Icons.shopping_bag_outlined),
            matching: find.byType(InkWell)));
    expect(tile.width, closeTo((411 - 24 - 20) / 3, 0.01));
    expect(tile.height, closeTo(tile.width / 0.78, 0.01));
  });
}
