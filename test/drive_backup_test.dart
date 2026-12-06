import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:busybuddy/core/backup/backup_drive.dart';
import 'package:busybuddy/core/backup/backup_providers.dart';
import 'package:busybuddy/core/backup/backup_schedule.dart';
import 'package:busybuddy/core/backup/drive_backup.dart';
import 'package:busybuddy/core/dao/daos.dart';
import 'package:busybuddy/core/db/database_helper.dart';
import 'package:busybuddy/core/db/db_time.dart';
import 'package:busybuddy/core/db/license_state.dart';
import 'package:busybuddy/core/db/local_owner.dart';
import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/providers/license_provider.dart';
import 'package:busybuddy/core/theme/app_theme.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart' show GoogleSignInException, GoogleSignInExceptionCode;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'auth_test.dart' show FakeAuth;
import 'data_integrity_test.dart' show db, plain, profile, sell;
import 'test_db.dart';

final _t0 = DateTime.utc(2026, 12, 6, 9);

/// The app's hidden Drive folder, in memory: no test calls Google.
class FakeDrive implements BackupDrive {
  final files = <String, ({String name, Uint8List bytes})>{};
  final uploads = <String>[];

  /// Names whose download fails, as a dropped connection would.
  final failing = <String>{};
  var _next = 0;

  @override
  Future<List<DriveFileInfo>> list() async =>
      [for (final e in files.entries) DriveFileInfo(id: e.key, name: e.value.name, size: e.value.bytes.length)];

  @override
  Future<DriveFileInfo> upload(String name, File file) async {
    final id = 'file-${_next++}';
    final bytes = await file.readAsBytes();
    files[id] = (name: name, bytes: bytes);
    uploads.add(name);
    return DriveFileInfo(id: id, name: name, size: bytes.length);
  }

  @override
  Future<void> download(String id, File to) async {
    if (failing.any((n) => files[id]!.name.startsWith(n))) throw const SocketException('offline');
    await to.parent.create(recursive: true);
    await to.writeAsBytes(files[id]!.bytes);
  }

  @override
  Future<void> delete(String id) async => files.remove(id);

  Iterable<String> names(String prefix) => files.values.map((f) => f.name).where((n) => n.startsWith(prefix));
}

class FakeAuthorizer implements DriveAuthorizer {
  FakeAuthorizer(this.drive, {this.silentWorks = true});

  final FakeDrive drive;
  bool silentWorks;
  var connects = 0;

  @override
  bool get available => true;

  @override
  Future<DriveConnection> connect({String? email}) async {
    connects++;
    return DriveConnection(email ?? 'owner@example.com', drive);
  }

  @override
  Future<DriveConnection?> silent(String email) async => silentWorks ? DriveConnection(email, drive) : null;

  @override
  Future<void> disconnect(String email) async {}
}

void main() {
  useTestDatabase(close: false);

  late Directory temp;
  late DateTime now;
  late DriveBackup backup;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bb_backup_test');
    now = _t0;
    backup = DriveBackup(appVersion: () async => '1.0.0+1', clock: () => now, tempRoot: () async => temp);
  });
  tearDown(() => temp.delete(recursive: true));

  Future<void> startTrial() async => LicenseStore.load(await db, now, signedIn: false);

  /// A shop with a product picture and [sales] sales, all still in the
  /// upload queue (a local device never uploads).
  Future<String> shop({int sales = 2}) async {
    await startTrial();
    await BusinessProfileDao().insert(profile);
    const path = 'profile-1/product-2/pic-1.jpg';
    final file = File(p.join((await DatabaseHelper().productImageDir()).path, path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes([1, 2, 3, 4]);
    await ProductDao().insert(Product(
        id: plain.id, profileId: plain.profileId, name: plain.name, priceMinor: plain.priceMinor, stockQty: 50,
        imagePath: path));
    for (var i = 0; i < sales; i++) {
      await sell(plain, saleId: 'sale-$i');
    }
    return path;
  }

  Future<int> count(String table) async => (await (await db).get('SELECT COUNT(*) AS n FROM $table'))['n'] as int;

  test('backup then restore brings back the data, the upload queue and the pictures', () async {
    final picture = await shop();
    final drive = FakeDrive();
    await (await db).execute(
        "INSERT INTO upload_error (id, table_name, op, row_id, created_at) VALUES ('e1', 'sale', 'PUT', 'x', ?)",
        [toDbTime(now)]);
    final queued = await count('ps_crud');
    expect(queued, greaterThan(0));

    final log = await backup.run(DriveConnection('owner@example.com', drive));
    expect(log.status, BackupStatus.success);
    expect(log.sizeBytes, greaterThan(0));
    expect(drive.names('snapshot_profile-1_'), hasLength(1));
    expect(drive.names('picture/'), ['picture/$picture']);

    final entries = await backup.list(drive);
    expect(entries, hasLength(1));
    final manifest = entries.single.manifest;
    expect(manifest.profileId, profile.id);
    expect(manifest.shopName, profile.name);
    expect(manifest.appVersion, '1.0.0+1');
    expect(manifest.rowCounts['sale'], 2);
    expect(manifest.rowCounts['ps_crud'], queued);
    expect(manifest.pictures, [picture]);

    // A new phone: no shop, no pictures, its own trial.
    await DatabaseHelper().deleteDb();
    now = _t0.add(const Duration(days: 3));
    await startTrial();
    expect(await count('sale'), 0);

    final prepared = await backup.prepare(drive, entries.single);
    await backup.apply(prepared, email: 'owner@example.com');
    await prepared.dispose();

    expect(await count('sale'), 2);
    expect(await count('sale_item'), 2);
    expect((await ProductDao().getById(plain.id))!.stockQty, 48);
    expect(await count('ps_crud'), queued, reason: 'the upload queue comes back with the data');
    expect(await count('upload_error'), 1);
    expect(await DriveLink.read(await db), 'owner@example.com');
    expect((await BackupLogDao().getLatest())!.status, BackupStatus.restored);

    final file = File(p.join((await DatabaseHelper().productImageDir()).path, picture));
    expect(await file.exists(), isFalse);
    expect(await backup.downloadPictures(drive), 1);
    expect(await file.readAsBytes(), [1, 2, 3, 4]);

    // The restored database still takes writes.
    await sell(plain, saleId: 'sale-after');
    expect(await count('sale'), 3);
  });

  test('a backup from a newer schema or app is refused before anything changes', () async {
    await shop();
    final drive = FakeDrive();
    await backup.run(DriveConnection('owner@example.com', drive));
    final entry = (await backup.list(drive)).single;
    final m = entry.manifest;

    BackupEntry withManifest({int? format, int? schema, int? migration}) => BackupEntry(
        BackupManifest(
          format: format ?? m.format,
          appVersion: m.appVersion,
          schemaVersion: schema ?? m.schemaVersion,
          psMigration: migration ?? m.psMigration,
          profileId: m.profileId,
          shopName: m.shopName,
          createdAt: m.createdAt,
          snapshotName: m.snapshotName,
          snapshotBytes: m.snapshotBytes,
          rowCounts: m.rowCounts,
          pictures: m.pictures,
        ),
        manifestFileId: entry.manifestFileId,
        snapshotFileId: entry.snapshotFileId);

    for (final newer in [
      withManifest(schema: backupSchemaVersion + 1),
      withManifest(migration: m.psMigration + 1),
      withManifest(format: backupFormat + 1),
    ]) {
      await expectLater(backup.prepare(drive, newer), throwsA(isA<BackupTooNewException>()));
    }
    expect(await count('sale'), 2);
  });

  test('a damaged snapshot is refused', () async {
    await shop();
    final drive = FakeDrive();
    await backup.run(DriveConnection('owner@example.com', drive));
    final entry = (await backup.list(drive)).single;
    final old = drive.files[entry.snapshotFileId]!;
    drive.files[entry.snapshotFileId] = (name: old.name, bytes: Uint8List.fromList(gzip.encode(utf8.encode('junk'))));
    await expectLater(backup.prepare(drive, entry), throwsA(isA<BackupException>()));
  });

  test('a backup of an account database is never restored on a local device', () async {
    await shop();
    // Made on a device whose data an account owns.
    await LocalOwner.write(await db, 'user-1', 'owner@example.com');
    final drive = FakeDrive();
    // A backup run refuses it, so build one as a forged upload would.
    await expectLater(backup.run(DriveConnection('owner@example.com', drive)), throwsA(isA<BackupException>()));
    expect(drive.files, isEmpty);
    expect((await BackupLogDao().getLatest())!.status, BackupStatus.failed);

    await (await db).execute('DELETE FROM local_owner');
    await backup.run(DriveConnection('owner@example.com', drive));
    final entry = (await backup.list(drive)).single;
    // Swap in a snapshot that has a local_owner row.
    await LocalOwner.write(await db, 'user-1', 'owner@example.com');
    final raw = File(p.join(temp.path, 'owned.db'));
    await (await db).execute('VACUUM INTO ?', [raw.path]);
    drive.files[entry.snapshotFileId] =
        (name: entry.manifest.snapshotName, bytes: Uint8List.fromList(gzip.encode(await raw.readAsBytes())));
    await expectLater(
        backup.prepare(drive, entry),
        throwsA(isA<BackupException>()
            .having((e) => e.message, 'message', contains('saved online with an account'))));
  });

  test('keeps the last 2 snapshots of the shop, and never touches another shop', () async {
    await shop();
    final drive = FakeDrive();
    // Another shop backed up with the same Google account.
    drive.files['other-m'] = (name: 'manifest_other-shop_20200101T000000000Z.json', bytes: Uint8List(0));
    drive.files['other-s'] = (name: 'snapshot_other-shop_20200101T000000000Z.db.gz', bytes: Uint8List(0));
    drive.files['other-p'] = (name: 'picture/other-shop/x/y.jpg', bytes: Uint8List(0));

    final ids = <String>[];
    for (var i = 0; i < 3; i++) {
      now = _t0.add(Duration(days: i));
      ids.add((await backup.run(DriveConnection('owner@example.com', drive))).driveFileId!);
    }
    expect(drive.names('snapshot_profile-1_'), hasLength(2));
    expect(drive.names('manifest_profile-1_'), hasLength(2));
    expect(drive.files.keys, containsAll(ids.skip(1)));
    expect(drive.files.keys, isNot(contains(ids.first)), reason: 'the oldest snapshot is deleted');
    expect(drive.files.keys, containsAll(['other-m', 'other-s', 'other-p']));

    final entries = await backup.list(drive);
    expect(entries.map((e) => e.manifest.createdAt), [_t0.add(const Duration(days: 2)), _t0.add(const Duration(days: 1))]);
  });

  test('a manifest that cannot be downloaded never gets a backup deleted', () async {
    await shop();
    final drive = FakeDrive();
    final connection = DriveConnection('owner@example.com', drive);
    for (var i = 0; i < 2; i++) {
      now = _t0.add(Duration(days: i));
      await backup.run(connection);
    }
    drive.failing.add('manifest_');
    now = _t0.add(const Duration(days: 2));
    final log = await backup.run(connection);
    expect(log.status, BackupStatus.success, reason: 'the new backup is in Drive');
    expect(drive.names('snapshot_profile-1_'), hasLength(3), reason: 'nothing pruned this time');

    drive.failing.clear();
    // An invalid manifest counts as no backup and is removed.
    final bad = drive.files.entries.firstWhere((e) => e.value.name.startsWith('manifest_')).key;
    drive.files[bad] = (name: drive.files[bad]!.name, bytes: Uint8List.fromList(utf8.encode('{')));
    now = _t0.add(const Duration(days: 3));
    await backup.run(connection);
    expect(drive.names('snapshot_profile-1_'), hasLength(2));
    expect(drive.names('manifest_profile-1_'), hasLength(2));
    expect(drive.files.keys, isNot(contains(bad)));
  });

  test('a snapshot left without a manifest by an interrupted run is cleaned up', () async {
    await shop();
    final drive = FakeDrive();
    drive.files['orphan'] = (name: 'snapshot_profile-1_20261201T000000000Z.db.gz', bytes: Uint8List(3));
    await backup.run(DriveConnection('owner@example.com', drive));
    expect(drive.files.keys, isNot(contains('orphan')));
    expect(drive.names('snapshot_profile-1_'), hasLength(1));
  });

  test('pictures upload once each, and ones no backup names are pruned', () async {
    final picture = await shop();
    final drive = FakeDrive();
    final connection = DriveConnection('owner@example.com', drive);
    await backup.run(connection);
    now = now.add(const Duration(hours: 1));
    await backup.run(connection);
    expect(drive.uploads.where((n) => n.startsWith('picture/')), ['picture/$picture']);

    // The product loses its picture: the previous backup still names it,
    // so it stays until that backup is gone too.
    await (await db).execute('UPDATE product SET image_path = NULL WHERE id = ?', [plain.id]);
    for (var i = 0; i < 2; i++) {
      now = now.add(const Duration(hours: 1));
      await backup.run(connection);
      expect(drive.names('picture/'), i == 0 ? ['picture/$picture'] : isEmpty);
    }
  });

  group('license after a restore', () {
    /// Backs up a shop whose license [before] sets, then restores it onto a
    /// new phone whose license [device] sets.
    Future<LicenseState> restoreOnto({Future<void> Function()? before, required Future<void> Function() device}) async {
      await shop();
      await before?.call();
      final drive = FakeDrive();
      await backup.run(DriveConnection('owner@example.com', drive));
      final entry = (await backup.list(drive)).single;
      await DatabaseHelper().deleteDb();
      await device();
      final prepared = await backup.prepare(drive, entry);
      await backup.apply(prepared, email: 'owner@example.com');
      await prepared.dispose();
      return (await LicenseStore.read(await db))!;
    }

    test('a restored one-time license is not trusted: the device keeps its trial, from the earlier start', () async {
      final restored = await restoreOnto(
        before: () async => LicenseStore.setOneTime(await db, purchaseToken: 'old-phone', verifiedAt: now),
        device: () async {
          now = _t0.add(const Duration(days: 30));
          await startTrial();
        },
      );
      expect(restored.kind, LicenseKind.trial);
      expect(restored.purchaseToken, isNull);
      expect(restored.firstLaunchAt, _t0, reason: 'a restore never extends a trial');
    });

    test('a device that restored its purchase keeps the one-time license', () async {
      final state = await restoreOnto(device: () async {
        now = _t0.add(const Duration(days: 30));
        await startTrial();
        await LicenseStore.setOneTime(await db, purchaseToken: 'new-phone', verifiedAt: now);
      });
      expect(state.kind, LicenseKind.oneTime);
      expect(state.purchaseToken, 'new-phone');
    });
  });

  test("closing Google's screen counts as a cancel, not an error", () {
    expect(
        isCancelledByUser(const GoogleSignInException(
            code: GoogleSignInExceptionCode.unknownError,
            description: 'SDK reported an exception: 16: [16] Cancelled by user.')),
        isTrue);
    expect(isCancelledByUser(const GoogleSignInException(code: GoogleSignInExceptionCode.canceled)), isTrue);
    expect(
        isCancelledByUser(const GoogleSignInException(
            code: GoogleSignInExceptionCode.unknownError, description: 'SDK reported an exception: 10: DEVELOPER_ERROR')),
        isFalse);
  });

  group('gating by license kind', () {
    test('only local devices back up: trial, one-time and local kind none', () {
      for (final kind in LicenseKind.values) {
        final local = kind == LicenseKind.trial || kind == LicenseKind.oneTime || kind == LicenseKind.none;
        expect(driveBackupAllowed(kind, accountMode: false), local, reason: '$kind, local');
        expect(driveBackupAllowed(kind, accountMode: true), isFalse, reason: '$kind, account mode');
      }
      expect(driveBackupAllowed(null, accountMode: false), isFalse);
    });

    test('the background check reads the device: license kind and account ownership', () async {
      await shop();
      expect(await driveBackupAllowedOnDevice(await db), isTrue);
      await LicenseStore.setOneTime(await db, verifiedAt: now);
      expect(await driveBackupAllowedOnDevice(await db), isTrue);
      for (final kind in [LicenseKind.staff, LicenseKind.subscription]) {
        await LicenseStore.setKind(await db, kind);
        expect(await driveBackupAllowedOnDevice(await db), isFalse, reason: '$kind');
      }
      await LicenseStore.setKind(await db, LicenseKind.trial);
      await LocalOwner.write(await db, 'user-1', 'owner@example.com');
      expect(await driveBackupAllowedOnDevice(await db), isFalse);
    });

    test('the daily run backs up silently, or records needs attention without asking', () async {
      await shop();
      final drive = FakeDrive();
      final authorizer = FakeAuthorizer(drive);
      DateTime clock() => now;
      expect(await runScheduledBackup(authorizer, backup, clock: clock), ScheduledBackupResult.notLinked);

      await DriveLink.write(await db, 'owner@example.com', now);
      expect(await runScheduledBackup(authorizer, backup, clock: clock), ScheduledBackupResult.done);
      expect(drive.names('snapshot_'), hasLength(1));
      now = now.add(const Duration(hours: 2));
      expect(await runScheduledBackup(authorizer, backup, clock: clock), ScheduledBackupResult.tooSoon);

      now = now.add(const Duration(days: 1));
      authorizer.silentWorks = false;
      expect(await runScheduledBackup(authorizer, backup, clock: clock), ScheduledBackupResult.needsAttention);
      expect(authorizer.connects, 0, reason: 'a background run never shows a screen');
      expect((await BackupLogDao().getLatest())!.status, BackupStatus.needsAttention);

      await LicenseStore.setKind(await db, LicenseKind.staff);
      expect(await runScheduledBackup(authorizer, backup, clock: clock), ScheduledBackupResult.notAllowed);
    });

    testWidgets('Settings offers Drive backup to a local shop, not to an account device', (tester) async {
      Future<void> pump({required LicenseKind kind, required FakeAuth auth}) async {
        await tester.pumpWidget(ProviderScope(
          key: UniqueKey(),
          overrides: [
            licenseProvider.overrideWith((_) => _FakeLicense(LicenseStatus(
                kind: kind, trialEndsAt: _t0.add(const Duration(days: 15)), now: _t0, signedIn: auth.userId != null))),
            activeProfileProvider.overrideWith((_) => _FakeProfile()),
            isOwnerProvider.overrideWithValue(true),
            authRepositoryProvider.overrideWithValue(auth),
            driveAuthorizerProvider.overrideWithValue(FakeAuthorizer(FakeDrive())),
            backupInfoProvider.overrideWith((_) async => const BackupInfo()),
          ],
          child: MaterialApp(theme: AppTheme.lightTheme, home: const SettingsScreen()),
        ));
        await tester.pump();
        await tester.pump();
      }

      final tile = find.byKey(const Key('driveBackupTile'), skipOffstage: false);
      for (final kind in [LicenseKind.trial, LicenseKind.oneTime]) {
        await pump(kind: kind, auth: FakeAuth(enabled: true));
        expect(tile, findsOneWidget, reason: '$kind');
      }
      await pump(kind: LicenseKind.staff, auth: FakeAuth(enabled: true, user: 'user-1'));
      expect(tile, findsNothing);
      await pump(kind: LicenseKind.subscription, auth: FakeAuth(enabled: true));
      expect(tile, findsNothing, reason: 'a signed-out subscription device is still in account mode');
    });
  });
}

class _FakeLicense extends StateNotifier<AsyncValue<LicenseStatus>> implements LicenseNotifier {
  _FakeLicense(LicenseStatus status) : super(AsyncValue.data(status));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>> implements ActiveProfileNotifier {
  _FakeProfile() : super(const AsyncValue.data(profile));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
