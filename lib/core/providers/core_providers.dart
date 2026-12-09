import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import '../auth/auth_repository.dart';
import '../db/database_helper.dart';
import '../db/local_owner.dart';
import '../db/sync_session.dart';
import '../dao/business_profile_dao.dart';
import '../dao/product_dao.dart';
import '../dao/product_variant_dao.dart';
import '../dao/sale_dao.dart';
import '../dao/sale_item_dao.dart';
import '../dao/customer_dao.dart';
import '../dao/expense_dao.dart';
import '../dao/supplier_dao.dart';
import '../dao/stock_movement_dao.dart';
import '../dao/backup_log_dao.dart';
import '../models/business_profile.dart';

// ── DAO providers (singletons) ─────────────────────────
final businessProfileDaoProvider = Provider((_) => BusinessProfileDao());
final productDaoProvider = Provider((_) => ProductDao());
final productVariantDaoProvider = Provider((_) => ProductVariantDao());
final saleDaoProvider = Provider((_) => SaleDao());
final saleItemDaoProvider = Provider((_) => SaleItemDao());
final customerDaoProvider = Provider((_) => CustomerDao());
final expenseDaoProvider = Provider((_) => ExpenseDao());
final supplierDaoProvider = Provider((_) => SupplierDao());
final stockMovementDaoProvider = Provider((_) => StockMovementDao());
final backupLogDaoProvider = Provider((_) => BackupLogDao());

// ── Auth ───────────────────────────────────────────────
/// The backend account calls. Overridden in main with the Supabase one when a
/// backend is configured; otherwise the app runs on the local database only.
final authRepositoryProvider = Provider<AuthRepository>((_) => const LocalAuthRepository());

/// Id of the signed-in user. Null when signed out, and always null without a
/// backend.
final authProvider = StateNotifierProvider<AuthNotifier, String?>(
  (ref) => AuthNotifier(ref.watch(authRepositoryProvider)),
);

class AuthNotifier extends StateNotifier<String?> {
  AuthNotifier(AuthRepository repo) : super(repo.userId) {
    _sub = repo.userChanges.listen((id) {
      if (id != state) state = id;
    });
  }

  late final StreamSubscription<String?> _sub;

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }
}

/// Set while a different account signed in over the previous account's
/// unsynced changes. The router holds the app on the conflict screen.
final ownerConflictProvider = StateNotifierProvider<OwnerConflictNotifier, OwnerConflict?>(
  (ref) => OwnerConflictNotifier(ref.watch(authRepositoryProvider)),
);

class OwnerConflictNotifier extends StateNotifier<OwnerConflict?> {
  OwnerConflictNotifier(AuthRepository repo) : super(repo.conflict) {
    _sub = repo.conflictChanges.listen((c) => state = c);
  }

  late final StreamSubscription<OwnerConflict?> _sub;

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }
}

/// A sign-in the user started on a device without an account: from
/// onboarding, to join a shop as staff or to use an existing account; or from
/// the license screen, to subscribe (the subscribe screen signs in itself).
enum AccountFlow { join, signIn, subscribe }

/// The account flow in progress, or null. While set, the router keeps a
/// signed-out device at /login (except [AccountFlow.subscribe], whose screen
/// signs in itself and stays open while the device becomes an account), and
/// after the first sync a [AccountFlow.join] leads to the invite code screen.
/// Ends on sign-out and once the device has a shop (not a subscribe flow);
/// the screens end it when the user goes back.
final accountFlowProvider = StateNotifierProvider<AccountFlowNotifier, AccountFlow?>((ref) {
  final notifier = AccountFlowNotifier();
  ref.listen<String?>(authProvider, (prev, next) {
    if (prev != null && next == null) notifier.end();
  });
  ref.listen<AsyncValue<BusinessProfile?>>(activeProfileProvider, (_, next) {
    // Subscribing is for a device with a shop; its screen ends that flow.
    if (next.value != null) notifier.endUnless(AccountFlow.subscribe);
  });
  return notifier;
});

class AccountFlowNotifier extends StateNotifier<AccountFlow?> {
  AccountFlowNotifier() : super(null);

  void start(AccountFlow flow) => state = flow;

  void end() => state = null;

  /// Ends the flow if it is [flow].
  void endIf(AccountFlow flow) {
    if (state == flow) state = null;
  }

  /// Ends the flow unless it is [flow].
  void endUnless(AccountFlow flow) {
    if (state != flow) state = null;
  }
}

/// What the app needs to know of the sync with the server.
class SyncState {
  const SyncState({this.lastSyncedAt});

  /// When a sync last completed; null if this device has never synced.
  final DateTime? lastSyncedAt;

  /// True once this device has downloaded its shop data at least once.
  bool get hasSynced => lastSyncedAt != null;
}

/// Emits again whenever a sync completes (or the local data is cleared).
final syncStateProvider = StreamProvider<SyncState>((ref) async* {
  final db = await DatabaseHelper().database;
  var last = db.currentStatus.lastSyncedAt;
  yield SyncState(lastSyncedAt: last);
  await for (final status in db.statusStream) {
    if (status.lastSyncedAt == last) continue;
    last = status.lastSyncedAt;
    yield SyncState(lastSyncedAt: last);
  }
});

/// How many changes wait in this device's upload queue (PowerSync's `ps_crud`):
/// each upload that completes lowers it. Shown while a shop moves to the
/// subscription, whose changes made on this device all upload then. Only
/// counts; never clears the queue.
final uploadQueueCountProvider = StreamProvider<int>((ref) async* {
  final db = await DatabaseHelper().database;
  yield* db
      .watch('SELECT COUNT(*) AS n FROM ps_crud', triggerOnTables: const {'ps_crud'})
      .map((rows) => rows.first['n'] as int);
});

/// The account that owns the data on this device, if any (see [LocalOwner]).
/// Refresh it to read it again.
final localOwnerProvider = FutureProvider<LocalOwner?>(
    (ref) async => LocalOwner.read(await DatabaseHelper().database));

// ── Active profile ─────────────────────────────────────
/// Holds the current BusinessProfile once loaded. Null means onboarding needed.
/// Rebuilt when the signed-in user changes, and re-read after each sync, since
/// a sync can bring the user's shop (first sign-in on a device, a join) or
/// change its settings.
final activeProfileProvider =
    StateNotifierProvider<ActiveProfileNotifier, AsyncValue<BusinessProfile?>>((ref) {
  final notifier = ActiveProfileNotifier(
    ref.read(businessProfileDaoProvider),
    userId: ref.watch(authProvider),
    onLost: (profile) => ref.read(lostShopProvider.notifier).state = profile,
  );
  ref.listen<AsyncValue<SyncState>>(syncStateProvider, (prev, next) {
    final at = next.value?.lastSyncedAt;
    if (at != null && at != prev?.value?.lastSyncedAt) notifier.reloadAfterSync();
  });
  // A sign-out deletes the shop after the user change rebuilt this provider:
  // read it again, or a device that is local after the sign-out would still
  // show the deleted shop.
  final cleared = DatabaseHelper().cleared.listen((_) => notifier.refresh());
  ref.onDispose(cleared.cancel);
  return notifier;
});

/// The shop that a sync took off this device during this run of the app,
/// because the signed-in user is no longer one of its members (the owner
/// removed them). The start screen says so. Reset when the user changes.
final lostShopProvider = StateProvider<BusinessProfile?>((ref) {
  ref.watch(authProvider);
  return null;
});

class ActiveProfileNotifier extends StateNotifier<AsyncValue<BusinessProfile?>> {
  final BusinessProfileDao _dao;
  final String? _userId;

  /// Called with the shop when a sync leaves the user without it.
  final void Function(BusinessProfile lost)? _onLost;

  ActiveProfileNotifier(this._dao, {String? userId, void Function(BusinessProfile lost)? onLost})
      : _userId = userId,
        _onLost = onLost,
        super(const AsyncValue.loading()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final profile = await _dao.getActiveProfile(userId: _userId);
      if (mounted) state = AsyncValue.data(profile);
    } catch (e, st) {
      if (mounted) state = AsyncValue.error(e, st);
    }
  }

  /// Re-reads the profile after a sync. While there is no profile, the state
  /// is loading until the read finishes, so the router does not send the user
  /// to onboarding in between. A profile that did not change keeps its state,
  /// so nothing downstream reloads.
  Future<void> reloadAfterSync() async {
    if (state.value == null) state = const AsyncValue.loading();
    try {
      final profile = await _dao.getActiveProfile(userId: _userId);
      if (!mounted) return;
      final current = state;
      if (current is AsyncData<BusinessProfile?> && current.value == profile) return;
      final lost = current.value;
      if (profile == null && lost != null) _onLost?.call(lost);
      state = AsyncValue.data(profile);
    } catch (e, st) {
      if (mounted) state = AsyncValue.error(e, st);
    }
  }

  Future<void> setProfile(BusinessProfile profile) async {
    await _dao.insert(profile);
    state = AsyncValue.data(profile);
  }

  /// Saves changed settings of the existing profile. Throws [StateError] if
  /// the currency or its decimals change: they are fixed once the shop is
  /// created, because amounts are stored in minor units, and another device's
  /// not yet uploaded amounts would change value (the server refuses it too).
  Future<void> updateProfile(BusinessProfile profile) async {
    final stored = await _dao.getById(profile.id);
    if (stored != null &&
        (stored.currency != profile.currency || stored.currencyDecimals != profile.currencyDecimals)) {
      throw StateError('Currency is fixed once the shop is created');
    }
    await _dao.update(profile, profile.id);
    state = AsyncValue.data(profile);
  }

  Future<void> refresh() async {
    state = const AsyncValue.loading();
    await _load();
  }
}

/// The active shop's id, for providers that query its rows: unlike watching
/// [activeProfileProvider], a changed setting does not reload them.
final activeProfileIdProvider =
    Provider<String?>((ref) => ref.watch(activeProfileProvider).value?.id);

// ── Role ───────────────────────────────────────────────
enum ShopRole { owner, staff }

/// The signed-in user's role in the active shop. A shop with no synced
/// membership row was created on this device, by its owner. Without a backend
/// the user owns the shop.
final shopRoleProvider = FutureProvider<ShopRole>((ref) async {
  final profile = ref.watch(activeProfileProvider).value;
  final userId = ref.watch(authProvider);
  // A sync can change memberships, e.g. a promotion.
  ref.watch(syncStateProvider.select((s) => s.value?.lastSyncedAt));
  if (profile == null || userId == null) return ShopRole.owner;
  final role = await ref.read(businessProfileDaoProvider).getMemberRole(profile.id, userId);
  return role == 'staff' ? ShopRole.staff : ShopRole.owner;
});

/// True once the role is known to be owner. Staff-restricted UI (shop
/// settings, cost prices) stays hidden until then.
final isOwnerProvider =
    Provider<bool>((ref) => ref.watch(shopRoleProvider).value == ShopRole.owner);
