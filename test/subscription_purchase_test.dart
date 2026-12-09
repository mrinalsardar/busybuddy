import 'package:busybuddy/core/billing/billing.dart';
import 'package:busybuddy/core/billing/subscription.dart';
import 'package:flutter_test/flutter_test.dart';

/// A purchase made through [FakeSubscriptionStore.purchase].
typedef StorePurchase = ({String productId, String? offerId, String? replacing, bool deferred});

/// Stands in for RevenueCat: no test calls the real store.
class FakeSubscriptionStore implements SubscriptionStore {
  FakeSubscriptionStore({
    this.available = true,
    List<StoreTier>? tiers,
    this.subscription = StoreSubscription.none,
    this.outcome = BillingOutcome.success,
  }) : storeTiers = tiers ?? defaultTiers;

  static const defaultTiers = [
    StoreTier(productId: 'busybuddy_shop:team-5', price: '₹499.00', offers: [
      StoreOffer(
          id: 'team-5:lifetime-owner', tags: ['lifetime-owner', 'rc-ignore-offer'], price: '₹249.00',
          billingPeriod: 'P1M', cycles: 3),
      StoreOffer(id: 'team-5:intro', tags: ['intro'], price: '₹1.00', billingPeriod: 'P1M', cycles: 1),
    ]),
    StoreTier(productId: 'busybuddy_shop:team-2', price: '₹299.00', offers: [
      StoreOffer(id: 'team-2:lifetime-owner', tags: ['lifetime-owner'], price: '₹149.00', billingPeriod: 'P1M', cycles: 3),
    ]),
    StoreTier(productId: 'busybuddy_shop:team-20', price: '₹1,499.00'),
    StoreTier(productId: 'busybuddy_shop:team-10', price: '₹899.00'),
    // Not a tier: left out.
    StoreTier(productId: 'busybuddy_lifetime', price: '₹999.00'),
  ];

  @override
  final bool available;
  List<StoreTier> storeTiers;
  StoreSubscription subscription;
  BillingOutcome outcome;

  /// Thrown by [tiers] and [current], e.g. offline.
  Object? failure;
  final loggedIn = <String>[];
  final purchases = <StorePurchase>[];

  /// Every call in order, to check that logIn comes first.
  final calls = <String>[];

  @override
  Future<void> logIn(String userId) async {
    calls.add('logIn');
    loggedIn.add(userId);
  }

  @override
  Future<List<StoreTier>> tiers() async {
    calls.add('tiers');
    if (failure case final f?) throw f;
    return storeTiers;
  }

  @override
  Future<StoreSubscription> current() async {
    calls.add('current');
    if (failure case final f?) throw f;
    return subscription;
  }

  @override
  Future<BillingOutcome> purchase(String productId, {String? offerId, String? replacing, bool deferred = false}) async {
    calls.add('purchase');
    purchases.add((productId: productId, offerId: offerId, replacing: replacing, deferred: deferred));
    return outcome;
  }
}

void main() {
  late FakeSubscriptionStore store;
  late SubscriptionRepository repo;
  const user = 'aaaaaaaa-0000-0000-0000-000000000001';

  setUp(() {
    store = FakeSubscriptionStore();
    repo = SubscriptionRepository(store);
  });

  SubscriptionTier tier(List<SubscriptionTier> tiers, int seats) => tiers.firstWhere((t) => t.staffSeats == seats);

  test('tier product ids map to staff seats like the server', () {
    expect(tierStaffSeats('busybuddy_shop:team-2'), 2);
    expect(tierStaffSeats('busybuddy_shop:team-5'), 5);
    expect(tierStaffSeats('busybuddy_shop:team-10'), 10);
    expect(tierStaffSeats('team-20'), 20);
    expect(tierStaffSeats('busybuddy_lifetime'), isNull);
    expect(tierStaffSeats('other:team-5'), isNull);
    expect(tierStaffSeats(null), isNull);
  });

  group('tiers', () {
    test('come from the store, by seats, with its prices; other products are left out', () async {
      final tiers = await repo.tiers(lifetimeOwner: false);
      expect(tiers.map((t) => t.staffSeats), [2, 5, 10, 20]);
      expect(tiers.map((t) => t.price), ['₹299.00', '₹499.00', '₹899.00', '₹1,499.00']);
      expect(tiers.every((t) => t.offer == null), isTrue, reason: 'only lifetime owners get an offer');
    });

    test("a lifetime license owner gets the store's offer tagged for them, where there is one", () async {
      final tiers = await repo.tiers(lifetimeOwner: true);
      expect(tier(tiers, 2).offer?.id, 'team-2:lifetime-owner');
      expect(tier(tiers, 5).offer?.id, 'team-5:lifetime-owner', reason: 'not the intro offer for everyone');
      expect(tier(tiers, 5).offer?.price, '₹249.00');
      expect(tier(tiers, 10).offer, isNull, reason: 'no offer in the store for this tier');
    });

    test('the store failing is an error for the screen to show', () async {
      store.failure = Exception('offline');
      expect(repo.tiers(lifetimeOwner: false), throwsException);
    });
  });

  group('buying', () {
    test('a new subscription logs in to RevenueCat as the account first', () async {
      final tiers = await repo.tiers(lifetimeOwner: false);
      store.calls.clear();
      final result = await repo.buy(user, tier(tiers, 2));
      expect(result.outcome, BillingOutcome.success);
      expect(result.change, SubscriptionChange.none);
      expect(store.calls, ['logIn', 'current', 'purchase']);
      expect(store.loggedIn, [user]);
      expect(store.purchases.single,
          (productId: 'busybuddy_shop:team-2', offerId: null, replacing: null, deferred: false));
    });

    test('a lifetime license owner buys with their offer', () async {
      final tiers = await repo.tiers(lifetimeOwner: true);
      await repo.buy(user, tier(tiers, 5));
      expect(store.purchases.single.offerId, 'team-5:lifetime-owner');
    });

    test('more seats: an upgrade replacing the current tier at once', () async {
      store.subscription = StoreSubscription(
          active: true, productId: 'busybuddy_shop:team-2', expiresAt: DateTime.utc(2027, 1, 9), willRenew: true);
      final tiers = await repo.tiers(lifetimeOwner: true);
      final result = await repo.buy(user, tier(tiers, 10));
      expect(result.change, SubscriptionChange.upgrade);
      expect(result.effectiveAt, isNull);
      expect(store.purchases.single,
          (productId: 'busybuddy_shop:team-10', offerId: null, replacing: 'busybuddy_shop:team-2', deferred: false),
          reason: 'no new-subscriber offer on a change');
    });

    test('fewer seats: a downgrade deferred to the next renewal', () async {
      final renewal = DateTime.utc(2027, 1, 9);
      store.subscription =
          StoreSubscription(active: true, productId: 'busybuddy_shop:team-10', expiresAt: renewal, willRenew: true);
      final tiers = await repo.tiers(lifetimeOwner: false);
      final result = await repo.buy(user, tier(tiers, 5));
      expect(result.outcome, BillingOutcome.success);
      expect(result.change, SubscriptionChange.downgrade);
      expect(result.effectiveAt, renewal);
      expect(store.purchases.single,
          (productId: 'busybuddy_shop:team-5', offerId: null, replacing: 'busybuddy_shop:team-10', deferred: true));
    });

    test('the tier already billed buys nothing', () async {
      store.subscription = const StoreSubscription(active: true, productId: 'busybuddy_shop:team-5');
      final tiers = await repo.tiers(lifetimeOwner: false);
      final result = await repo.buy(user, tier(tiers, 5));
      expect(result.outcome, BillingOutcome.success);
      expect(store.purchases, isEmpty);
    });

    test("the store's answer is passed on: cancelled, pending, failed", () async {
      final tiers = await repo.tiers(lifetimeOwner: false);
      for (final outcome in [BillingOutcome.cancelled, BillingOutcome.pending, BillingOutcome.failed]) {
        store.outcome = outcome;
        expect((await repo.buy(user, tier(tiers, 2))).outcome, outcome);
      }
    });

    test('no answer from the store about the current subscription: nothing is bought', () async {
      final tiers = await repo.tiers(lifetimeOwner: false);
      store.failure = Exception('offline');
      expect((await repo.buy(user, tier(tiers, 2))).outcome, BillingOutcome.networkError);
      expect(store.purchases, isEmpty);
    });

    test('without RevenueCat nothing can be bought', () async {
      const unavailable = SubscriptionRepository(UnavailableSubscriptionStore());
      expect(unavailable.available, isFalse);
      expect(await unavailable.tiers(lifetimeOwner: true), isEmpty);
    });
  });
}
