import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:purchases_flutter/purchases_flutter.dart';

import 'billing.dart';

/// [BillingRepository] on RevenueCat, over Google Play Billing.
///
/// The one-time license has no BusyBuddy account: RevenueCat uses its
/// anonymous app user id, and the purchase belongs to the Google account on
/// the phone. `Purchases.logIn` is never called.
class RevenueCatBillingRepository implements BillingRepository {
  RevenueCatBillingRepository._();

  /// Configures RevenueCat with the public Android SDK key [apiKey]. Returns
  /// null if it cannot start: the app then runs without purchases.
  static Future<RevenueCatBillingRepository?> start(String apiKey) async {
    try {
      await Purchases.configure(PurchasesConfiguration(apiKey));
      return RevenueCatBillingRepository._();
    } catch (e) {
      debugPrint('Purchases not started: $e');
      return null;
    }
  }

  @override
  bool get available => true;

  @override
  Future<String?> lifetimePrice() async => (await _product())?.priceString;

  @override
  Future<BillingResult> buyLifetime() async {
    try {
      final product = await _product();
      if (product == null) return const BillingResult(BillingOutcome.failed);
      final result = await Purchases.purchase(PurchaseParams.storeProduct(product));
      final entitlement = _entitlement(result.customerInfo);
      if (entitlement.state != EntitlementState.active &&
          result.storeTransaction.productIdentifier != lifetimeProductId) {
        return const BillingResult(BillingOutcome.failed);
      }
      final token = result.storeTransaction.transactionIdentifier;
      return BillingResult(BillingOutcome.success,
          purchaseToken: token.isEmpty ? entitlement.purchaseToken : token);
    } on PlatformException catch (e) {
      return BillingResult(_outcome(e));
    } catch (e) {
      debugPrint('Purchase failed: $e');
      return const BillingResult(BillingOutcome.failed);
    }
  }

  @override
  Future<BillingResult> restore() async {
    try {
      final entitlement = _entitlement(await Purchases.restorePurchases());
      return entitlement.state == EntitlementState.active
          ? BillingResult(BillingOutcome.success, purchaseToken: entitlement.purchaseToken)
          : const BillingResult(BillingOutcome.notOwned);
    } on PlatformException catch (e) {
      return BillingResult(_outcome(e));
    } catch (e) {
      debugPrint('Restore failed: $e');
      return const BillingResult(BillingOutcome.failed);
    }
  }

  @override
  Future<Entitlement> checkEntitlement() async {
    try {
      // Served from RevenueCat's cache when it is recent; refreshed otherwise.
      return _entitlement(await Purchases.getCustomerInfo());
    } catch (e) {
      debugPrint('Entitlement check failed: $e');
      return Entitlement.unknown;
    }
  }

  @override
  Stream<Entitlement> get entitlementChanges {
    late final StreamController<Entitlement> controller;
    void listener(CustomerInfo info) => controller.add(_entitlement(info));
    controller = StreamController<Entitlement>(
      onListen: () => Purchases.addCustomerInfoUpdateListener(listener),
      onCancel: () => Purchases.removeCustomerInfoUpdateListener(listener),
    );
    return controller.stream;
  }

  /// The lifetime product from the current offering, or straight from the
  /// store when the offering does not list it.
  Future<StoreProduct?> _product() async {
    try {
      final offering = (await Purchases.getOfferings()).current;
      final package = offering?.lifetime ??
          offering?.availablePackages.where((p) => p.storeProduct.identifier == lifetimeProductId).firstOrNull;
      if (package != null) return package.storeProduct;
    } catch (e) {
      debugPrint('Offerings not loaded: $e');
    }
    final products =
        await Purchases.getProducts([lifetimeProductId], productCategory: ProductCategory.nonSubscription);
    return products.firstOrNull;
  }

  static Entitlement _entitlement(CustomerInfo info) {
    final entitlement = info.entitlements.all[lifetimeEntitlementId];
    if (entitlement == null) return const Entitlement(EntitlementState.notOwned);
    if (!entitlement.isActive) return const Entitlement(EntitlementState.inactive);
    final purchase = info.nonSubscriptionTransactions
        .where((t) => t.productIdentifier == entitlement.productIdentifier)
        .lastOrNull;
    final token = purchase?.transactionIdentifier;
    return Entitlement(EntitlementState.active, purchaseToken: token == null || token.isEmpty ? null : token);
  }

  static BillingOutcome _outcome(PlatformException e) => billingOutcomeOf(e);
}

/// What a RevenueCat error means for a purchase.
BillingOutcome billingOutcomeOf(PlatformException e) => switch (PurchasesErrorHelper.getErrorCode(e)) {
      PurchasesErrorCode.purchaseCancelledError => BillingOutcome.cancelled,
      PurchasesErrorCode.paymentPendingError => BillingOutcome.pending,
      PurchasesErrorCode.productAlreadyPurchasedError ||
      PurchasesErrorCode.receiptAlreadyInUseError => BillingOutcome.alreadyOwned,
      PurchasesErrorCode.networkError || PurchasesErrorCode.offlineConnectionError => BillingOutcome.networkError,
      // Google Play Billing is missing or signed out on this phone.
      PurchasesErrorCode.purchaseNotAllowedError => BillingOutcome.unavailable,
      _ => BillingOutcome.failed,
    };
