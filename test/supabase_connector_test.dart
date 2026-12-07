import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:busybuddy/core/auth/auth_repository.dart';
import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/supabase_connector.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/models/models.dart';

import 'test_db.dart';

const profile = BusinessProfile(id: 'profile-1', name: 'Shop', type: BusinessType.shoes);
const plain = Product(id: 'product-1', profileId: 'profile-1', name: 'Laces', priceMinor: 9999, stockQty: 10);
const shoe = Product(id: 'product-2', profileId: 'profile-1', name: 'Sneaker', priceMinor: 5000);
const variant = ProductVariant(id: 'variant-1', productId: 'product-2', profileId: 'profile-1', size: '42', stockQty: 5);

/// One request the connector sent to the fake Supabase server.
class Sent {
  final String method;
  final String path;
  final Map<String, String> query;
  final String prefer;
  final Object? body;
  final String? authorization;
  Sent(http.Request r)
      : method = r.method,
        path = r.url.path.replaceFirst('/rest/v1/', ''),
        query = r.url.queryParameters,
        prefer = r.headers['Prefer'] ?? r.headers['prefer'] ?? '',
        authorization = r.headers['Authorization'],
        body = r.body.isEmpty ? null : jsonDecode(r.body);

  @override
  String toString() => '$method $path $query $body';
}

/// A Supabase server that records requests. [reply] can return an error
/// (or throw, for a network error); null means success. [rows] gives the rows
/// a successful table request returns: by default an insert adds its row, an
/// edit or removal matches its row, and the user is a member of [profile].
class FakeSupabase {
  final sent = <Sent>[];
  ({String code, int status})? Function(Sent request) reply = (_) => null;

  /// The powersync-token Edge Function's answer: by default a token, with
  /// every shop of the user entitled.
  ({int status, Object body}) Function(Sent request) tokenFunction = (_) => (
        status: 200,
        body: {'token': 'powersync-token', 'expires_at': 2000000000, 'not_entitled': <String>[]},
      );
  List<Map<String, Object?>> Function(Sent request) rows = (s) => switch (s.path) {
        'shop_member' => [
            {'profile_id': profile.id},
          ],
        _ when s.method == 'POST' && s.body is Map => [
            {'id': (s.body as Map)['id']},
          ],
        _ => [
            if (s.query['id'] case final id?) {'id': id.replaceFirst('eq.', '')},
          ],
      };

  late final client = SupabaseClient(
    'http://supabase.test',
    'anon-key',
    httpClient: MockClient((request) async {
      final s = Sent(request);
      sent.add(s);
      if (s.path.startsWith('/functions/v1/')) {
        final answer = tokenFunction(s);
        return http.Response(jsonEncode(answer.body), answer.status,
            request: request, headers: {'content-type': 'application/json'});
      }
      final error = reply(s);
      if (error != null) {
        return http.Response(jsonEncode({'code': error.code, 'message': 'rejected ${error.code}'}), error.status,
            request: request, headers: {'content-type': 'application/json'});
      }
      final body = s.path.startsWith('rpc/')
          ? '{}'
          : s.method == 'GET' || s.prefer.contains('return=representation')
              ? jsonEncode(rows(s))
              : '';
      return http.Response(body, 200, request: request, headers: {'content-type': 'application/json'});
    }),
    authOptions: const AuthClientOptions(autoRefreshToken: false),
  );

  List<Sent> to(String path) => sent.where((s) => s.path == path).toList();
}

/// A signed-in session whose token does not expire during the test.
Future<void> signIn(SupabaseClient client, {String userId = '00000000-0000-0000-0000-000000000001'}) async {
  String b64(Map<String, Object> m) => base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000;
  final token = '${b64({'alg': 'HS256', 'typ': 'JWT'})}.${b64({'sub': userId, 'exp': exp, 'role': 'authenticated'})}.sig';
  await client.auth.setInitialSession(jsonEncode({
    'access_token': token,
    'token_type': 'bearer',
    'expires_in': 3600,
    'expires_at': exp,
    'refresh_token': 'refresh',
    'user': {
      'id': userId,
      'aud': 'authenticated',
      'app_metadata': <String, Object>{},
      'user_metadata': <String, Object>{},
      'created_at': '2026-11-01T00:00:00Z',
    },
  }));
}

Future<void> sell(Product p, {String saleId = 'sale-1', String? variantId, int qty = 1}) => SaleDao().recordSale(
      Sale(id: saleId, profileId: profile.id, createdAt: DateTime.now(), totalMinor: qty * p.priceMinor),
      [
        SaleItem(
          id: '$saleId-item',
          saleId: saleId,
          profileId: profile.id,
          productId: p.id,
          productName: p.name,
          variantId: variantId,
          qty: qty,
          unitPriceMinor: p.priceMinor,
        ),
      ],
    );

void main() {
  useTestDatabase();

  late FakeSupabase server;
  late SupabaseConnector connector;

  Future<void> upload() async => connector.uploadData(await DatabaseHelper().database);
  Future<bool> queueEmpty() async => await (await DatabaseHelper().database).getNextCrudTransaction() == null;

  setUp(() async {
    server = FakeSupabase();
    connector = SupabaseConnector(server.client, powerSyncUrl: 'http://powersync.test');
    await signIn(server.client);
    await BusinessProfileDao().insert(profile);
    await ProductDao().insert(plain);
    await ProductDao().saveWithVariants(shoe, isNew: true, variants: [variant]);
  });

  group('sync token', () {
    final checks = <SubscriptionCheck>[];
    setUp(() {
      checks.clear();
      connector.onSubscriptionCheck = checks.add;
    });

    test('credentials come from the powersync-token function, for the Supabase session', () async {
      final credentials = (await connector.fetchCredentials())!;
      expect(credentials.endpoint, 'http://powersync.test');
      expect(credentials.userId, '00000000-0000-0000-0000-000000000001');
      expect(credentials.token, 'powersync-token');
      expect(credentials.expiresAt, DateTime.fromMillisecondsSinceEpoch(2000000000 * 1000));
      final call = server.to('/functions/v1/powersync-token').single;
      expect(call.method, 'POST');
      expect(call.authorization, 'Bearer ${server.client.auth.currentSession!.accessToken}');
      expect(checks, [SubscriptionCheck.entitled], reason: 'every shop entitled: a lapse is cleared');

      final signedOut = SupabaseConnector(FakeSupabase().client, powerSyncUrl: 'http://powersync.test');
      expect(await signedOut.fetchCredentials(), isNull);
    });

    test('a token with a lapsed shop of the user reports nothing', () async {
      server.tokenFunction = (_) => (
            status: 200,
            body: {'token': 't', 'expires_at': 2000000000, 'not_entitled': ['other-shop']},
          );
      expect((await connector.fetchCredentials())!.token, 't');
      expect(checks, isEmpty);
    });

    test('refused for the subscription: a typed error, reported as lapsed', () async {
      server.tokenFunction = (_) => (status: 402, body: {'reason': 'not_entitled', 'not_entitled': ['profile-1']});
      await expectLater(connector.fetchCredentials(), throwsA(isA<NotEntitledException>()));
      expect(checks, [SubscriptionCheck.lapsed]);
    });

    test('a backend without the function or its key yet syncs with the Supabase token', () async {
      for (final answer in [
        (status: 404, body: {'code': 'NOT_FOUND', 'message': 'Requested function was not found'}),
        (status: 500, body: {'reason': 'not_configured'}),
      ]) {
        server.tokenFunction = (_) => answer;
        final credentials = (await connector.fetchCredentials())!;
        expect(credentials.token, server.client.auth.currentSession!.accessToken, reason: '${answer.status}');
        expect(credentials.userId, '00000000-0000-0000-0000-000000000001');
      }
      expect(checks, isEmpty);
    });

    test('any other failure is rethrown for PowerSync to retry, and says nothing of the subscription', () async {
      for (final status in [401, 500, 503]) {
        server.tokenFunction = (_) => (status: status, body: {'reason': 'unavailable'});
        await expectLater(connector.fetchCredentials(), throwsA(isA<FunctionException>()), reason: '$status');
      }
      expect(checks, isEmpty);
    });
  });

  test('a change refused for the subscription stays queued and is not filed as refused', () async {
    final checks = <SubscriptionCheck>[];
    connector.onSubscriptionCheck = checks.add;
    server.reply = (s) => s.path == 'rpc/create_shop' ? (code: 'PT402', status: 402) : null;

    await expectLater(upload(), throwsA(isA<NotEntitledException>()));
    expect(checks, isEmpty, reason: 'only a refused token lapses the device');
    expect(await (await DatabaseHelper().database).getAll('SELECT * FROM upload_error'), isEmpty);
    expect(await queueEmpty(), isFalse, reason: 'the shop waits in the queue');
    expect(SupabaseConnector.isPermanentError(const PostgrestException(message: 'm', code: 'PT402')), isFalse);

    // Renewed: the same change uploads.
    server.reply = (_) => null;
    await upload();
    expect(await queueEmpty(), isTrue);
  });

  test('a new shop uploads through create_shop, without local-only columns', () async {
    await upload();

    final call = server.to('rpc/create_shop').single;
    final sent = (call.body as Map)['profile'] as Map;
    expect(sent['id'], profile.id);
    expect(sent['type'], 'shoes');
    expect(sent.containsKey('google_account_id'), isFalse);
    expect(server.to('business_profile'), isEmpty);
  });

  test('a sale uploads as one record_sale call, with no separate stock upload', () async {
    await upload();
    server.sent.clear();

    await sell(plain, qty: 2);
    await sell(shoe, saleId: 'sale-2', variantId: variant.id);
    await upload();

    expect(server.sent.map((s) => s.path), ['rpc/record_sale', 'rpc/record_sale']);
    final body = server.sent.first.body as Map;
    expect((body['sale'] as Map)['id'], 'sale-1');
    expect((body['sale'] as Map)['profile_id'], profile.id);
    final items = body['items'] as List;
    expect(items.single['id'], 'sale-1-item');
    expect(items.single['qty'], 2);
    expect(items.single['product_id'], plain.id);
    expect(await queueEmpty(), isTrue);
  });

  test('stock movements upload as inserts that ignore an existing id', () async {
    await upload();

    final inserts = server.to('stock_movement');
    expect(inserts.map((s) => ((s.body as Map)['product_id'], (s.body as Map)['delta'])), [
      (plain.id, 10),
      (shoe.id, 5),
    ]);
    for (final s in inserts) {
      expect(s.method, 'POST');
      expect(s.prefer, contains('resolution=ignore-duplicates'));
      expect(s.query['on_conflict'], 'id');
      expect((s.body as Map).containsKey('created_by'), isFalse);
    }
    // A product uploads before its opening stock.
    final paths = server.sent.map((s) => s.path).toList();
    expect(paths.indexOf('product'), lessThan(paths.indexOf('stock_movement')));
  });

  test('stock_qty is never uploaded', () async {
    await sell(plain, qty: 2);
    await ProductDao().updateStock(plain.id, 20);
    await ProductDao().saveWithVariants(shoe.copyWith(name: 'Sneaker 2'), isNew: false,
        variants: [variant.copyWith(stockQty: 9)]);
    await upload();

    for (final s in server.sent) {
      expect(jsonEncode(s.body), isNot(contains('stock_qty')), reason: '$s');
    }
    // The stock-only changes left nothing to send for the product rows
    // beyond their inserts and the rename.
    expect(server.to('product').map((s) => s.method), ['POST', 'POST', 'PATCH']);
    expect(server.to('stock_movement'), hasLength(4));
    expect(await queueEmpty(), isTrue);
  });

  test('a new product uploads as an insert that ignores an existing id, then an update if it existed', () async {
    await upload();

    final inserts = server.to('product');
    expect(inserts.map((s) => (s.method, (s.body as Map)['id'])), [('POST', plain.id), ('POST', shoe.id)]);
    for (final s in inserts) {
      expect(s.prefer, contains('resolution=ignore-duplicates'));
      expect(s.query['on_conflict'], 'id');
      expect((s.body as Map)['price_minor'], isNotNull);
    }

    // A product the server already has (a retried upload, say): the insert
    // adds nothing, so the row is sent as an update.
    server.sent.clear();
    server.rows = (s) => s.method == 'POST' ? [] : [{'id': plain.id}];
    await (await DatabaseHelper().database).execute(
        'INSERT OR REPLACE INTO product (id, profile_id, name, price_minor, cost_price_minor, stock_qty, archived) '
        'VALUES (?, ?, ?, ?, ?, ?, 0)',
        [plain.id, profile.id, 'Laces', 12000, 300, 10]);
    await upload();

    expect(server.to('product').map((s) => s.method), ['POST', 'PATCH']);
    final update = server.to('product').last;
    expect(update.query['id'], 'eq.${plain.id}');
    expect((update.body as Map)['price_minor'], 12000);
    expect((update.body as Map).containsKey('stock_qty'), isFalse);
    expect(await queueEmpty(), isTrue);
    expect(await (await DatabaseHelper().database).getAll('SELECT * FROM upload_error'), isEmpty);
  });

  test('changes the server refuses to staff, queued by an older app, are recorded as not saved online', () async {
    final db = await DatabaseHelper().database;
    await db.execute(
        "INSERT INTO expense (id, profile_id, amount_minor, date, created_at) "
        "VALUES ('expense-1', ?, 500, '2026-11-22', ?)",
        [profile.id, '2026-11-22T09:00:00.000Z']);
    await sell(plain);
    await upload();
    server.sent.clear();
    // What older builds could queue, and the server now refuses for staff
    // with 42501 (supabase/migrations/20261204000000_staff_permissions.sql).
    await db.execute("UPDATE sale SET total_minor = 1 WHERE id = 'sale-1'");
    await db.execute("DELETE FROM sale_item WHERE id = 'sale-1-item'");
    await db.execute("DELETE FROM expense WHERE id = 'expense-1'");
    await db.execute('DELETE FROM product WHERE id = ?', [shoe.id]);
    await CustomerDao().insert(const Customer(id: 'customer-1', profileId: 'profile-1', name: 'Asha'));
    server.reply = (s) => s.method == 'PATCH' || s.method == 'DELETE' ? (code: '42501', status: 403) : null;

    await upload();

    expect(await queueEmpty(), isTrue);
    final errors = await db.getAll('SELECT table_name, op, row_id, code FROM upload_error ORDER BY table_name');
    expect(errors.map((e) => (e['table_name'], e['op'], e['row_id'], e['code'])), [
      ('expense', 'DELETE', 'expense-1', '42501'),
      ('product', 'DELETE', shoe.id, '42501'),
      ('sale', 'PATCH', 'sale-1', '42501'),
      ('sale_item', 'DELETE', 'sale-1-item', '42501'),
    ]);
    // A later change still uploads.
    expect(server.to('customer').single.method, 'POST');
  });

  test('a permanent error is recorded and does not block later changes', () async {
    await upload();
    server.sent.clear();
    await sell(plain, saleId: 'bad');
    await sell(plain, saleId: 'good');
    server.reply = (s) => s.path == 'rpc/record_sale' && ((s.body as Map)['sale'] as Map)['id'] == 'bad'
        ? (code: '23503', status: 409)
        : null;

    await upload();

    expect(server.to('rpc/record_sale').map((s) => ((s.body as Map)['sale'] as Map)['id']), ['bad', 'good']);
    expect(await queueEmpty(), isTrue);
    final errors = await (await DatabaseHelper().database).getAll('SELECT * FROM upload_error ORDER BY table_name');
    expect(errors.map((e) => (e['table_name'], e['row_id'], e['code'])), [
      ('sale', 'bad', '23503'),
      ('sale_item', 'bad-item', '23503'),
    ]);
  });

  group('the user lost access to the shop', () {
    const userId = '00000000-0000-0000-0000-000000000001';
    const customer = Customer(id: 'customer-1', profileId: 'profile-1', name: 'Asha');

    setUp(() async {
      // As synced: the membership and a customer the server has.
      await (await DatabaseHelper().database).execute(
          'INSERT INTO shop_member (id, profile_id, user_id, role) VALUES (?, ?, ?, ?)',
          ['${profile.id}:$userId', profile.id, userId, 'staff']);
      await CustomerDao().insert(customer);
      await upload();
      server.sent.clear();
      await ProductDao().update(plain.copyWith(name: 'Long laces'), plain.id);
      await CustomerDao().delete(customer.id);
      // Row-level security hides the shop's rows: an edit or removal matches none.
      server.rows = (s) => [];
    });

    test('an edit and a removal that change nothing online are recorded as refused', () async {
      await upload();

      expect(await queueEmpty(), isTrue);
      final errors = await (await DatabaseHelper().database)
          .getAll('SELECT table_name, op, row_id, code FROM upload_error ORDER BY table_name');
      expect(errors.map((e) => (e['table_name'], e['op'], e['row_id'], e['code'])), [
        ('customer', 'DELETE', customer.id, '42501'),
        ('product', 'PATCH', plain.id, '42501'),
      ]);
    });

    test('an edit and a removal queued before the shop was dropped from the device are refused', () async {
      await (await DatabaseHelper().database).execute('DELETE FROM ps_data__shop_member');
      server.rows = (s) => [];

      await upload();

      expect(await queueEmpty(), isTrue);
      final errors = await (await DatabaseHelper().database)
          .getAll('SELECT table_name, op, code FROM upload_error ORDER BY table_name');
      expect(errors.map((e) => (e['table_name'], e['op'], e['code'])), [
        ('customer', 'DELETE', '42501'),
        ('product', 'PATCH', '42501'),
      ]);
    });

    test('an edit and a removal of a shop the user lost are refused although another shop remains', () async {
      await (await DatabaseHelper().database).execute('DELETE FROM ps_data__shop_member');
      server.rows = (s) => s.path == 'shop_member' ? [{'profile_id': 'profile-b'}] : [];

      await upload();

      expect(await queueEmpty(), isTrue);
      final errors = await (await DatabaseHelper().database)
          .getAll('SELECT table_name, op, code FROM upload_error ORDER BY table_name');
      expect(errors.map((e) => (e['table_name'], e['op'], e['code'])), [
        ('customer', 'DELETE', '42501'),
        ('product', 'PATCH', '42501'),
      ]);
    });

    test('a member whose row another device removed records nothing', () async {
      server.rows = (s) => s.path == 'shop_member' ? [{'profile_id': profile.id}] : [];

      await upload();

      expect(await queueEmpty(), isTrue);
      expect(await (await DatabaseHelper().database).getAll('SELECT * FROM upload_error'), isEmpty);
    });
  });

  test('a network or server error keeps the change queued for a retry', () async {
    server.reply = (s) => s.path == 'rpc/create_shop' ? throw http.ClientException('offline') : null;
    await expectLater(upload(), throwsA(isA<http.ClientException>()));
    expect(await queueEmpty(), isFalse);

    server.reply = (s) => s.path == 'rpc/create_shop' ? (code: '57014', status: 500) : null;
    await expectLater(upload(), throwsA(isA<PostgrestException>()));
    expect(await queueEmpty(), isFalse);

    server.reply = (_) => null;
    await upload();
    expect(await queueEmpty(), isTrue);
    expect(await (await DatabaseHelper().database).getAll('SELECT * FROM upload_error'), isEmpty);
  });

  test('without a session nothing uploads and the queue is kept', () async {
    await server.client.auth.signOut();

    await expectLater(upload(), throwsStateError);
    expect(server.to('rpc/create_shop'), isEmpty);
    expect(await queueEmpty(), isFalse);
  });

  group('the session changes while the queue uploads', () {
    const saleIds = ['sale-1', 'sale-2', 'sale-3'];
    late String ownerAuthorization;

    Future<List<Map<String, Object?>>> uploadErrors() async =>
        (await DatabaseHelper().database).getAll('SELECT * FROM upload_error');

    /// Refuses every data request that does not carry the owner's token, as
    /// the server does, and runs [change] while the first sale is answered.
    void whileFirstSaleUploads(void Function() change) {
      var changed = false;
      server.reply = (s) {
        if (s.path.startsWith('/auth/')) return null;
        if (s.authorization != ownerAuthorization) return (code: '42501', status: 401);
        if (!changed && s.path == 'rpc/record_sale') {
          changed = true;
          change();
        }
        return null;
      };
    }

    setUp(() async {
      ownerAuthorization = 'Bearer ${server.client.auth.currentSession!.accessToken}';
      await upload();
      server.sent.clear();
      for (final id in saleIds) {
        await sell(plain, saleId: id);
      }
    });

    /// The owner signs in again and the rest uploads, each sale once.
    Future<void> ownerFinishesTheUpload() async {
      await signIn(server.client);
      ownerAuthorization = 'Bearer ${server.client.auth.currentSession!.accessToken}';
      server.reply = (_) => null;
      await upload();
      expect(await queueEmpty(), isTrue);
      expect(await uploadErrors(), isEmpty);
    }

    test('a session lost mid-upload keeps the remaining sales queued', () async {
      whileFirstSaleUploads(() => unawaited(server.client.auth.signOut()));

      await expectLater(upload(), throwsStateError);

      expect(await uploadErrors(), isEmpty);
      expect(await queueEmpty(), isFalse);
      expect(server.to('rpc/record_sale'), hasLength(1));
      await ownerFinishesTheUpload();
      // Every sale reached the server. The first one's transaction had not
      // completed, so it goes again: record_sale is idempotent.
      expect(server.to('rpc/record_sale').map((s) => ((s.body as Map)['sale'] as Map)['id']),
          ['sale-1', ...saleIds]);
    });

    test('nothing uploads under another account that signs in mid-upload', () async {
      whileFirstSaleUploads(() => unawaited(signIn(server.client, userId: 'user-2')));

      await expectLater(upload(), throwsStateError);

      expect(server.to('rpc/record_sale'), hasLength(1));
      expect(await uploadErrors(), isEmpty);
      await ownerFinishesTheUpload();
    });

    test('a refusal that arrives after the session is gone keeps the change queued', () async {
      server.reply = (s) {
        if (s.path != 'rpc/record_sale') return null;
        unawaited(server.client.auth.signOut());
        return (code: '42501', status: 403);
      };

      await expectLater(upload(), throwsStateError);

      expect(await uploadErrors(), isEmpty);
      await ownerFinishesTheUpload();
    });
  });

  test('a session ending on its own keeps local data and queued uploads', () async {
    final sync = SyncSession(server.client, connector);
    await server.client.auth.signOut();
    await Future<void>.delayed(Duration.zero);
    await sync.idle;

    expect(await ProductDao().getById('product-1'), isNotNull);
    expect(await queueEmpty(), isFalse);
  });

  test('a refresh failing because the backend is unreachable raises no unhandled error', () async {
    final unhandled = <Object>[];
    await runZonedGuarded(() async {
      final sync = SyncSession(server.client, connector);
      await sync.idle;
      server.reply = (_) => throw http.ClientException('Connection refused');
      await expectLater(server.client.auth.refreshSession(), throwsA(isA<AuthRetryableFetchException>()));
      await Future<void>.delayed(Duration.zero);
      await sync.idle;
    }, (e, _) => unhandled.add(e));

    expect(unhandled, isEmpty);
    expect(server.client.auth.currentSession, isNotNull);
    expect(await ProductDao().getById('product-1'), isNotNull);
  });

  test('a refresh rejected as a revoked session still signs out and keeps local data', () async {
    final unhandled = <Object>[];
    await runZonedGuarded(() async {
      final sync = SyncSession(server.client, connector);
      await sync.idle;
      server.reply = (_) => (code: 'refresh_token_not_found', status: 400);
      await expectLater(server.client.auth.refreshSession(), throwsA(isA<AuthException>()));
      await Future<void>.delayed(Duration.zero);
      await sync.idle;
    }, (e, _) => unhandled.add(e));

    expect(unhandled, isEmpty);
    expect(server.client.auth.currentSession, isNull);
    expect(await ProductDao().getById('product-1'), isNotNull);
    expect(await queueEmpty(), isFalse);
  });

  test('signing out clears local data and queued uploads', () async {
    final sync = SyncSession(server.client, connector);
    await SupabaseAuthRepository(server.client, sync: sync).signOut();

    expect(await ProductDao().getById('product-1'), isNull);
    expect(await queueEmpty(), isTrue);
  });

  test('signing out throws when the local data could not be cleared', () async {
    final repo = SupabaseAuthRepository(server.client,
        sync: SyncSession(server.client, connector), clearLocalData: () async => throw StateError('disk'));
    await expectLater(repo.signOut(), throwsA(isA<AuthFailure>()));
  });

  group('another account signs in on the same device', () {
    const owner = '00000000-0000-0000-0000-000000000001';
    var connects = 0;

    Future<SyncSession> session() async {
      connects = 0;
      final sync = SyncSession(server.client, connector, connectDatabase: () async => connects++);
      await sync.init();
      return sync;
    }

    Future<void> signInAs(String userId, String email) async {
      String b64(Map<String, Object> m) => base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
      final exp = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000;
      final token = '${b64({'alg': 'HS256', 'typ': 'JWT'})}.${b64({'sub': userId, 'exp': exp, 'role': 'authenticated'})}.sig';
      await server.client.auth.setInitialSession(jsonEncode({
        'access_token': token,
        'token_type': 'bearer',
        'expires_in': 3600,
        'expires_at': exp,
        'refresh_token': 'refresh',
        'user': {
          'id': userId,
          'email': email,
          'aud': 'authenticated',
          'app_metadata': <String, Object>{},
          'user_metadata': <String, Object>{},
          'created_at': '2026-11-01T00:00:00Z',
        },
      }));
    }

    Future<String?> storedOwner() async => (await LocalOwner.read(await DatabaseHelper().database))?.userId;

    test('the first sign-in claims the data and connects', () async {
      final sync = await session();
      await sync.idle;
      expect(await storedOwner(), owner);
      expect(sync.conflict, isNull);
      expect(connects, 1);
    });

    test('the same account keeps its data and queue', () async {
      final sync = await session();
      await sync.init();
      expect(sync.conflict, isNull);
      expect(await ProductDao().getById('product-1'), isNotNull);
      expect(await queueEmpty(), isFalse);
    });

    test('a failing startup check does not throw, so the app still starts signed out', () async {
      final sync = SyncSession(server.client, connector, connectDatabase: () async => throw StateError('disk full'));
      final users = <String?>[];
      sync.userChanges.listen(users.add);

      await sync.init();
      await sync.idle;

      expect(users, [null]);
      expect(sync.conflict, isNull);
    });

    test('an empty queue clears the old data for the new account', () async {
      final sync = await session();
      await upload();
      expect(await queueEmpty(), isTrue);

      await signInAs('user-2', 'two@example.com');
      await sync.init();

      expect(sync.conflict, isNull);
      expect(await ProductDao().getById('product-1'), isNull);
      expect(await BusinessProfileDao().getActiveProfile(userId: 'user-2'), isNull);
      expect(await storedOwner(), 'user-2');
      expect(connects, 2);
    });

    test('unsynced changes block the new account and are kept', () async {
      final sync = await session();
      await BusinessProfileDao().getActiveProfile(userId: owner);
      await signInAs('user-2', 'two@example.com');
      await sync.init();

      expect(sync.conflict, isNotNull);
      expect(await storedOwner(), owner);
      expect(await ProductDao().getById('product-1'), isNotNull);
      expect(await queueEmpty(), isFalse);
      expect(connects, 1);
      // The new account never sees the previous account's shop.
      expect(await BusinessProfileDao().getActiveProfile(userId: 'user-2'), isNull);
    });

    test('queued changes never upload under another account', () async {
      final sync = await session();
      await signInAs('user-2', 'two@example.com');
      await sync.init();

      await expectLater(upload(), throwsStateError);
      expect(server.sent, isEmpty);
      expect(await queueEmpty(), isFalse);
    });

    test('discarding clears the data and continues as the new account', () async {
      final sync = await session();
      await signInAs('user-2', 'two@example.com');
      await sync.init();
      await sync.discardPendingChanges();

      expect(sync.conflict, isNull);
      expect(await ProductDao().getById('product-1'), isNull);
      expect(await queueEmpty(), isTrue);
      expect(await storedOwner(), 'user-2');
      expect(connects, 2);
    });

    test('going back signs the new account out and keeps the changes', () async {
      final sync = await session();
      await signInAs('user-2', 'two@example.com');
      await sync.init();
      await sync.leaveForPreviousAccount();
      await sync.idle;

      expect(sync.conflict, isNull);
      expect(server.client.auth.currentSession, isNull);
      expect(await queueEmpty(), isFalse);

      // The previous account signs in again and uploads them.
      await signInAs(owner, 'one@example.com');
      await sync.init();
      expect(sync.conflict, isNull);
      await upload();
      expect(server.to('rpc/create_shop'), hasLength(1));
    });
  });
}
