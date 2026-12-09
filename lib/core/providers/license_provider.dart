import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show appFlavor;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../billing/billing.dart';
import '../db/database_helper.dart';
import '../db/license_state.dart';
import '../db/write_guard.dart';
import '../models/models.dart';
import 'core_providers.dart';

/// What the app knows of this device's license at one moment. [canWrite]
/// decides read-only mode (see [canWriteProvider]).
class LicenseStatus {
  const LicenseStatus(
      {required this.kind, required this.trialEndsAt, required this.now, this.signedIn = false, this.lapsedAt});

  final LicenseKind kind;

  /// A backend account is signed in on this device.
  final bool signedIn;

  /// First launch + 15 days. Only meaningful while [kind] is trial.
  final DateTime trialEndsAt;

  /// The time the trial is judged by (see [LicenseState.effectiveNow]).
  final DateTime now;

  /// When the server first refused this device's shop for its subscription
  /// (see [LicenseState.lapsedAt]); null while it is in force.
  final DateTime? lapsedAt;

  /// The shop's subscription is not in force: the server refuses its sync and
  /// changes, which wait on the device. Local data is kept.
  bool get subscriptionLapsed => lapsedAt != null;

  /// Until when a lapsed device may still record: the owner's device for
  /// [subscriptionGracePeriod], a staff device not at all. Null when not lapsed.
  DateTime? get lapseGraceEndsAt =>
      kind == LicenseKind.staff ? lapsedAt : lapsedAt?.add(subscriptionGracePeriod);

  /// Lapsed and past [lapseGraceEndsAt]: read-only.
  bool get lapseReadOnly {
    final end = lapseGraceEndsAt;
    return end != null && !now.isBefore(end);
  }

  bool get isTrial => kind == LicenseKind.trial;

  /// Whole days left of the trial, counted up (a day started counts as one):
  /// 15 at the first launch, 0 once it has ended. 0 for any other kind.
  int get trialDaysLeft {
    if (!isTrial || trialExpired) return 0;
    final left = trialEndsAt.difference(now);
    return (left.inMilliseconds / Duration.millisecondsPerDay).ceil();
  }

  /// The trial has ended, at the exact moment [trialEndsAt] is reached.
  /// False for any other kind.
  bool get trialExpired => isTrial && !now.isBefore(trialEndsAt);

  /// Owns a license, or belongs to a shop that has one (staff).
  bool get isLicensed =>
      kind == LicenseKind.oneTime || kind == LicenseKind.subscription || kind == LicenseKind.staff;

  /// May use the app fully: licensed, or in a running trial. A device of kind
  /// none has no access of its own; a later phase decides what that means.
  bool get hasAccess => isLicensed || (isTrial && !trialExpired);

  /// Signed in to a backend account with no license row of its own (an install
  /// from before licensing, or a new account). The server decides its shop's
  /// entitlement (see [subscriptionLapsed]); until it refuses, such a device is
  /// not read-only, since a backend build always needs sign-in and has no trial.
  bool get signedInPendingEntitlement => kind == LicenseKind.none && signedIn;

  /// May record sales and change shop data. Otherwise the app is read-only:
  /// everything can be viewed, nothing written. Read-only: an ended trial,
  /// kind none on a device with no account, and a lapsed subscription past
  /// its grace period (at once on a staff device, see [lapseReadOnly]).
  bool get canWrite => (hasAccess || signedInPendingEntitlement) && !lapseReadOnly;
}

/// Account mode: the device's shop lives in a backend account and syncs, and
/// the app needs a signed-in user (signed out, it waits at /login). Otherwise
/// the device is local only: no sign-in, no sync.
///
/// Never without a [backend]. With one: a device [signedIn] (a session exists,
/// including one held by an owner conflict), or one whose license [kind] is an
/// account kind (see [LicenseKind.isAccount]) even while signed out, e.g. after
/// a forced sign-out that kept its data. A trial or one-time device, and a
/// fresh install ([kind] null), are local.
bool isAccountMode({required bool backend, required bool signedIn, required LicenseKind? kind}) =>
    backend && (signedIn || (kind?.isAccount ?? false));

/// Whether a device of license [kind] may buy or restore the one-time license:
/// a local device in its trial (running or ended), or of kind none with no
/// account signed in. Never staff, a subscription, a signed-in account, or a
/// device that already has it.
bool mayBuyOneTime(LicenseKind kind, bool signedIn) =>
    !signedIn && (kind == LicenseKind.trial || kind == LicenseKind.none);

/// [isAccountMode] for this device now; null while the license is loading and
/// no session decides it. A license that cannot be read counts as a fresh
/// install.
final accountModeProvider = Provider<bool?>((ref) {
  final backend = ref.watch(authRepositoryProvider).enabled;
  final signedIn = ref.watch(authProvider) != null || ref.watch(ownerConflictProvider) != null;
  if (!backend || signedIn) return isAccountMode(backend: backend, signedIn: signedIn, kind: null);
  final license = ref.watch(licenseProvider);
  if (license.isLoading && !license.hasValue) return null;
  return isAccountMode(backend: backend, signedIn: false, kind: license.value?.kind);
});

/// Test aid for debug and dev builds: sets the kind or moves the trial clock
/// without touching the stored row. See [debugLicenseOverrideAllowed].
class LicenseDebugOverride {
  const LicenseDebugOverride({this.kind, this.shift = Duration.zero});

  /// Replaces the stored kind.
  final LicenseKind? kind;

  /// Added to the clock after the rollback guard: a positive shift ages the
  /// trial, a negative one rejuvenates it.
  final Duration shift;

  bool get isActive => kind != null || shift != Duration.zero;
}

/// Overrides work only in debug builds of the `dev` and `qa` flavors: never in
/// a release build, never in `prd`.
bool debugLicenseOverrideAllowed({bool? debugMode, String? flavor}) =>
    (debugMode ?? kDebugMode) && (flavor ?? appFlavor) != 'prd';

// Starting values for a run, e.g. `--dart-define=LICENSE_KIND=one_time` or
// `--dart-define=LICENSE_TRIAL_SHIFT_DAYS=14`. Ignored where overrides are not allowed.
const _defineKind = String.fromEnvironment('LICENSE_KIND');
const _defineShiftDays = int.fromEnvironment('LICENSE_TRIAL_SHIFT_DAYS');

/// Set it from debug code to change [licenseProvider]'s result.
final licenseDebugOverrideProvider = StateProvider<LicenseDebugOverride>((_) {
  if (!debugLicenseOverrideAllowed()) return const LicenseDebugOverride();
  return LicenseDebugOverride(
    kind: _defineKind.isEmpty ? null : LicenseKind.values.where((k) => k.dbName == _defineKind).firstOrNull,
    shift: Duration(days: _defineShiftDays),
  );
});

/// The device's license, loaded at startup (which also starts the trial on a
/// first launch) and re-read whenever its row changes, e.g. cleared on sign-out.
/// Becomes staff once the signed-in user is known to be staff of the shop, and
/// is cleared like on sign-out when the user is removed from the shop.
final licenseProvider = StateNotifierProvider<LicenseNotifier, AsyncValue<LicenseStatus>>((ref) {
  final auth = ref.watch(authRepositoryProvider);
  final notifier = LicenseNotifier(signedIn: () => auth.userId != null || auth.conflict != null);
  ref.listen<LicenseDebugOverride>(licenseDebugOverrideProvider, (_, next) => notifier.setOverride(next),
      fireImmediately: true);
  ref.listen<AsyncValue<ShopRole>>(shopRoleProvider, (_, next) {
    if (next case AsyncData(value: ShopRole.staff)) notifier.markStaff();
  }, fireImmediately: true);
  ref.listen<BusinessProfile?>(lostShopProvider, (_, next) {
    if (next != null) notifier.clear();
  });
  ref.listen(authProvider, (_, _) => notifier.refresh());
  ref.listen(ownerConflictProvider, (_, _) => notifier.refresh());
  // Re-checks the one-time license with the store at startup (from its cache,
  // so it works offline) and follows the changes it reports: a pending
  // purchase that completes, or a refund.
  final billing = ref.watch(billingRepositoryProvider);
  if (billing.available) {
    billing.checkEntitlement().then((e) {
      if (notifier.mounted) notifier.applyEntitlement(e);
    }, onError: (Object _) {});
    final changes = billing.entitlementChanges.listen((e) {
      if (notifier.mounted) notifier.applyEntitlement(e);
    }, onError: (Object _) {});
    ref.onDispose(changes.cancel);
  }
  return notifier;
});

class LicenseNotifier extends StateNotifier<AsyncValue<LicenseStatus>> {
  LicenseNotifier({required this.signedIn, DateTime Function()? clock, bool? allowOverride})
      : _clock = clock ?? (() => DateTime.now().toUtc()),
        _allowOverride = allowOverride ?? debugLicenseOverrideAllowed(),
        super(const AsyncValue.loading()) {
    _watch();
    refresh();
  }

  /// Whether a backend account is signed in now: such a device with no stored
  /// license row never starts a trial (see [LicenseStore.load]).
  final bool Function() signedIn;
  final DateTime Function() _clock;
  final bool _allowOverride;
  LicenseState? _stored;
  StreamSubscription<Object?>? _changes;
  LicenseDebugOverride _override = const LicenseDebugOverride();
  Future<void> _tail = Future.value();
  Timer? _deadline;

  /// Reads the clock again and re-judges the trial. Called when the app
  /// returns to the foreground, since the trial ends while it runs.
  Future<void> refresh() => _enqueue(() async {
        final db = await DatabaseHelper().database;
        _stored = await LicenseStore.load(db, _clock(), signedIn: signedIn());
        _publish();
      });

  /// The user was removed from the shop: forgets the license as a sign-out does.
  Future<void> clear() => _enqueue(() async {
        final db = await DatabaseHelper().database;
        await LicenseStore.clear(db);
        _stored = await LicenseStore.load(db, _clock(), signedIn: signedIn());
        _publish();
      });

  // Re-reads the row after any write, e.g. a clear on sign-out. Reading does
  // not write, so this does not loop.
  void _watch() {
    DatabaseHelper().database.then((db) {
      if (!mounted) return;
      _changes = db.onChange({'license_state'}, triggerImmediately: false).listen((_) => _enqueue(() async {
            _stored = await LicenseStore.read(db) ?? await LicenseStore.load(db, _clock(), signedIn: signedIn());
            _publish();
          }));
    }, onError: (Object _) {
      // refresh reports a database that cannot open.
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    _deadline?.cancel();
    super.dispose();
  }

  /// The device joined a shop as staff: it has no trial and needs no license of
  /// its own. Does not replace a purchased license.
  Future<void> markStaff() => _enqueue(() async {
        final db = await DatabaseHelper().database;
        var stored = await LicenseStore.load(db, _clock(), signedIn: signedIn());
        if (stored.kind == LicenseKind.trial || stored.kind == LicenseKind.none) {
          await LicenseStore.setKind(db, LicenseKind.staff);
          stored = LicenseState(
            firstLaunchAt: stored.firstLaunchAt,
            maxSeenAt: stored.maxSeenAt,
            kind: LicenseKind.staff,
            purchaseToken: stored.purchaseToken,
            verifiedAt: stored.verifiedAt,
            lapsedAt: stored.lapsedAt,
          );
        }
        _stored = stored;
        _publish();
      });

  /// The owner's subscription is confirmed by the server: the device becomes
  /// kind subscription (see [LicenseStore.setSubscription]).
  Future<void> markSubscribed() => _enqueue(() async {
        final db = await DatabaseHelper().database;
        await LicenseStore.load(db, _clock(), signedIn: signedIn());
        await LicenseStore.setSubscription(db);
        _stored = await LicenseStore.read(db);
        _publish();
      });

  /// Records what the store says about the one-time license, after a purchase,
  /// a restore, the startup check or a change the store reported. Returns
  /// whether the device then has the one-time license.
  ///
  /// Active: a device that may buy it (see [mayBuyOneTime]) becomes one_time.
  /// Inactive (e.g. refunded): a one_time device goes back to its trial.
  /// Not owned or unknown (offline, store error): nothing changes, so a
  /// one_time device is never downgraded because the check failed.
  Future<bool> applyEntitlement(Entitlement entitlement) async {
    var oneTime = false;
    await _enqueue(() async {
      final db = await DatabaseHelper().database;
      final now = _clock();
      var stored = await LicenseStore.load(db, now, signedIn: signedIn());
      switch (entitlement.state) {
        case EntitlementState.active when stored.kind == LicenseKind.oneTime || mayBuyOneTime(stored.kind, signedIn()):
          await LicenseStore.setOneTime(db, purchaseToken: entitlement.purchaseToken, verifiedAt: now);
        case EntitlementState.inactive when stored.kind == LicenseKind.oneTime:
          await LicenseStore.revokeOneTime(db, verifiedAt: now);
        default:
          break;
      }
      stored = await LicenseStore.read(db) ?? stored;
      oneTime = stored.kind == LicenseKind.oneTime;
      _stored = stored;
      _publish();
    });
    return oneTime;
  }

  /// Applies a debug override. Ignored unless overrides are allowed.
  void setOverride(LicenseDebugOverride override) {
    if (!_allowOverride) return;
    _override = override;
    _publish();
  }

  void _publish() {
    final stored = _stored;
    if (stored == null || !mounted) return;
    final over = _allowOverride ? _override : const LicenseDebugOverride();
    final status = LicenseStatus(
      kind: over.kind ?? stored.kind,
      trialEndsAt: stored.trialEndsAt,
      now: stored.effectiveNow(_clock().toUtc()).add(over.shift),
      signedIn: signedIn(),
      lapsedAt: stored.lapsedAt,
    );
    state = AsyncValue.data(status);
    // Judges again when the trial or a lapse's grace period ends.
    final graceEnd = status.lapseGraceEndsAt;
    final next = status.isTrial && !status.trialExpired
        ? status.trialEndsAt
        : graceEnd != null && !status.lapseReadOnly
            ? graceEnd
            : null;
    _deadline?.cancel();
    _deadline = next == null ? null : Timer(next.difference(status.now), _publish);
  }

  // One step at a time, so a staff mark cannot interleave with a load.
  Future<void> _enqueue(Future<void> Function() step) {
    final result = _tail.then((_) => step());
    _tail = result.catchError((Object e, StackTrace st) {
      if (mounted) state = AsyncValue.error(e, st);
    });
    return result.catchError((Object _) {});
  }
}

/// The one answer to "may this device write shop data?", read by the UI to
/// disable write actions and kept in [WriteGuard] for the DAOs' backstop.
///
/// True while the license is loading or unreadable (it loads from the local
/// database at startup, and a device that cannot read it cannot be told apart
/// from a licensed one), and for a licensed device or running trial. False for
/// an ended trial and for kind none on a device with no account (see
/// [LicenseStatus.canWrite]).
final canWriteProvider = Provider<bool>((ref) {
  final canWrite = ref.watch(licenseProvider).value?.canWrite ?? true;
  WriteGuard.allowed = canWrite;
  return canWrite;
});
