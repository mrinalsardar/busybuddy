import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:purchases_flutter/purchases_flutter.dart';

import 'billing.dart';
import 'revenuecat_billing.dart';
import 'subscription.dart';

/// [SubscriptionStore] on RevenueCat, over Google Play Billing. Uses the
/// RevenueCat SDK that [RevenueCatBillingRepository.start] configured.
///
/// Unlike the one-time license, the subscription belongs to the BusyBuddy
/// account: [logIn] makes the Supabase user id RevenueCat's app user id before
/// any subscription call, so the webhook can attach it to the account's shop.
class RevenueCatSubscriptionStore implements SubscriptionStore {
  RevenueCatSubscriptionStore();

  /// The products of the last [tiers] call, to buy them by id.
  final _products = <String, StoreProduct>{};

  @override
  bool get available => true;

  @override
  Future<void> logIn(String userId) async {
    if (await Purchases.appUserID == userId) return;
    await Purchases.logIn(userId);
  }

  @override
  Future<List<StoreTier>> tiers() async {
    final products = await _loadProducts();
    _products
      ..clear()
      ..addEntries(products.map((p) => MapEntry(p.identifier, p)));
    return [for (final p in products) _tier(p)];
  }

  @override
  Future<StoreSubscription> current() async {
    final entitlement = (await Purchases.getCustomerInfo()).entitlements.all[shopEntitlementId];
    if (entitlement == null || !entitlement.isActive) return StoreSubscription.none;
    final plan = entitlement.productPlanIdentifier;
    return StoreSubscription(
      active: true,
      productId: plan == null ? entitlement.productIdentifier : '${entitlement.productIdentifier}:$plan',
      expiresAt: DateTime.tryParse(entitlement.expirationDate ?? '')?.toUtc(),
      willRenew: entitlement.willRenew,
    );
  }

  @override
  Future<BillingOutcome> purchase(String productId, {String? offerId, String? replacing, bool deferred = false}) async {
    try {
      if (!_products.containsKey(productId)) await tiers();
      final product = _products[productId];
      if (product == null) return BillingOutcome.failed;
      final change = replacing == null
          ? null
          : StoreProductChangeInfo(
              // Google names the subscription to replace without its base plan.
              replacing.split(':').first,
              replacementMode: deferred ? StoreReplacementMode.deferred : StoreReplacementMode.chargeProratedPrice,
            );
      final options = product.subscriptionOptions ?? const <SubscriptionOption>[];
      // Always an explicit option: the store's default could pick an offer
      // this owner is not meant to get.
      final option = options.where((o) => o.id == offerId).firstOrNull ??
          options.where((o) => o.isBasePlan).firstOrNull;
      final result = await Purchases.purchase(option != null
          ? PurchaseParams.subscriptionOption(option, productChangeInfo: change)
          : PurchaseParams.storeProduct(product, productChangeInfo: change));
      // A deferred change leaves the current tier active until the renewal.
      return result.customerInfo.entitlements.all[shopEntitlementId]?.isActive == true
          ? BillingOutcome.success
          : BillingOutcome.failed;
    } on PlatformException catch (e) {
      return billingOutcomeOf(e);
    } catch (e) {
      debugPrint('Subscription purchase failed: $e');
      return BillingOutcome.failed;
    }
  }

  /// The tiers' products: the packages of the offering [shopOfferingId] (or
  /// the current offering), or else straight from the store.
  Future<List<StoreProduct>> _loadProducts() async {
    try {
      final offerings = await Purchases.getOfferings();
      final offering = offerings.all[shopOfferingId] ?? offerings.current;
      final products = [
        for (final p in offering?.availablePackages ?? const <Package>[])
          if (tierStaffSeats(p.storeProduct.identifier) != null) p.storeProduct,
      ];
      if (products.isNotEmpty) return products;
    } catch (e) {
      debugPrint('Offerings not loaded: $e');
    }
    return Purchases.getProducts([shopSubscriptionId], productCategory: ProductCategory.subscription);
  }

  static StoreTier _tier(StoreProduct p) {
    final options = p.subscriptionOptions ?? const <SubscriptionOption>[];
    final base = options.where((o) => o.isBasePlan).firstOrNull;
    return StoreTier(
      productId: p.identifier,
      price: base?.fullPricePhase?.price.formatted ?? p.priceString,
      offers: [
        for (final o in options)
          if (!o.isBasePlan)
            if ((o.introPhase ?? o.freePhase) case final phase?)
              StoreOffer(
                id: o.id,
                tags: o.tags,
                price: phase.price.formatted,
                billingPeriod: phase.billingPeriod?.iso8601,
                cycles: phase.billingCycleCount,
              ),
      ],
    );
  }
}
