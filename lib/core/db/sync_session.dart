import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:powersync/powersync.dart' show PowerSyncDatabase;

import 'database_helper.dart';
import 'license_state.dart';
import 'local_owner.dart';
import 'supabase_connector.dart';

/// A different account signed in while the previous account's changes are
/// still waiting to upload. The app stays out of reach until the user decides.
class OwnerConflict {
  const OwnerConflict({this.previousEmail});

  /// Email of the account that owns the unsynced changes, when known.
  final String? previousEmail;
}

/// Syncs the local database with Supabase while a session exists, and stops
/// syncing when it ends. Local data and queued uploads stay, so a revoked
/// session loses nothing: signing in again resumes the upload. Only the user's
/// own sign-out clears them, through [clearLocalData].
///
/// The local data belongs to one account (see [LocalOwner]). When another
/// account signs in, an empty upload queue means the old data is cleared and
/// the new account starts fresh. A queue with unsynced changes is never
/// discarded silently: syncing stays off and [conflict] is set until the user
/// calls [discardPendingChanges] or [leaveForPreviousAccount].
///
/// Only a device in account mode syncs. A local-only device (a one-time
/// license, or a trial with a shop of its own) never connects: a session on it
/// is signed out again, so its shop is not uploaded or claimed by an account
/// (see [mayUseAccount]).
///
/// The server refuses the sync token when no shop of the user has a subscription
/// in force (see [SupabaseConnector.onSubscriptionCheck]). Then this records the
/// lapse in the license row ([LicenseStore.markLapsed], which makes the device
/// read-only, after a grace period on the owner's device) and stops syncing,
/// so PowerSync does not keep asking. Local data and queued changes stay. The
/// next auth event (the hourly token refresh, or a restart) tries again, and
/// a token issued with every shop entitled clears the lapse.
///
/// Subscribing a local device's shop (a trial or one-time device) signs in
/// before the purchase, while the device may not use an account yet. Such a
/// session is held ([holdForSubscribe]): it neither claims the local data nor
/// connects, and is not reported as a usable account. Once the purchase made
/// the device's license a subscription, [releaseHold] lets the session claim
/// the data and connect, which uploads the queued changes (the first shop
/// upload is create_shop, which takes the account's new subscription). The
/// queue is never cleared on the way: the local rows survive the first sync
/// only because they were uploaded. [abandonHold] signs the session out and
/// keeps the local data as it was.
///
/// The app never waits for this: it works on the local database, and local
/// changes queue for upload until the device is signed in and online.
class SyncSession {
  SyncSession(this._client, SupabaseConnector connector,
      {Future<void> Function()? connectDatabase,
      Future<void> Function()? disconnectDatabase,
      DateTime Function()? clock})
      : _connectDatabase = connectDatabase ?? (() => DatabaseHelper().connect(connector)),
        _disconnectDatabase = disconnectDatabase ?? DatabaseHelper().disconnect,
        _clock = clock ?? DateTime.now {
    connector.onSubscriptionCheck = _onSubscriptionCheck;
    // Emits initialSession first, so a stored session connects at startup.
    _client.auth.onAuthStateChange.listen((state) {
      _enqueue(() => _apply(state.session)).catchError((Object _) {
        _users.add(null);
      });
    }, onError: _onAuthError);
  }

  final SupabaseClient _client;
  final Future<void> Function() _connectDatabase;
  final Future<void> Function() _disconnectDatabase;
  final DateTime Function() _clock;
  var _connected = false;
  // Steps run one after another, so a sign-in right after a sign-out connects
  // only once syncing has stopped and the data is cleared.
  var _queue = Future<void>.value();

  var _held = false;

  OwnerConflict? _conflict;
  final _conflicts = StreamController<OwnerConflict?>.broadcast();
  final _users = StreamController<String?>.broadcast();

  /// Set while the signed-in account cannot use the app, see the class docs.
  OwnerConflict? get conflict => _conflict;

  /// [conflict] after every change.
  Stream<OwnerConflict?> get conflictChanges => _conflicts.stream;

  /// The usable account after every auth event, once its data was checked:
  /// null when signed out or blocked by a [conflict].
  Stream<String?> get userChanges => _users.stream;

  /// The SDK reports a failed session refresh as a stream error. A retryable
  /// one (backend unreachable) is expected offline: the SDK retries on its own,
  /// and a later refresh emits a normal event that resumes syncing. Log it and
  /// go on. Any other error is reported as unhandled, as without a handler.
  void _onAuthError(Object error, StackTrace stack) {
    if (error is AuthRetryableFetchException) {
      debugPrint('Session refresh failed, will retry: ${error.message}');
      return;
    }
    Zone.current.handleUncaughtError(error, stack);
  }

  /// Completes when every step queued so far has finished.
  Future<void> get idle => _queue;

  /// Checks the stored session. Call once at startup, before the first
  /// screen, so a pending [conflict] is known before anything is shown.
  Future<void> init() => _enqueue(() => _apply(_client.auth.currentSession)).catchError((Object _) {
        _users.add(null);
      });

  /// Stops syncing and deletes the local data, after the steps queued so far.
  /// Throws if the data could not be deleted.
  Future<void> clearLocalData() => _enqueue(() async {
        _connected = false;
        _setConflict(null);
        await DatabaseHelper().disconnectAndClear();
      });

  /// Drops the previous account's unsynced changes and local data, and
  /// continues with the signed-in account.
  Future<void> discardPendingChanges() => _enqueue(() async {
        final user = _client.auth.currentUser;
        if (user == null) throw StateError('Not signed in');
        await _startFresh(user);
      });

  /// Signs the new account out and keeps the local data and its queue, so the
  /// previous account can sign in again and upload them.
  Future<void> leaveForPreviousAccount() async {
    try {
      await _client.auth.signOut();
    } catch (e) {
      if (_client.auth.currentSession != null) rethrow;
    }
    await _enqueue(() async => _setConflict(null));
  }

  /// Holds the next sessions for a subscribe flow; see the class docs.
  void holdForSubscribe() => _held = true;

  /// Whether sessions are held for a subscribe flow.
  bool get held => _held;

  /// Ends the hold and applies the current session: a device now licensed
  /// for an account claims its data and connects.
  Future<void> releaseHold() {
    _held = false;
    return _enqueue(() => _apply(_client.auth.currentSession));
  }

  /// Ends the hold and signs the held session out. The local data and its
  /// upload queue stay as they were.
  Future<void> abandonHold() async {
    if (!_held) return;
    _held = false;
    if (_client.auth.currentSession == null) return;
    try {
      await _client.auth.signOut();
    } catch (e) {
      debugPrint('Sign-out failed: $e');
    }
  }

  /// Connects again with the current session if syncing stopped, e.g. after a
  /// refused sync token and a renewal since.
  Future<void> resume() => _enqueue(() => _apply(_client.auth.currentSession));

  Future<void> _apply(Session? session) async {
    final user = session?.user;
    if (user != null && _held) {
      // A subscribe flow's session: nothing is claimed or synced yet.
      _users.add(null);
      return;
    }
    if (user == null) {
      _connected = false;
      _setConflict(null);
      await DatabaseHelper().disconnect();
      _users.add(null);
      return;
    }
    final db = await DatabaseHelper().database;
    if (!await mayUseAccount(db)) {
      _connected = false;
      _setConflict(null);
      _users.add(null);
      // Removes the session on the device at once; the server call may fail
      // offline, which changes nothing here.
      unawaited(_client.auth.signOut().catchError((Object e) => debugPrint('Sign-out failed: $e')));
      return;
    }
    final owner = await LocalOwner.read(db);
    if (owner == null || owner.userId == user.id) {
      if (owner == null || owner.email != user.email) await LocalOwner.write(db, user.id, user.email);
    } else if (!await LocalOwner.hasPendingUploads(db)) {
      await _startFresh(user);
      return;
    } else {
      _connected = false;
      await DatabaseHelper().disconnect();
      _setConflict(OwnerConflict(previousEmail: owner.email));
      _users.add(null);
      return;
    }
    _setConflict(null);
    await LicenseStore.endTrialForAccount(db);
    await _connect();
    _users.add(user.id);
  }

  /// Replaces the local data with an empty copy owned by [user].
  Future<void> _startFresh(User user) async {
    _connected = false;
    await DatabaseHelper().disconnectAndClear();
    await LocalOwner.write(await DatabaseHelper().database, user.id, user.email);
    _setConflict(null);
    await _connect();
    _users.add(user.id);
  }

  Future<void> _connect() async {
    if (_connected) return;
    _connected = true;
    await _connectDatabase();
  }

  /// Whether an account may use the local data and sync it. Not on a
  /// one-time device (local only), and not on a trial device with a shop that
  /// no account owns yet: moving such a shop to an account is the subscribe
  /// flow, not a sign-in. A trial device with no shop may sign in (then it
  /// leaves the trial, see [LicenseStore.endTrialForAccount]), and so may a
  /// device whose data an account already owns.
  static Future<bool> mayUseAccount(PowerSyncDatabase db) async {
    final kind = (await LicenseStore.read(db))?.kind;
    if (kind == LicenseKind.oneTime) return false;
    if (kind != LicenseKind.trial) return true;
    return await LocalOwner.read(db) != null || await db.getOptional('SELECT 1 FROM business_profile LIMIT 1') == null;
  }

  /// See the class docs. Runs after the steps queued so far; the connector
  /// does not wait for it, since stopping the sync waits for the connector.
  void _onSubscriptionCheck(SubscriptionCheck check) {
    _enqueue(() async {
      final db = await DatabaseHelper().database;
      switch (check) {
        case SubscriptionCheck.lapsed:
          await LicenseStore.markLapsed(db, _clock());
          if (!_connected) return;
          _connected = false;
          await _disconnectDatabase();
        case SubscriptionCheck.entitled:
          await LicenseStore.clearLapse(db);
      }
    }).catchError((Object e) => debugPrint('Subscription check not applied: $e'));
  }

  void _setConflict(OwnerConflict? conflict) {
    if (identical(conflict, _conflict) || (conflict == null && _conflict == null)) return;
    _conflict = conflict;
    _conflicts.add(conflict);
  }

  Future<void> _enqueue(Future<void> Function() step) {
    final result = _queue.then((_) => step());
    _queue = result.catchError((Object e) {
      _connected = false;
      debugPrint('Sync step failed: $e');
    });
    return result;
  }
}
