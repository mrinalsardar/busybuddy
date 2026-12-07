import 'package:busybuddy/core/dao/business_profile_dao.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/supabase_connector.dart';
import 'package:busybuddy/core/db/sync_session.dart';
import 'package:busybuddy/core/db/write_guard.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/license/screens/license_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:powersync/powersync.dart' show PowerSyncDatabase;

import 'supabase_connector_test.dart' show FakeSupabase, signIn;
import 'test_db.dart';

/// The server refuses sync and changes of a shop whose subscription is not in
/// force: the device records the lapse, stops syncing and keeps its data; the
/// owner's device goes read-only after the grace period, a staff device at once.
final _t0 = DateTime.utc(2026, 12, 1, 9);

LicenseStatus _status(LicenseKind kind, {DateTime? lapsedAt, int day = 0}) => LicenseStatus(
      kind: kind,
      trialEndsAt: _t0.add(trialLength),
      now: _t0.add(Duration(days: day)),
      signedIn: true,
      lapsedAt: lapsedAt,
    );

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseStatus status) : super(AsyncValue.data(status));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile() : super(const AsyncValue.data(null));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _shop = BusinessProfile(id: 'profile-1', name: 'Shop', type: BusinessType.general);

void main() {
  tearDown(() => WriteGuard.allowed = true);

  group('lapse rules', () {
    test('no lapse: as before', () {
      expect(_status(LicenseKind.none).canWrite, isTrue);
      expect(_status(LicenseKind.staff).canWrite, isTrue);
      expect(_status(LicenseKind.none).subscriptionLapsed, isFalse);
    });

    test("the owner's device keeps recording through the grace period, then is read-only", () {
      final lapsed = _t0;
      expect(_status(LicenseKind.none, lapsedAt: lapsed).subscriptionLapsed, isTrue);
      expect(_status(LicenseKind.none, lapsedAt: lapsed, day: 6).canWrite, isTrue);
      expect(_status(LicenseKind.none, lapsedAt: lapsed, day: 6).lapseGraceEndsAt, _t0.add(subscriptionGracePeriod));
      expect(_status(LicenseKind.none, lapsedAt: lapsed, day: 7).canWrite, isFalse);
      expect(_status(LicenseKind.subscription, lapsedAt: lapsed, day: 7).canWrite, isFalse);
    });

    test('a staff device is read-only at once', () {
      expect(_status(LicenseKind.staff, lapsedAt: _t0).canWrite, isFalse);
      expect(_status(LicenseKind.staff, lapsedAt: _t0).lapseReadOnly, isTrue);
    });
  });

  group('sync session', () {
    useTestDatabase();

    late FakeSupabase server;
    late SupabaseConnector connector;
    late SyncSession sync;
    var connects = 0;
    var disconnects = 0;
    var now = _t0;

    Future<PowerSyncDatabase> db() => DatabaseHelper().database;
    Future<LicenseState?> license() async => LicenseStore.read(await db());

    setUp(() async {
      server = FakeSupabase();
      connector = SupabaseConnector(server.client, powerSyncUrl: 'http://powersync.test');
      connects = 0;
      disconnects = 0;
      now = _t0;
      await BusinessProfileDao().insert(_shop);
      await signIn(server.client);
      await LicenseStore.load(await db(), _t0, signedIn: true);
      sync = SyncSession(server.client, connector,
          connectDatabase: () async => connects++, disconnectDatabase: () async => disconnects++, clock: () => now);
      await sync.init();
      await sync.idle;
      expect(connects, 1);
    });

    test('a refused sync token records the lapse and stops syncing; the data stays', () async {
      server.tokenFunction = (_) => (status: 402, body: {'reason': 'not_entitled'});
      await expectLater(connector.fetchCredentials(), throwsA(isA<NotEntitledException>()));
      await sync.idle;

      expect((await license())!.lapsedAt, _t0);
      expect(disconnects, 1);
      expect(await BusinessProfileDao().getById(_shop.id), isNotNull);
      expect(await (await db()).getNextCrudTransaction(), isNotNull, reason: 'queued changes stay');

      // PowerSync may ask again before it stops: the lapse keeps its first time.
      now = _t0.add(const Duration(days: 2));
      await expectLater(connector.fetchCredentials(), throwsA(isA<NotEntitledException>()));
      await sync.idle;
      expect((await license())!.lapsedAt, _t0);
      expect(disconnects, 1, reason: 'already stopped');
    });

    test('a change refused at upload does not lapse the device or stop syncing', () async {
      server.tokenFunction = (_) => (status: 200, body: {'token': 't', 'expires_at': 2000000000, 'not_entitled': ['other-shop']});
      await connector.fetchCredentials();
      server.reply = (s) => s.path == 'rpc/create_shop' ? (code: 'PT402', status: 402) : null;
      await expectLater(connector.uploadData(await db()), throwsA(isA<NotEntitledException>()));
      await sync.idle;
      expect((await license())!.lapsedAt, isNull);
      expect(disconnects, 0);
      expect(await (await db()).getNextCrudTransaction(), isNotNull, reason: 'the change stays queued');
    });

    test('the next auth event tries again; a token with every shop entitled clears the lapse', () async {
      server.tokenFunction = (_) => (status: 402, body: {'reason': 'not_entitled'});
      await expectLater(connector.fetchCredentials(), throwsA(isA<NotEntitledException>()));
      await sync.idle;

      await sync.init();
      await sync.idle;
      expect(connects, 2, reason: 'not stuck disconnected');

      server.tokenFunction = (_) => (status: 200, body: {'token': 't', 'expires_at': 2000000000, 'not_entitled': []});
      await connector.fetchCredentials();
      await sync.idle;
      expect((await license())!.lapsedAt, isNull);
    });

    test('the license follows the lapse: read-only once the grace period is over', () async {
      var clock = _t0;
      final notifier = LicenseNotifier(signedIn: () => true, clock: () => clock, allowOverride: false);
      addTearDown(notifier.dispose);
      Future<LicenseStatus> status() async {
        await notifier.refresh();
        return notifier.state.requireValue;
      }

      expect((await status()).canWrite, isTrue);
      await LicenseStore.markLapsed(await db(), _t0);
      expect((await status()).subscriptionLapsed, isTrue);
      expect((await status()).canWrite, isTrue, reason: 'in the grace period');
      clock = _t0.add(subscriptionGracePeriod);
      expect((await status()).canWrite, isFalse);
      await LicenseStore.clearLapse(await db());
      expect((await status()).canWrite, isTrue, reason: 'renewed');
    });
  });

  group('license screen', () {
    Future<void> pump(WidgetTester tester, LicenseStatus status) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          licenseProvider.overrideWith((_) => _FakeLicense(status)),
          activeProfileProvider.overrideWith((_) => _FakeProfile()),
        ],
        child: MaterialApp(theme: AppTheme.lightTheme, home: const LicenseScreen()),
      ));
      await tester.pumpAndSettle();
    }

    String text(WidgetTester tester) =>
        ((tester.widget<ListTile>(find.byKey(const Key('licenseLapsed'))).subtitle!) as Text).data!;

    testWidgets('owner in the grace period: until when it can record, not read-only yet', (tester) async {
      await pump(tester, _status(LicenseKind.none, lapsedAt: _t0, day: 1));
      final until = DateFormat('d MMM yyyy').format(_t0.add(subscriptionGracePeriod).toLocal());
      expect(text(tester), contains('until $until'));
      expect(find.byKey(const Key('licenseReadOnly')), findsNothing);
    });

    testWidgets('owner after the grace period: read-only', (tester) async {
      await pump(tester, _status(LicenseKind.none, lapsedAt: _t0, day: 8));
      expect(text(tester), isNot(contains('keep recording')));
      expect(find.byKey(const Key('licenseReadOnly')), findsOneWidget);
    });

    testWidgets('staff: ask the owner, read-only', (tester) async {
      await pump(tester, _status(LicenseKind.staff, lapsedAt: _t0));
      expect(text(tester), contains('Ask the shop owner'));
      expect(find.byKey(const Key('licenseReadOnly')), findsOneWidget);
    });

    testWidgets('no lapse: no tile', (tester) async {
      await pump(tester, _status(LicenseKind.staff));
      expect(find.byKey(const Key('licenseLapsed')), findsNothing);
    });
  });
}
