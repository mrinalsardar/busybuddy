import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../db/sync_session.dart';

/// A sign-in or shop-membership call failed. [message] is fit to show the user.
class AuthFailure implements Exception {
  final String message;
  const AuthFailure(this.message);

  @override
  String toString() => message;
}

/// A member of a shop, as the owner's staff list shows them.
class StaffMember {
  const StaffMember({required this.userId, this.email, required this.role, this.joinedAt});

  final String userId;

  /// The member's sign-in email; null if the account is gone.
  final String? email;

  /// owner | staff
  final String role;
  final DateTime? joinedAt;

  bool get isOwner => role == 'owner';
}

/// An invite code that can still be used to join the shop.
class StaffInvite {
  const StaffInvite({required this.code, required this.expiresAt});

  final String code;
  final DateTime expiresAt;
}

/// The account and shop-membership calls the UI makes to the backend.
///
/// [SupabaseAuthRepository] is the real one. [LocalAuthRepository] stands in
/// when no backend is configured, so the app runs on the local database only.
abstract class AuthRepository {
  /// False when the app runs without a backend: no sign-in, no sync.
  bool get enabled;

  /// Id of the signed-in user, or null when signed out.
  String? get userId;

  String? get email;

  /// The user id after every auth event: null once signed out.
  Stream<String?> get userChanges;

  /// Emails a one-time code to [email]. Creates the account on first use.
  Future<void> sendOtp(String email);

  /// Signs in with the code that [sendOtp] emailed.
  Future<void> verifyOtp(String email, String code);

  Future<void> signOut();

  /// Set while a different account signed in over unsynced changes of the
  /// previous one. The app is unusable until the user resolves it.
  OwnerConflict? get conflict;

  /// [conflict] after every change.
  Stream<OwnerConflict?> get conflictChanges;

  /// Resolves [conflict] by deleting the previous account's unsynced changes.
  Future<void> discardPendingChanges();

  /// Resolves [conflict] by signing the new account out, keeping the changes
  /// so the previous account can sign in and upload them.
  Future<void> leaveForPreviousAccount();

  /// Owner only: a single-use invite code for the shop [profileId].
  Future<String> createInvite(String profileId);

  /// Joins the shop that [code] belongs to as staff. Returns its profile id.
  Future<String> joinShop(String code);

  /// Owner only: the members of the shop [profileId], oldest first.
  Future<List<StaffMember>> listMembers(String profileId);

  /// Owner only: the invite codes of the shop [profileId] that are not used
  /// and not expired.
  Future<List<StaffInvite>> listInvites(String profileId);

  /// Owner only: removes the staff member [userId] from the shop [profileId].
  /// Their devices lose the shop at their next sync.
  Future<void> removeMember(String profileId, String userId);

  /// Owner only: deletes the unused invite [code] of the shop [profileId].
  Future<void> revokeInvite(String profileId, String code);
}

class LocalAuthRepository implements AuthRepository {
  const LocalAuthRepository();

  @override
  bool get enabled => false;
  @override
  String? get userId => null;
  @override
  String? get email => null;
  @override
  Stream<String?> get userChanges => const Stream.empty();
  @override
  OwnerConflict? get conflict => null;
  @override
  Stream<OwnerConflict?> get conflictChanges => const Stream.empty();

  static Never _unsupported() => throw UnsupportedError('No backend is configured');

  @override
  Future<void> sendOtp(String email) async => _unsupported();
  @override
  Future<void> verifyOtp(String email, String code) async => _unsupported();
  @override
  Future<void> signOut() async => _unsupported();
  @override
  Future<void> discardPendingChanges() async => _unsupported();
  @override
  Future<void> leaveForPreviousAccount() async => _unsupported();
  @override
  Future<String> createInvite(String profileId) async => _unsupported();
  @override
  Future<String> joinShop(String code) async => _unsupported();
  @override
  Future<List<StaffMember>> listMembers(String profileId) async => _unsupported();
  @override
  Future<List<StaffInvite>> listInvites(String profileId) async => _unsupported();
  @override
  Future<void> removeMember(String profileId, String userId) async => _unsupported();
  @override
  Future<void> revokeInvite(String profileId, String code) async => _unsupported();
}

class SupabaseAuthRepository implements AuthRepository {
  SupabaseAuthRepository(this.client, {required this.sync, Future<void> Function()? clearLocalData})
      : clearLocalData = clearLocalData ?? sync.clearLocalData;

  final SupabaseClient client;
  final SyncSession sync;

  /// Deletes the local copy of the shop's data; see [SyncSession.clearLocalData].
  final Future<void> Function() clearLocalData;

  @override
  bool get enabled => true;

  @override
  String? get userId => sync.conflict != null ? null : client.auth.currentUser?.id;

  @override
  String? get email => client.auth.currentUser?.email;

  @override
  Stream<String?> get userChanges => sync.userChanges;

  @override
  OwnerConflict? get conflict => sync.conflict;

  @override
  Stream<OwnerConflict?> get conflictChanges => sync.conflictChanges;

  @override
  Future<void> discardPendingChanges() async {
    try {
      await sync.discardPendingChanges();
    } catch (_) {
      throw const AuthFailure('Could not remove the unsynced changes from this device.');
    }
  }

  @override
  Future<void> leaveForPreviousAccount() => _run(sync.leaveForPreviousAccount);

  @override
  Future<void> sendOtp(String email) =>
      _run(() => client.auth.signInWithOtp(email: email, shouldCreateUser: true));

  @override
  Future<void> verifyOtp(String email, String code) =>
      _run(() => client.auth.verifyOTP(email: email, token: code, type: OtpType.email));

  /// Signs out. The session is removed on the device before the server is
  /// told, so a failed server call (offline) still signs out. Then the local
  /// copy is cleared so the next user never sees this shop's data. Callers
  /// confirm pending uploads first.
  @override
  Future<void> signOut() async {
    try {
      await client.auth.signOut();
    } catch (e) {
      if (client.auth.currentSession != null) {
        throw const AuthFailure('Could not sign out. Check your connection.');
      }
    }
    try {
      await clearLocalData();
    } catch (_) {
      throw const AuthFailure('Signed out, but this device could not remove the shop data.');
    }
  }

  @override
  Future<String> createInvite(String profileId) => _run(() async {
        final code = await client.rpc('create_invite', params: {'profile_id': profileId});
        return code as String;
      });

  @override
  Future<String> joinShop(String code) => _run(() async {
        final id = await client.rpc('join_shop', params: {'code': code});
        return id as String;
      });

  @override
  Future<List<StaffMember>> listMembers(String profileId) => _run(() async {
        final List<dynamic> rows = await client.rpc('list_members', params: {'profile_id': profileId});
        return [
          for (final r in rows.cast<Map<String, dynamic>>())
            StaffMember(
              userId: r['user_id'] as String,
              email: r['email'] as String?,
              role: r['role'] as String,
              joinedAt: DateTime.tryParse(r['created_at'] as String? ?? ''),
            ),
        ];
      });

  @override
  Future<List<StaffInvite>> listInvites(String profileId) => _run(() async {
        final List<dynamic> rows = await client.rpc('list_invites', params: {'profile_id': profileId});
        return [
          for (final r in rows.cast<Map<String, dynamic>>())
            StaffInvite(code: r['code'] as String, expiresAt: DateTime.parse(r['expires_at'] as String)),
        ];
      });

  @override
  Future<void> removeMember(String profileId, String userId) => _run(
      () => client.rpc('remove_member', params: {'profile_id': profileId, 'user_id': userId}),
      invalid: 'The shop owner cannot be removed.');

  @override
  Future<void> revokeInvite(String profileId, String code) => _run(
      () => client.rpc('revoke_invite', params: {'profile_id': profileId, 'code': code}),
      invalid: 'This code was already used. Remove the staff member instead.');

  /// Runs [call], turning backend errors into an [AuthFailure]. [invalid] is
  /// the message for a refused argument (`22023`).
  Future<T> _run<T>(Future<T> Function() call,
      {String invalid = 'That invite code is not valid. It may be used or expired.'}) async {
    try {
      return await call();
    } on AuthException catch (e) {
      throw AuthFailure(e.message);
    } on PostgrestException catch (e) {
      throw AuthFailure(switch (e.code) {
        '22023' => invalid,
        '42501' => 'You are not allowed to do that. Sign in again.',
        'PT402' => "The shop's subscription is not active. The shop owner can renew it.",
        _ => e.message,
      });
    } catch (_) {
      throw const AuthFailure('Could not reach the server. Check your connection.');
    }
  }
}
