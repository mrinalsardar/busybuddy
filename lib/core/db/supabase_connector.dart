import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:powersync/powersync.dart';
import 'package:sqlite_async/sqlite_async.dart' show SqliteWriteContext;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../images/product_image_store.dart';
import '../models/product_variant.dart';
import 'db_time.dart';
import 'local_owner.dart';
import 'rejected_changes.dart';

/// What the server said about the subscription of the user's shops, reported
/// to [SupabaseConnector.onSubscriptionCheck].
enum SubscriptionCheck {
  /// A sync token was issued with every shop of the user entitled.
  entitled,

  /// The sync token was refused because no shop of the user has a subscription
  /// in force (`not_entitled`).
  lapsed,
}

/// The server refused the sync token or a change because the shop's
/// subscription is not in force. Not a permanent refusal: the change stays
/// queued and uploads once the subscription is renewed.
class NotEntitledException implements Exception {
  const NotEntitledException();

  @override
  String toString() => "NotEntitledException: the shop's subscription is not active";
}

/// Connects the PowerSync database to Supabase: credentials come from the
/// `powersync-token` Edge Function, which issues a PowerSync token only while
/// a shop of the user is entitled (see [fetchCredentials]), and [uploadData]
/// drains the local upload queue following the client write contract in
/// supabase/README.md:
///
/// - a new sale and its items upload as one `record_sale` call, which also
///   writes the sale's stock movements on the server;
/// - `stock_movement` rows upload as inserts that ignore an existing id, so a
///   retry never applies one twice;
/// - `stock_qty` is never uploaded: the server computes it from movements;
/// - a new shop uploads through `create_shop`, a profile change through
///   `update_profile`;
/// - other tables are upserted, updated and deleted directly;
/// - product image files queued in `image_queue` go to Supabase Storage (see
///   [ProductImageStore]): they upload after all rows (a new shop exists
///   before its files, and a slow Storage never delays a sale); a Storage
///   failure leaves the file queued, and a timer retries it while one is left.
///
/// Network and server errors are rethrown, so PowerSync retries the change
/// later. A change refused because the shop's subscription is not in force
/// (SQLSTATE `PT402`, see [isNotEntitledError]) is rethrown as a
/// [NotEntitledException] and stays queued; it does not lapse the device (only a
/// refused sync token does, since a user may still have another entitled shop). A change the server rejects for good (a SQLSTATE the README names,
/// see [isPermanentError]) would block every later change, sales included, so
/// it is recorded in the local `upload_error` table and skipped. A later change
/// that needs a new row the server refused is recorded there too, without being
/// sent (see rejected_changes.dart): the server would refuse it, or take it and
/// do nothing. An edit or removal that changes no row online is refused too
/// when the user is no longer a member of the shop (see [_checkAccess]).
///
/// The session can end or change while the queue uploads, and a request
/// without the owner's token is refused as if the change were bad. So every
/// request carries a token checked to be the queue owner's just before it, and
/// a refusal counts only while the owner is still signed in. Otherwise the
/// change stays queued.
class SupabaseConnector extends PowerSyncBackendConnector {
  SupabaseConnector(
    this.client, {
    required this.powerSyncUrl,
    this.images,
    this.imageRetryDelay = const Duration(seconds: 30),
  });

  final SupabaseClient client;

  /// Moves the product image files; null: image files are not synced.
  final ProductImageStore? images;

  /// Wait before the image files left in the queue are tried again.
  final Duration imageRetryDelay;

  Timer? _imageRetry;
  Future<void> _imageDrain = Future.value();

  /// PowerSync service endpoint.
  final String powerSyncUrl;

  /// The Edge Function that issues PowerSync tokens (supabase/functions).
  static const tokenFunction = 'powersync-token';

  /// Told what the server says about the shop's subscription: on every sync
  /// token, and on an upload refused for it. Set by [SyncSession]. Called
  /// without waiting, so it may stop syncing.
  void Function(SubscriptionCheck check)? onSubscriptionCheck;

  /// A PowerSync token from [tokenFunction], for the Supabase session.
  ///
  /// When the server refuses it because no shop of the user is entitled, this
  /// reports [SubscriptionCheck.lapsed] and throws [NotEntitledException]. A
  /// backend without the function (404) or without its key yet
  /// (`not_configured`, e.g. a local stack) gets the Supabase token itself, as
  /// before the function existed: PowerSync accepts it only until its Supabase
  /// key is removed (docs/entitlement-setup.md), so this is no way around the
  /// gate.
  @override
  Future<PowerSyncCredentials?> fetchCredentials() async {
    var session = client.auth.currentSession;
    if (session == null) return null;
    if (session.isExpired) {
      session = (await client.auth.refreshSession()).session;
      if (session == null) return null;
    }
    final FunctionResponse response;
    try {
      response = await client.functions.invoke(tokenFunction,
          headers: {'Authorization': 'Bearer ${session.accessToken}'});
    } on FunctionException catch (e) {
      if (isNotEntitledResponse(e)) {
        onSubscriptionCheck?.call(SubscriptionCheck.lapsed);
        throw const NotEntitledException();
      }
      final details = e.details;
      final notConfigured = details is Map && details['reason'] == 'not_configured';
      if (e.status != 404 && !notConfigured) rethrow;
      debugPrint('No $tokenFunction function set up on the backend; syncing with the Supabase token');
      final expiresAt = session.expiresAt;
      return PowerSyncCredentials(
        endpoint: powerSyncUrl,
        token: session.accessToken,
        userId: session.user.id,
        expiresAt: expiresAt == null ? null : DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000),
      );
    }
    final data = response.data;
    final token = data is Map ? data['token'] : null;
    if (token is! String || token.isEmpty) throw StateError('$tokenFunction returned no token');
    final notEntitled = data['not_entitled'];
    if (notEntitled is List && notEntitled.isEmpty) onSubscriptionCheck?.call(SubscriptionCheck.entitled);
    final expiresAt = data['expires_at'];
    return PowerSyncCredentials(
      endpoint: powerSyncUrl,
      token: token,
      userId: session.user.id,
      expiresAt: expiresAt is int ? DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000) : null,
    );
  }

  /// Whether [tokenFunction] refused the token for the subscription.
  static bool isNotEntitledResponse(FunctionException e) {
    final details = e.details;
    return details is Map && details['reason'] == 'not_entitled';
  }

  @override
  Future<void> uploadData(PowerSyncDatabase database) async {
    // Without a session, requests run as anon, which the server refuses
    // (42501); that is not the change's fault, so keep the queue for later.
    final user = client.auth.currentUser;
    if (client.auth.currentSession == null || user == null) {
      throw StateError('Not signed in; uploads wait for a Supabase session');
    }
    // Queued changes belong to the account that made them: under another
    // account's token the server would reject them for good.
    final owner = await LocalOwner.read(database);
    if (owner != null && owner.userId != user.id) {
      throw StateError('Queued changes belong to another account; uploads wait for it to sign in');
    }
    final ownerId = owner?.userId ?? user.id;
    while (true) {
      final transaction = await database.getNextCrudTransaction();
      if (transaction == null) break;
      await _uploadTransaction(database, transaction.crud, ownerId);
      await transaction.complete();
    }
    await _drainImages(database, ownerId);
  }

  /// The access token of [ownerId]'s session, refreshed first if it expired.
  /// Null when there is none: signed out, another account, or a refresh that
  /// failed.
  Future<String?> _ownerToken(String ownerId) async {
    try {
      final session = await client.auth.getSession();
      return session != null && session.user.id == ownerId ? session.accessToken : null;
    } on AuthException catch (e) {
      debugPrint('No session to upload with: ${e.message}');
      return null;
    }
  }

  /// [_ownerToken], or a throw that makes PowerSync retry the change later.
  Future<String> _requireOwnerToken(String ownerId) async =>
      await _ownerToken(ownerId) ?? (throw StateError("Uploads wait for the queue owner's session"));

  /// Moves the queued image files, one drain at a time, and keeps one timer
  /// armed while a file is left to retry, also after a drain that threw. They
  /// are the recorded [LocalOwner]'s, or else [ownerId]'s.
  Future<void> _drainImages(PowerSyncDatabase database, String ownerId) async {
    final images = this.images;
    if (images == null) return;
    final run = _imageDrain.then((_) async {
      final owner = (await LocalOwner.read(database))?.userId ?? ownerId;
      Future<String?> token() => _ownerToken(owner);
      final uploads = await images.uploadPending(database, token);
      final deletions = await images.deletePending(database, token);
      return uploads || deletions;
    });
    _imageDrain = run.then((_) {}, onError: (_) {});
    var left = true;
    try {
      left = await run;
    } finally {
      _imageRetry?.cancel();
      _imageRetry = left ? Timer(imageRetryDelay, () => _retryImages(database, ownerId)) : null;
    }
  }

  Future<void> _retryImages(PowerSyncDatabase database, String ownerId) async {
    try {
      await _drainImages(database, ownerId);
    } catch (e) {
      debugPrint('Product image retry failed: $e');
    }
  }

  Future<void> _uploadTransaction(PowerSyncDatabase database, List<CrudEntry> crud, String ownerId) async {
    // Sale items upload with their sale, in its record_sale call.
    final newSales = {
      for (final op in crud)
        if (op.table == 'sale' && op.op == UpdateType.put) op.id,
    };
    final itemsBySale = <String, List<CrudEntry>>{};
    for (final op in crud) {
      final saleId = op.opData?['sale_id'];
      if (op.table == 'sale_item' && op.op == UpdateType.put && newSales.contains(saleId)) {
        itemsBySale.putIfAbsent(saleId as String, () => []).add(op);
      }
    }

    for (final op in crud) {
      if (op.table == 'sale_item' && op.op == UpdateType.put && newSales.contains(op.opData?['sale_id'])) {
        continue;
      }
      final items = op.table == 'sale' && op.op == UpdateType.put ? itemsBySale[op.id] ?? const <CrudEntry>[] : null;
      final unit = [op, ...?items];
      // A retried transaction records its changes again, if still unsaved.
      await _forgetRecorded(database, unit);
      // An edit of device-only columns uploads nothing, so it waits for nothing.
      final uploadsNothing = op.op == UpdateType.patch && _uploadData(op).isEmpty;
      if (!uploadsNothing && await _setAsideIfWaiting(database, unit)) continue;
      final token = await _requireOwnerToken(ownerId);
      try {
        await _uploadOp(database, op, items, 'Bearer $token', ownerId);
      } on PostgrestException catch (e) {
        if (isNotEntitledError(e)) throw const NotEntitledException();
        if (!isPermanentError(e)) rethrow;
        await _requireOwnerToken(ownerId);
        await database.writeTransaction((tx) => _record(tx, unit, code: e.code, message: e.message));
        debugPrint('Upload rejected, skipped: ${op.table} ${op.id}: ${e.code} ${e.message}');
      } on _UnsupportedChange catch (e) {
        await database.writeTransaction((tx) => _record(tx, [op], message: e.message));
        debugPrint('Upload not supported, skipped: ${op.table} ${op.id}: ${e.message}');
      }
    }
  }

  /// The columns of [op] that upload.
  static Map<String, dynamic> _uploadData(CrudEntry op) {
    final local = localColumns[op.table] ?? const <String>{};
    return {
      for (final e in (op.opData ?? const <String, dynamic>{}).entries)
        if (!local.contains(e.key)) e.key: e.value,
    };
  }

  Future<void> _forgetRecorded(PowerSyncDatabase database, List<CrudEntry> ops) =>
      database.writeTransaction((tx) async {
        for (final op in ops) {
          await tx.execute('DELETE FROM upload_error WHERE crud_id = ?', [op.clientId]);
        }
      });

  /// Records [ops], unsent, if they need a new row the server does not have.
  Future<bool> _setAsideIfWaiting(PowerSyncDatabase database, List<CrudEntry> ops) =>
      database.writeTransaction((tx) async {
        final unsaved = await unsavedRows(tx);
        if (!ops.any((o) => referencedRows(o.table, o.op.toJson(), o.id, o.opData).any(unsaved.contains))) {
          return false;
        }
        await _record(tx, ops, waiting: true);
        return true;
      });

  /// Sends [op] with [authorization] instead of whatever session the client
  /// has when the request goes out.
  Future<void> _uploadOp(PowerSyncDatabase database, CrudEntry op, List<CrudEntry>? saleItems,
      String authorization, String ownerId) async {
    final data = _uploadData(op);
    final row = {...data, 'id': op.id};

    switch ((op.table, op.op)) {
      case ('business_profile', UpdateType.put):
        await client.rpc('create_shop', params: {'profile': row}).setHeader('Authorization', authorization);
      case ('business_profile', UpdateType.patch):
        if (data.isEmpty) return;
        await client.rpc('update_profile', params: {'profile': row}).setHeader('Authorization', authorization);
      case ('business_profile', UpdateType.delete):
        throw const _UnsupportedChange('A shop cannot be deleted');
      case ('sale', UpdateType.put):
        await client.rpc('record_sale', params: {
          'sale': row,
          'items': [for (final item in saleItems!) {...?item.opData, 'id': item.id}],
        }).setHeader('Authorization', authorization);
      case ('sale_item', UpdateType.put):
        throw const _UnsupportedChange('A sale item uploads only with its new sale (record_sale)');
      case ('stock_movement', UpdateType.put):
        await client.from('stock_movement').upsert(
          {for (final e in row.entries) if (e.key != 'created_by' || e.value != null) e.key: e.value},
          onConflict: 'id',
          ignoreDuplicates: true,
        ).setHeader('Authorization', authorization);
      case ('stock_movement', _):
        throw const _UnsupportedChange('Stock movements are never updated or deleted');
      case ('product', UpdateType.put):
        // Insert if absent, else update: an upsert also reads the existing
        // row's cost, which the server may hide from the API (cost prices are
        // the owner's).
        final List<dynamic> inserted = await client
            .from('product')
            .upsert(row, onConflict: 'id', ignoreDuplicates: true)
            .select('id')
            .setHeader('Authorization', authorization);
        if (inserted.isNotEmpty) return;
        final List<dynamic> changed = await client
            .from('product')
            .update(data)
            .eq('id', op.id)
            .select('id')
            .setHeader('Authorization', authorization);
        if (changed.isEmpty) await _checkAccess(op, authorization, ownerId);
      case (_, UpdateType.put):
        await client.from(op.table).upsert(row).setHeader('Authorization', authorization);
      case (_, UpdateType.patch):
        if (data.isEmpty) return;
        final List<dynamic> changed = await client
            .from(op.table)
            .update(data)
            .eq('id', op.id)
            .select('id')
            .setHeader('Authorization', authorization);
        if (changed.isEmpty) await _checkAccess(op, authorization, ownerId);
      case (_, UpdateType.delete):
        final List<dynamic> changed = await client
            .from(op.table)
            .delete()
            .eq('id', op.id)
            .select('id')
            .setHeader('Authorization', authorization);
        if (changed.isEmpty) await _checkAccess(op, authorization, ownerId);
    }
  }

  /// Called when an edit or removal changed no row online. Row-level security
  /// hides the rows of a shop the user is no longer a member of, so the server
  /// reports no error and the change would be lost unseen. If the change's shop
  /// (kept with it when it was queued) is not among the user's online shops,
  /// this throws a refusal (`42501`), so the change is recorded. Otherwise
  /// another device removed the row, and the change has nothing left to do.
  Future<void> _checkAccess(CrudEntry op, String authorization, String ownerId) async {
    final shop = op.previousValues?['profile_id'] ?? op.opData?['profile_id'];
    final List<dynamic> online = await client
        .from('shop_member')
        .select('profile_id')
        .eq('user_id', ownerId)
        .setHeader('Authorization', authorization);
    final shops = {for (final r in online) (r as Map)['profile_id']};
    if (shop != null ? shops.contains(shop) : shops.isNotEmpty) return;
    throw const PostgrestException(message: 'You no longer have access to this shop', code: '42501');
  }

  /// Tables whose rows have a name.
  static const _namedTables = {'business_profile', 'product', 'customer', 'supplier'};

  /// The name to show for [op]'s row: its own, a stock change's product's, or
  /// a variant's (see [_variantLabel]). A change sent again carries its earlier
  /// label as metadata, for when the rows no longer tell.
  Future<String?> _label(SqliteWriteContext tx, CrudEntry op) async {
    if (op.table == 'product_variant') return _variantLabel(tx, op);
    final productId = op.opData?['product_id'];
    final (table, id) = op.table == 'stock_movement' && productId != null
        ? ('product', productId as String)
        : (op.table, op.id);
    return (_namedTables.contains(table) ? await _name(tx, table, id) : null) ?? op.metadata;
  }

  Future<String?> _name(SqliteWriteContext tx, String table, String id) async =>
      (await tx.getOptional('SELECT name FROM $table WHERE id = ?', [id]))?['name'] as String?;

  /// The product's name with the variant's size and colour, as far as they are
  /// known. A removed variant has left its table, so the queued change tells
  /// what it was.
  Future<String?> _variantLabel(SqliteWriteContext tx, CrudEntry op) async {
    final row = await tx.getOptional('SELECT product_id, size, color FROM product_variant WHERE id = ?', [op.id]);
    final Map<String, dynamic> variant = row ?? {...?op.previousValues, ...?op.opData};
    final productId = variant['product_id'] as String?;
    final product = productId == null ? null : await _name(tx, 'product', productId);
    final sizeAndColor = ProductVariant(
      id: op.id,
      productId: productId ?? '',
      profileId: '',
      size: variant['size'] as String?,
      color: variant['color'] as String?,
    ).displayName;
    final parts = [?product, if (sizeAndColor.isNotEmpty) sizeAndColor];
    final label = parts.isEmpty ? null : parts.join(', ');
    final full = product != null && (row != null || op.previousValues != null || op.op == UpdateType.put);
    return full ? label : op.metadata ?? label;
  }

  Future<void> _record(SqliteWriteContext tx, List<CrudEntry> ops,
      {String? code, String? message, bool waiting = false}) async {
    final now = toDbTime(DateTime.now());
    for (final op in ops) {
      final label = await _label(tx, op);
      await tx.execute(
        'INSERT INTO upload_error (id, table_name, op, row_id, data, code, message, created_at, '
        'crud_id, waiting, label) VALUES (uuid(), ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          op.table,
          op.op.toJson(),
          op.id,
          op.opData == null ? null : jsonEncode(op.opData),
          code,
          message,
          now,
          op.clientId,
          waiting ? 1 : 0,
          label,
        ],
      );
    }
  }

  /// Whether the server rejected a change for good, so retrying cannot help.
  /// These are the SQLSTATE classes the server functions use (see
  /// supabase/README.md, "Server functions"): 42501 (not a member/owner),
  /// class 22 (bad argument, e.g. 22023) and class 23 (constraint, e.g.
  /// 23514 currency fixed or CHECK, 23505 unique, 23503 foreign key).
  /// Anything else, such as a timeout, an expired token or a subscription
  /// that is not in force ([isNotEntitledError]), is retried.
  static bool isPermanentError(PostgrestException e) {
    final code = e.code ?? '';
    return code == '42501' || code.startsWith('22') || code.startsWith('23');
  }

  /// Whether the server refused a change because the shop's subscription is
  /// not in force: SQLSTATE `PT402`, hint `not_entitled` (see
  /// supabase/README.md, "Subscription entitlement").
  static bool isNotEntitledError(PostgrestException e) => e.code == 'PT402' || e.hint == 'not_entitled';
}

/// A local change the server contract has no way to upload.
class _UnsupportedChange implements Exception {
  final String message;
  const _UnsupportedChange(this.message);
}
