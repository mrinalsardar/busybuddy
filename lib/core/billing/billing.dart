import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Google Play id of the one-time (lifetime) license: a non-consumable in-app
/// product. It must match the product created in Play Console and imported into
/// RevenueCat (see docs/licensing-setup.md). Its price comes from the store.
const lifetimeProductId = 'busybuddy_lifetime';

/// RevenueCat entitlement that the lifetime product unlocks.
const lifetimeEntitlementId = 'lifetime';

/// What the store says about the lifetime license of this Google account.
enum EntitlementState {
  /// Owned: the license may unlock this device.
  active,

  /// The store reports the entitlement and says it is no longer active, e.g.
  /// the purchase was refunded. The only state that takes a license away.
  inactive,

  /// The store answered and this account has no such entitlement: never
  /// bought, or the purchase now belongs to another app user. Does not take a
  /// license away (single device is honour system).
  notOwned,

  /// No answer: offline, the store failed, or billing is not available.
  unknown,
}

class Entitlement {
  const Entitlement(this.state, {this.purchaseToken});

  static const unknown = Entitlement(EntitlementState.unknown);

  final EntitlementState state;

  /// The store's id of the purchase, when known.
  final String? purchaseToken;
}

enum BillingOutcome {
  /// Bought or restored: the entitlement is active.
  success,

  /// Paid with a slow method (e.g. cash or some UPI flows): not yet complete.
  /// Unlocks nothing until the store confirms it (see
  /// [BillingRepository.entitlementChanges]).
  pending,

  /// The user closed the store's purchase sheet.
  cancelled,

  /// This Google account already owns the product.
  alreadyOwned,

  /// Restore found no purchase for this Google account.
  notOwned,

  /// The store could not be reached.
  networkError,

  /// Billing is not set up in this build, or Google Play cannot take payments
  /// on this phone (e.g. no Play Store, or not signed in to it).
  unavailable,

  /// Any other error.
  failed,
}

class BillingResult {
  const BillingResult(this.outcome, {this.purchaseToken});

  final BillingOutcome outcome;

  /// The store's id of the purchase, on [BillingOutcome.success].
  final String? purchaseToken;
}

/// The store calls of the one-time license. [RevenueCatBillingRepository] is
/// the real one; [UnavailableBillingRepository] stands in without a RevenueCat
/// key or off Android. Tests use a fake: no test calls the real store.
abstract class BillingRepository {
  /// Purchases can be made in this build on this platform.
  bool get available;

  /// The localized price of the lifetime license, e.g. "₹1,499.00"; null when
  /// the store does not return the product.
  Future<String?> lifetimePrice();

  /// Opens the store's purchase sheet for the lifetime license.
  Future<BillingResult> buyLifetime();

  /// Looks up the purchases of the Google account on this device.
  Future<BillingResult> restore();

  /// The entitlement as last known, from the store's cache when it is fresh
  /// enough or offline. Never throws: [Entitlement.unknown] when there is no
  /// answer.
  Future<Entitlement> checkEntitlement();

  /// The entitlement whenever the store reports a change, e.g. a pending
  /// purchase completed or a refund.
  Stream<Entitlement> get entitlementChanges;
}

class UnavailableBillingRepository implements BillingRepository {
  const UnavailableBillingRepository();

  @override
  bool get available => false;

  @override
  Future<String?> lifetimePrice() async => null;

  @override
  Future<BillingResult> buyLifetime() async => const BillingResult(BillingOutcome.unavailable);

  @override
  Future<BillingResult> restore() async => const BillingResult(BillingOutcome.unavailable);

  @override
  Future<Entitlement> checkEntitlement() async => Entitlement.unknown;

  @override
  Stream<Entitlement> get entitlementChanges => const Stream.empty();
}

/// Overridden in `main.dart` with RevenueCat when it is configured.
final billingRepositoryProvider = Provider<BillingRepository>((_) => const UnavailableBillingRepository());

/// The lifetime license's localized price, or null. Loaded again each time the
/// license screen opens.
final lifetimePriceProvider = FutureProvider.autoDispose<String?>((ref) async {
  final billing = ref.watch(billingRepositoryProvider);
  if (!billing.available) return null;
  try {
    return await billing.lifetimePrice();
  } catch (_) {
    return null;
  }
});
