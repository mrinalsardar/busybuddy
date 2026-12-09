import 'package:powersync/powersync.dart';
import 'package:sqlite_async/sqlite_async.dart' show SqliteReadContext;

import 'db_time.dart';

/// Length of the free trial, counted from the first launch.
const trialLength = Duration(days: 15);

/// How long the owner's device keeps recording after the server first refuses
/// the shop for its subscription; then it is read-only. Staff devices are
/// read-only at once.
const subscriptionGracePeriod = Duration(days: 7);

/// How far the wall clock may be behind the latest time seen before it is
/// treated as moved back (a small step back is normal clock correction).
const clockRollbackTolerance = Duration(days: 1);

/// The kind of license this device has. [dbName] is the stored value.
enum LicenseKind {
  /// No license: the free trial runs from the first launch.
  trial('trial'),

  /// Paid once, local only, one device.
  oneTime('one_time'),

  /// Monthly subscription of the shop's owner.
  subscription('subscription'),

  /// Joined a shop with an invite code: never has a trial or a license of its own.
  staff('staff'),

  /// No trial and no license: a signed-in device from before licensing, whose
  /// kind a later phase decides. Never starts a trial.
  none('none');

  const LicenseKind(this.dbName);
  final String dbName;

  /// The device belongs to a backend account and syncs: a subscription, a
  /// staff device, or a signed-in device whose kind a later phase decides.
  /// Trial and one-time devices are local only.
  bool get isAccount => this == subscription || this == staff || this == none;

  static LicenseKind fromDb(Object? value) =>
      values.firstWhere((k) => k.dbName == value, orElse: () => LicenseKind.none);
}

/// The stored license row of this device.
class LicenseState {
  const LicenseState({
    required this.firstLaunchAt,
    required this.maxSeenAt,
    required this.kind,
    this.purchaseToken,
    this.verifiedAt,
    this.lapsedAt,
  });

  final DateTime firstLaunchAt;
  final DateTime maxSeenAt;
  final LicenseKind kind;
  final String? purchaseToken;
  final DateTime? verifiedAt;

  /// When the server first refused the shop for its subscription; null while
  /// it is in force (see [LicenseStore.markLapsed]).
  final DateTime? lapsedAt;

  DateTime get trialEndsAt => firstLaunchAt.add(trialLength);

  /// The time to judge the trial by: [now], unless the clock is more than
  /// [clockRollbackTolerance] behind the latest time seen, then that time.
  DateTime effectiveNow(DateTime now) =>
      now.isBefore(maxSeenAt.subtract(clockRollbackTolerance)) ? maxSeenAt : now;
}

/// Reads and writes the local-only `license_state` table. It holds one row and
/// is cleared with the shop data (`DatabaseHelper.disconnectAndClear`).
class LicenseStore {
  static const _rowId = 'license';

  static Future<LicenseState?> read(SqliteReadContext db) async {
    final row = await db.getOptional('SELECT * FROM license_state WHERE id = ?', [_rowId]);
    final first = fromDbTime(row?['first_launch_at'])?.toUtc();
    if (row == null || first == null) return null;
    return LicenseState(
      firstLaunchAt: first,
      maxSeenAt: fromDbTime(row['max_seen_at'])?.toUtc() ?? first,
      kind: LicenseKind.fromDb(row['kind']),
      purchaseToken: row['purchase_token'] as String?,
      verifiedAt: fromDbTime(row['verified_at'])?.toUtc(),
      lapsedAt: fromDbTime(row['lapsed_at'])?.toUtc(),
    );
  }

  /// Loads the license row at [now], creating it on the first call and raising
  /// `max_seen_at` to [now] (never lowering it).
  ///
  /// A missing row means a fresh install or a device just signed out. A device
  /// with a [signedIn] backend account, or whose data an account owns (a
  /// `local_owner` row, kept by a forced sign-out), gets kind `none` and no
  /// trial: it is either an existing install from before licensing, or a
  /// joined staff device (see [setKind]). A device with no account starts the
  /// trial at [now]. A stored trial on a device whose data an account owns
  /// becomes kind `none`, as [endTrialForAccount] does.
  static Future<LicenseState> load(PowerSyncDatabase db, DateTime time, {required bool signedIn}) =>
      db.writeTransaction((tx) async {
        final now = time.toUtc();
        var stored = await read(tx);
        final owned = await tx.getOptional('SELECT 1 FROM local_owner LIMIT 1') != null;
        if (stored == null) {
          final kind = signedIn || owned ? LicenseKind.none : LicenseKind.trial;
          await tx.execute(
              'INSERT INTO license_state (id, first_launch_at, max_seen_at, kind) VALUES (?, ?, ?, ?)',
              [_rowId, toDbTime(now), toDbTime(now), kind.dbName]);
          return LicenseState(firstLaunchAt: now, maxSeenAt: now, kind: kind);
        }
        if (owned && stored.kind == LicenseKind.trial) {
          await tx.execute('UPDATE license_state SET kind = ? WHERE id = ?', [LicenseKind.none.dbName, _rowId]);
          stored = LicenseState(
            firstLaunchAt: stored.firstLaunchAt,
            maxSeenAt: stored.maxSeenAt,
            kind: LicenseKind.none,
            purchaseToken: stored.purchaseToken,
            verifiedAt: stored.verifiedAt,
            lapsedAt: stored.lapsedAt,
          );
        }
        if (!now.isAfter(stored.maxSeenAt)) return stored;
        await tx.execute('UPDATE license_state SET max_seen_at = ? WHERE id = ?', [toDbTime(now), _rowId]);
        return LicenseState(
          firstLaunchAt: stored.firstLaunchAt,
          maxSeenAt: now,
          kind: stored.kind,
          purchaseToken: stored.purchaseToken,
          verifiedAt: stored.verifiedAt,
          lapsedAt: stored.lapsedAt,
        );
      });

  /// Deletes the row, as a sign-out does.
  static Future<void> clear(PowerSyncDatabase db) => db.execute('DELETE FROM license_state');

  /// Changes the kind of an existing row. Does nothing without one.
  static Future<void> setKind(PowerSyncDatabase db, LicenseKind kind) =>
      db.execute('UPDATE license_state SET kind = ? WHERE id = ?', [kind.dbName, _rowId]);

  /// The one-time license was bought or restored on this device: kind
  /// one_time, with the store's [purchaseToken] (kept when null) and the
  /// check time [verifiedAt]. Does nothing without a row.
  static Future<void> setOneTime(PowerSyncDatabase db, {String? purchaseToken, required DateTime verifiedAt}) =>
      db.execute(
          'UPDATE license_state SET kind = ?, purchase_token = COALESCE(?, purchase_token), verified_at = ? '
          'WHERE id = ?',
          [LicenseKind.oneTime.dbName, purchaseToken, toDbTime(verifiedAt), _rowId]);

  /// The owner bought the monthly subscription and the server confirmed the
  /// shop's entitlement: kind subscription, an account kind, so the device
  /// syncs from now on. A one-time license's purchase id stays recorded. Does
  /// nothing without a row, and never changes a staff device.
  static Future<void> setSubscription(PowerSyncDatabase db) => db.execute(
      'UPDATE license_state SET kind = ? WHERE id = ? AND kind <> ?',
      [LicenseKind.subscription.dbName, _rowId, LicenseKind.staff.dbName]);

  /// The store reports the one-time license inactive (e.g. refunded): back to
  /// the trial, judged by the first launch as before, so an ended trial is
  /// read-only again. Only changes a one_time row.
  static Future<void> revokeOneTime(PowerSyncDatabase db, {required DateTime verifiedAt}) => db.execute(
      'UPDATE license_state SET kind = ?, purchase_token = NULL, verified_at = ? WHERE id = ? AND kind = ?',
      [LicenseKind.trial.dbName, toDbTime(verifiedAt), _rowId, LicenseKind.oneTime.dbName]);

  /// After a restore replaced the database: the restored row came from the
  /// device that made the backup, so it is not trusted. The license kind,
  /// purchase and check time stay this [device]'s (the app re-checks the
  /// purchase with the store at startup). The trial start is the earlier of
  /// the two and the latest time seen the later, so restoring never extends a
  /// trial. Without a [device] row, a restored one-time license becomes the
  /// trial until the store confirms it.
  static Future<void> adoptAfterRestore(PowerSyncDatabase db, LicenseState? device) =>
      db.writeTransaction((tx) async {
        final restored = await read(tx);
        final base = device ?? restored;
        if (base == null) return;
        DateTime earlier(DateTime a, DateTime? b) => b != null && b.isBefore(a) ? b : a;
        DateTime later(DateTime a, DateTime? b) => b != null && b.isAfter(a) ? b : a;
        final kind = device?.kind ?? (base.kind == LicenseKind.oneTime ? LicenseKind.trial : base.kind);
        await tx.execute('DELETE FROM license_state');
        await tx.execute(
            'INSERT INTO license_state (id, first_launch_at, max_seen_at, kind, purchase_token, verified_at) '
            'VALUES (?, ?, ?, ?, ?, ?)',
            [
              _rowId,
              toDbTime(earlier(base.firstLaunchAt, restored?.firstLaunchAt)),
              toDbTime(later(base.maxSeenAt, restored?.maxSeenAt)),
              kind.dbName,
              device?.purchaseToken,
              device == null ? null : (device.verifiedAt == null ? null : toDbTime(device.verifiedAt!)),
            ]);
      });

  /// The server refused the shop for its subscription (see SyncSession): keeps
  /// the first time this happened, so the owner's grace period does not move.
  /// Does nothing without a row.
  static Future<void> markLapsed(PowerSyncDatabase db, DateTime time) => db.execute(
      'UPDATE license_state SET lapsed_at = ? WHERE id = ? AND lapsed_at IS NULL', [toDbTime(time.toUtc()), _rowId]);

  /// The server issued a sync token with every shop of the user entitled.
  static Future<void> clearLapse(PowerSyncDatabase db) =>
      db.execute('UPDATE license_state SET lapsed_at = NULL WHERE id = ? AND lapsed_at IS NOT NULL', [_rowId]);

  /// A backend account signed in on this device: a trial becomes kind none,
  /// the signed-in placeholder (see [load]). Leaves every other kind, and a
  /// missing row, which [load] creates as none while signed in.
  static Future<void> endTrialForAccount(PowerSyncDatabase db) => db.execute(
      'UPDATE license_state SET kind = ? WHERE id = ? AND kind = ?',
      [LicenseKind.none.dbName, _rowId, LicenseKind.trial.dbName]);
}
