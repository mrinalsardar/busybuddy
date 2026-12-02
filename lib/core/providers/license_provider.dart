import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show appFlavor;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../db/database_helper.dart';
import '../db/license_state.dart';
import 'core_providers.dart';

/// What the app knows of this device's license at one moment. Nothing blocks on
/// it yet: later phases gate the app on [hasAccess].
class LicenseStatus {
  const LicenseStatus({required this.kind, required this.trialEndsAt, required this.now});

  final LicenseKind kind;

  /// First launch + 15 days. Only meaningful while [kind] is trial.
  final DateTime trialEndsAt;

  /// The time the trial is judged by (see [LicenseState.effectiveNow]).
  final DateTime now;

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
}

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
/// first launch). Rebuilt when the user signs in or out; becomes staff once the
/// signed-in user is known to be staff of the shop.
final licenseProvider = StateNotifierProvider<LicenseNotifier, AsyncValue<LicenseStatus>>((ref) {
  final notifier = LicenseNotifier(signedIn: ref.watch(authProvider) != null);
  ref.listen<LicenseDebugOverride>(licenseDebugOverrideProvider, (_, next) => notifier.setOverride(next),
      fireImmediately: true);
  ref.listen<AsyncValue<ShopRole>>(shopRoleProvider, (_, next) {
    if (next.value == ShopRole.staff) notifier.markStaff();
  }, fireImmediately: true);
  return notifier;
});

class LicenseNotifier extends StateNotifier<AsyncValue<LicenseStatus>> {
  LicenseNotifier({required this.signedIn, DateTime Function()? clock, bool? allowOverride})
      : _clock = clock ?? (() => DateTime.now().toUtc()),
        _allowOverride = allowOverride ?? debugLicenseOverrideAllowed(),
        super(const AsyncValue.loading()) {
    refresh();
  }

  /// Whether a backend account is signed in: such a device with no stored
  /// license row never starts a trial (see [LicenseStore.load]).
  final bool signedIn;
  final DateTime Function() _clock;
  final bool _allowOverride;
  LicenseState? _stored;
  LicenseDebugOverride _override = const LicenseDebugOverride();
  Future<void> _tail = Future.value();

  /// Reads the clock again and re-judges the trial. Call when the app returns
  /// to the foreground, since the trial ends while it runs.
  Future<void> refresh() => _enqueue(() async {
        final db = await DatabaseHelper().database;
        _stored = await LicenseStore.load(db, _clock(), signedIn: signedIn);
        _publish();
      });

  /// The device joined a shop as staff: it has no trial and needs no license of
  /// its own. Does not replace a purchased license.
  Future<void> markStaff() => _enqueue(() async {
        final db = await DatabaseHelper().database;
        var stored = _stored ?? await LicenseStore.load(db, _clock(), signedIn: signedIn);
        if (stored.kind == LicenseKind.trial || stored.kind == LicenseKind.none) {
          await LicenseStore.setKind(db, LicenseKind.staff);
          stored = LicenseState(
            firstLaunchAt: stored.firstLaunchAt,
            maxSeenAt: stored.maxSeenAt,
            kind: LicenseKind.staff,
            purchaseToken: stored.purchaseToken,
            verifiedAt: stored.verifiedAt,
          );
        }
        _stored = stored;
        _publish();
      });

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
    state = AsyncValue.data(LicenseStatus(
      kind: over.kind ?? stored.kind,
      trialEndsAt: stored.trialEndsAt,
      now: stored.effectiveNow(_clock().toUtc()).add(over.shift),
    ));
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
