import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'billing.dart';

/// Google Play subscription of the monthly shop license (License B). Each tier
/// is one monthly base plan of it, `team-<staff seats>`: owner + 2, 5, 10, 20.
/// RevenueCat names a tier `busybuddy_shop:team-5`. They must match Play
/// Console, RevenueCat and the server's mapping (docs/subscription-setup.md,
/// private.tier_staff_seats). Prices come from the store, never from here.
const shopSubscriptionId = 'busybuddy_shop';

/// RevenueCat entitlement that every tier unlocks. The server's webhook maps
/// its events to the shop's subscription.
const shopEntitlementId = 'shop';

/// RevenueCat offering that lists the tiers, one package each. The current
/// offering is used when there is no offering with this id.
const shopOfferingId = 'shop';

/// Tag of the Play offer on each tier's base plan for owners who bought the
/// one-time license (decision D1). Its price and length are set in Play
/// Console; the app only picks the offer for such owners.
const lifetimeOwnerOfferTag = 'lifetime-owner';

/// The staff seats of a tier's product id (`busybuddy_shop:team-5`, or the base
/// plan `team-5` alone), or null for any other product. Same rule as the
/// server's private.tier_staff_seats.
int? tierStaffSeats(String? productId) {
  if (productId == null) return null;
  final match = RegExp(r'^(?:busybuddy_shop:)?team-([0-9]{1,3})$').firstMatch(productId);
  return match == null ? null : int.parse(match.group(1)!);
}

/// A Play offer on a tier: a discounted first phase, then the base plan.
class StoreOffer {
  const StoreOffer({required this.id, this.tags = const [], required this.price, this.billingPeriod, this.cycles});

  /// The store's id of the option, to buy it.
  final String id;
  final List<String> tags;

  /// The discounted phase's price, formatted by the store.
  final String price;

  /// ISO 8601 length of one billing period of the discounted phase, e.g. P1M.
  final String? billingPeriod;

  /// How many periods the discounted phase lasts.
  final int? cycles;
}

/// One tier as the store sells it.
class StoreTier {
  const StoreTier({required this.productId, required this.price, this.offers = const []});

  /// `busybuddy_shop:team-<seats>`.
  final String productId;

  /// Monthly price, formatted by the store in the buyer's currency.
  final String price;
  final List<StoreOffer> offers;
}

/// What the store says about this account's shop subscription.
class StoreSubscription {
  const StoreSubscription({this.active = false, this.productId, this.expiresAt, this.willRenew = false});

  static const none = StoreSubscription();

  final bool active;

  /// The tier billed now, `busybuddy_shop:team-<seats>`.
  final String? productId;

  /// End of the period paid for: the next renewal.
  final DateTime? expiresAt;
  final bool willRenew;
}

/// The RevenueCat calls of the subscription. [RevenueCatSubscriptionStore] is
/// the real one; tests use a fake: no test calls the real store.
abstract class SubscriptionStore {
  /// Subscriptions can be bought in this build on this platform.
  bool get available;

  /// Makes [userId] (the Supabase user id) RevenueCat's app user, so the
  /// purchase belongs to the account and the server's webhook can find it.
  Future<void> logIn(String userId);

  /// The tiers the store sells now. Throws when the store cannot be reached.
  Future<List<StoreTier>> tiers();

  /// The account's shop subscription. Throws when the store cannot be reached.
  Future<StoreSubscription> current();

  /// Opens the store's purchase sheet for [productId], with the offer
  /// [offerId] when given. With [replacing] (the current tier), changes the
  /// subscription: at once, charging the prorated difference, or at the next
  /// renewal when [deferred].
  Future<BillingOutcome> purchase(String productId, {String? offerId, String? replacing, bool deferred = false});
}

class UnavailableSubscriptionStore implements SubscriptionStore {
  const UnavailableSubscriptionStore();

  @override
  bool get available => false;
  @override
  Future<void> logIn(String userId) async {}
  @override
  Future<List<StoreTier>> tiers() async => const [];
  @override
  Future<StoreSubscription> current() async => StoreSubscription.none;
  @override
  Future<BillingOutcome> purchase(String productId, {String? offerId, String? replacing, bool deferred = false}) async =>
      BillingOutcome.unavailable;
}

/// A tier as the app offers it.
class SubscriptionTier {
  const SubscriptionTier({required this.productId, required this.staffSeats, required this.price, this.offer});

  final String productId;

  /// Staff the tier includes, besides the owner.
  final int staffSeats;

  /// Monthly price from the store.
  final String price;

  /// The one-time license owners' offer, when this owner gets it and the
  /// store has one.
  final StoreOffer? offer;
}

/// How a purchase changes an existing subscription.
enum SubscriptionChange {
  /// No subscription before: a new one.
  none,

  /// More seats: at once.
  upgrade,

  /// Fewer seats: from the next renewal.
  downgrade,
}

class SubscriptionPurchase {
  const SubscriptionPurchase(this.outcome, {this.change = SubscriptionChange.none, this.effectiveAt});

  final BillingOutcome outcome;
  final SubscriptionChange change;

  /// When a downgrade takes effect (the next renewal), when known.
  final DateTime? effectiveAt;
}

/// The subscription purchase rules on top of a [SubscriptionStore]: which
/// tiers and offer to show, and how a change of tier is bought.
class SubscriptionRepository {
  const SubscriptionRepository(this.store);

  final SubscriptionStore store;

  bool get available => store.available;

  /// The tiers by seats, fewest first. A [lifetimeOwner] (bought the one-time
  /// license) gets the offer tagged [lifetimeOwnerOfferTag] where the store
  /// has one. Products that are no tier are left out.
  Future<List<SubscriptionTier>> tiers({required bool lifetimeOwner}) async {
    final tiers = <SubscriptionTier>[];
    for (final t in await store.tiers()) {
      final seats = tierStaffSeats(t.productId);
      if (seats == null) continue;
      tiers.add(SubscriptionTier(
        productId: t.productId,
        staffSeats: seats,
        price: t.price,
        offer: lifetimeOwner ? t.offers.where((o) => o.tags.contains(lifetimeOwnerOfferTag)).firstOrNull : null,
      ));
    }
    tiers.sort((a, b) => a.staffSeats.compareTo(b.staffSeats));
    return tiers;
  }

  /// The account's subscription, after making [userId] RevenueCat's user.
  Future<StoreSubscription> current(String userId) async {
    await store.logIn(userId);
    return store.current();
  }

  /// Buys [tier] for the account [userId]. Without a subscription, a new one,
  /// with the tier's [SubscriptionTier.offer] if any. With one, a change: an
  /// upgrade at once (prorated), a downgrade at the next renewal. Buying the
  /// tier already billed buys nothing and succeeds.
  Future<SubscriptionPurchase> buy(String userId, SubscriptionTier tier) async {
    final StoreSubscription current;
    try {
      await store.logIn(userId);
      current = await store.current();
    } catch (_) {
      return const SubscriptionPurchase(BillingOutcome.networkError);
    }
    if (!current.active) {
      final outcome = await store.purchase(tier.productId, offerId: tier.offer?.id);
      return SubscriptionPurchase(outcome);
    }
    if (current.productId == tier.productId) return const SubscriptionPurchase(BillingOutcome.success);
    final currentSeats = tierStaffSeats(current.productId) ?? 0;
    final change = tier.staffSeats > currentSeats ? SubscriptionChange.upgrade : SubscriptionChange.downgrade;
    final outcome = await store.purchase(tier.productId,
        replacing: current.productId, deferred: change == SubscriptionChange.downgrade);
    return SubscriptionPurchase(outcome,
        change: change, effectiveAt: change == SubscriptionChange.downgrade ? current.expiresAt : null);
  }
}

/// Overridden in `main.dart` with RevenueCat when it is configured.
final subscriptionStoreProvider = Provider<SubscriptionStore>((_) => const UnavailableSubscriptionStore());

final subscriptionRepositoryProvider =
    Provider<SubscriptionRepository>((ref) => SubscriptionRepository(ref.watch(subscriptionStoreProvider)));
