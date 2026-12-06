import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:powersync/powersync.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:uuid/uuid.dart';

import '../dao/backup_log_dao.dart';
import '../db/database_helper.dart';
import '../db/db_time.dart';
import '../db/license_state.dart';
import '../models/backup_log.dart';
import 'backup_drive.dart';

/// Format of the backup files. A newer format is refused (update the app).
const backupFormat = 1;

/// Version of the app's database schema (core/db/schema.dart) as a backup
/// records it. Bump it when a schema change means an older app could not use
/// a newer backup; an app refuses a backup with a higher number.
const backupSchemaVersion = 1;

/// Snapshots kept in Drive per shop. A new one is uploaded before the oldest
/// is deleted, so an interrupted run never leaves no good backup.
const keptSnapshots = 2;

/// Drive file names. Every name carries the shop id, so two shops backed up
/// with one Google account never prune each other's files. Pictures keep
/// their `product.image_path` (`<profile_id>/<product_id>/<uuid>.jpg`): a
/// path never gets new content, so each is uploaded once.
const _snapshotPrefix = 'snapshot_';
const _manifestPrefix = 'manifest_';
const _picturePrefix = 'picture/';

/// The tables whose row counts a manifest records, as a check and to show
/// what a backup holds.
const _countedTables = [
  'product',
  'product_variant',
  'sale',
  'sale_item',
  'customer',
  'expense',
  'supplier',
  'stock_movement',
  'ps_crud',
];

class BackupException implements Exception {
  const BackupException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The backup was made by a newer version of the app.
class BackupTooNewException extends BackupException {
  const BackupTooNewException()
      : super('This backup was made by a newer version of BusyBuddy. Update the app, then restore again.');
}

/// Read from Drive first: what a snapshot holds and what it needs.
class BackupManifest {
  const BackupManifest({
    required this.format,
    required this.appVersion,
    required this.schemaVersion,
    required this.psMigration,
    required this.profileId,
    required this.shopName,
    required this.createdAt,
    required this.snapshotName,
    required this.snapshotBytes,
    required this.rowCounts,
    required this.pictures,
  });

  final int format;
  final String appVersion;

  /// [backupSchemaVersion] of the app that made it.
  final int schemaVersion;

  /// PowerSync's internal migration (`ps_migration`) of the database.
  final int psMigration;
  final String profileId;
  final String shopName;
  final DateTime createdAt;

  /// Drive name of the gzipped snapshot.
  final String snapshotName;
  final int snapshotBytes;
  final Map<String, int> rowCounts;

  /// `product.image_path`s whose files are in Drive.
  final List<String> pictures;

  Map<String, Object?> toJson() => {
        'format': format,
        'app_version': appVersion,
        'schema_version': schemaVersion,
        'ps_migration': psMigration,
        'profile_id': profileId,
        'shop_name': shopName,
        'created_at': toDbTime(createdAt),
        'snapshot': snapshotName,
        'snapshot_bytes': snapshotBytes,
        'row_counts': rowCounts,
        'pictures': pictures,
      };

  factory BackupManifest.fromJson(Map<String, Object?> json) => BackupManifest(
        format: json['format'] as int,
        appVersion: json['app_version'] as String? ?? '',
        schemaVersion: json['schema_version'] as int,
        psMigration: json['ps_migration'] as int,
        profileId: json['profile_id'] as String,
        shopName: json['shop_name'] as String? ?? '',
        createdAt: fromDbTime(json['created_at'])!.toUtc(),
        snapshotName: json['snapshot'] as String,
        snapshotBytes: json['snapshot_bytes'] as int? ?? 0,
        rowCounts: (json['row_counts'] as Map<String, Object?>? ?? {}).map((k, v) => MapEntry(k, v as int)),
        pictures: (json['pictures'] as List<Object?>? ?? []).cast<String>(),
      );
}

/// A backup found in Drive, ready to restore.
class BackupEntry {
  const BackupEntry(this.manifest, {required this.manifestFileId, required this.snapshotFileId});

  final BackupManifest manifest;
  final String manifestFileId;
  final String snapshotFileId;
}

/// A downloaded snapshot that passed every check (see [DriveBackup.prepare]).
class PreparedRestore {
  const PreparedRestore(this.entry, this.snapshot, this._dir);

  final BackupEntry entry;

  /// The unzipped database file.
  final File snapshot;
  final Directory _dir;

  /// Deletes the downloaded files.
  Future<void> dispose() async {
    if (await _dir.exists()) await _dir.delete(recursive: true);
  }
}

/// The Google account whose Drive holds this shop's backups (local-only
/// table `drive_link`, one row). It is in the snapshot like every local
/// table, so a restore writes it again with the account the restore used.
class DriveLink {
  static const _rowId = 'drive';

  static Future<String?> read(PowerSyncDatabase db) async =>
      (await db.getOptional('SELECT email FROM drive_link WHERE id = ?', [_rowId]))?['email'] as String?;

  static Future<void> write(PowerSyncDatabase db, String email, DateTime now) => db.writeTransaction((tx) async {
        await tx.execute('DELETE FROM drive_link');
        await tx.execute('INSERT INTO drive_link (id, email, linked_at) VALUES (?, ?, ?)',
            [_rowId, email, toDbTime(now)]);
      });

  static Future<void> clear(PowerSyncDatabase db) => db.execute('DELETE FROM drive_link');
}

/// Whether Drive backup is offered for a license [kind]: a local device with
/// a trial (running or ended) or the one-time license, or a local device of
/// kind none (read-only without a backend). An owner can always back up and
/// restore their own data. Never in account mode (subscription, staff, a
/// signed-in device): the server holds that data.
bool driveBackupAllowed(LicenseKind? kind, {required bool accountMode}) =>
    !accountMode && (kind == LicenseKind.trial || kind == LicenseKind.oneTime || kind == LicenseKind.none);

/// Whether the database belongs to a backend account: an account owns its data
/// (`local_owner`), its license is a subscription or staff, or it has synced
/// with the server. Such a database is never backed up to Drive, and never
/// restored onto a local device (its owner, sync state and upload queue
/// belong to the server copy).
bool _isAccountDatabase({required bool owned, required String? kind, required bool synced}) =>
    owned || kind == LicenseKind.subscription.dbName || kind == LicenseKind.staff.dbName || synced;

/// Backs up the device's database and product pictures to the app's hidden
/// Google Drive folder, and restores them.
///
/// A backup: `VACUUM INTO` a temporary file on the open database (a
/// consistent copy, with the upload queue `ps_crud`, `ps_updated_rows` and the
/// local-only tables), gzip, upload, then a manifest; pictures not yet in
/// Drive are uploaded; then only the last [keptSnapshots] are kept and
/// pictures that no kept backup names are deleted. Each run is recorded in
/// `backup_log`.
class DriveBackup {
  DriveBackup({
    required this.appVersion,
    DateTime Function()? clock,
    Future<Directory> Function()? tempRoot,
    DatabaseHelper? database,
  })  : _clock = clock ?? (() => DateTime.now().toUtc()),
        _tempRoot = tempRoot ?? (() async => Directory.systemTemp),
        _helper = database ?? DatabaseHelper();

  /// The app's version, recorded in the manifest.
  final Future<String> Function() appVersion;
  final DateTime Function() _clock;
  final Future<Directory> Function() _tempRoot;
  final DatabaseHelper _helper;

  static Future<BackupLog>? _running;

  /// Runs a backup to [connection]'s Drive and records it. A run already in
  /// progress in this isolate is joined rather than started twice. Throws
  /// [BackupException] (also recorded as failed) when it fails.
  Future<BackupLog> run(DriveConnection connection) {
    final running = _running;
    if (running != null) return running;
    final run = _run(connection);
    _running = run;
    return run.whenComplete(() => _running = null);
  }

  Future<BackupLog> _run(DriveConnection connection) async {
    final db = await _helper.database;
    final logs = BackupLogDao();
    try {
      final log = await _backup(db, connection);
      await logs.add(log);
      return log;
    } catch (e) {
      final message = e is BackupException ? e.message : 'Backup failed: $e';
      final now = _clock();
      await logs.add(BackupLog(
          id: const Uuid().v4(),
          lastBackupAt: now,
          createdAt: now,
          status: BackupStatus.failed,
          googleAccountId: connection.email,
          message: message));
      throw BackupException(message);
    }
  }

  /// Records that a background run needs the user to reconnect Drive.
  Future<void> recordNeedsAttention(String? email) async {
    final now = _clock();
    await BackupLogDao().add(BackupLog(
        id: const Uuid().v4(),
        lastBackupAt: now,
        createdAt: now,
        status: BackupStatus.needsAttention,
        googleAccountId: email,
        message: 'Google Drive needs to be reconnected.'));
  }

  Future<BackupLog> _backup(PowerSyncDatabase db, DriveConnection connection) async {
    final profile = await db.getOptional('SELECT id, name FROM business_profile ORDER BY created_at LIMIT 1');
    if (profile == null) throw const BackupException('There is no shop to back up yet.');
    final profileId = profile['id'] as String;
    if (_isAccountDatabase(
        owned: await db.getOptional('SELECT 1 FROM local_owner LIMIT 1') != null,
        kind: (await LicenseStore.read(db))?.kind.dbName,
        synced: await _hasSynced(db))) {
      throw const BackupException('This shop is saved online by its account, not to Google Drive.');
    }
    final drive = connection.drive;
    final dir = await (await _tempRoot()).createTemp('bb_backup');
    try {
      final now = _clock();
      final stamp = _stamp(now);
      final raw = File(p.join(dir.path, 'snapshot.db'));
      await db.execute('VACUUM INTO ?', [raw.path]);

      // Counts and picture paths from the snapshot itself, so they match it.
      final Map<String, int> counts;
      final Set<String> referenced;
      final snapshot = sqlite.sqlite3.open(raw.path, mode: sqlite.OpenMode.readOnly);
      try {
        counts = {
          for (final table in _countedTables)
            table: snapshot.select('SELECT COUNT(*) AS n FROM "$table"').first['n'] as int,
        };
        referenced = {
          for (final row in snapshot.select(
              'SELECT DISTINCT image_path FROM product WHERE profile_id = ? AND image_path IS NOT NULL', [profileId]))
            row['image_path'] as String,
        };
      } finally {
        snapshot.close();
      }

      final zipped = File(p.join(dir.path, 'snapshot.db.gz'));
      await raw.openRead().transform(gzip.encoder).pipe(zipped.openWrite());
      await raw.delete();

      var files = await drive.list();
      final inDrive = {for (final f in files) f.name: f};
      await _downloadMissing(drive, inDrive, referenced);

      // Pictures: each path once.
      final imageRoot = (await _helper.productImageDir()).path;
      for (final path in referenced) {
        if (inDrive.containsKey('$_picturePrefix$path')) continue;
        final file = _imageFile(imageRoot, path);
        if (file == null || !await file.exists()) continue;
        final uploaded = await drive.upload('$_picturePrefix$path', file);
        inDrive[uploaded.name] = uploaded;
      }

      final snapshotName = '$_snapshotPrefix${profileId}_$stamp.db.gz';
      final uploaded = await drive.upload(snapshotName, zipped);
      final manifest = BackupManifest(
        format: backupFormat,
        appVersion: await appVersion(),
        schemaVersion: backupSchemaVersion,
        psMigration: await _psMigration(db),
        profileId: profileId,
        shopName: profile['name'] as String? ?? '',
        createdAt: now,
        snapshotName: snapshotName,
        snapshotBytes: uploaded.size,
        rowCounts: counts,
        pictures: [for (final path in referenced) if (inDrive.containsKey('$_picturePrefix$path')) path]..sort(),
      );
      final manifestFile = File(p.join(dir.path, 'manifest.json'));
      await manifestFile.writeAsString(jsonEncode(manifest.toJson()));
      await drive.upload('$_manifestPrefix${profileId}_$stamp.json', manifestFile);

      try {
        await _prune(drive, await drive.list(), profileId, dir);
      } catch (_) {
        // The backup is safe in Drive; the next run prunes.
      }
      files = await drive.list();
      final size = files
          .where((f) => f.name.startsWith('$_snapshotPrefix$profileId') || f.name.startsWith('$_picturePrefix$profileId/'))
          .fold<int>(0, (sum, f) => sum + f.size);
      return BackupLog(
          id: const Uuid().v4(),
          lastBackupAt: _clock(),
          createdAt: now,
          driveFileId: uploaded.id,
          status: BackupStatus.success,
          googleAccountId: connection.email,
          sizeBytes: size);
    } finally {
      await dir.delete(recursive: true);
    }
  }

  // Keeps the newest [keptSnapshots] readable manifests of the shop and their
  // snapshots; deletes the rest, including a snapshot an interrupted run left
  // without a manifest, a manifest that is not valid, and pictures that no
  // kept backup names. A manifest that cannot be downloaded throws before
  // anything is deleted, so a network problem never removes a good backup.
  Future<void> _prune(BackupDrive drive, List<DriveFileInfo> files, String profileId, Directory dir) async {
    final manifests = files.where((f) => f.name.startsWith('$_manifestPrefix${profileId}_')).toList()
      ..sort((a, b) => b.name.compareTo(a.name));
    final keptSnapshotNames = <String>{};
    final keptPictures = <String>{};
    final removed = <DriveFileInfo>[];
    var kept = 0;
    for (final m in manifests) {
      final manifest = kept < keptSnapshots ? await _readManifest(drive, m, dir) : null;
      if (manifest == null) {
        removed.add(m);
        continue;
      }
      kept++;
      keptSnapshotNames.add(manifest.snapshotName);
      keptPictures.addAll(manifest.pictures);
    }
    if (kept == 0) return;
    for (final m in removed) {
      await drive.delete(m.id);
    }
    for (final f in files) {
      if (f.name.startsWith('$_snapshotPrefix${profileId}_') && !keptSnapshotNames.contains(f.name)) {
        await drive.delete(f.id);
      } else if (f.name.startsWith('$_picturePrefix$profileId/') &&
          !keptPictures.contains(f.name.substring(_picturePrefix.length))) {
        await drive.delete(f.id);
      }
    }
  }

  /// The manifest in [file], or null when it is not a valid manifest. Throws
  /// when it cannot be downloaded.
  Future<BackupManifest?> _readManifest(BackupDrive drive, DriveFileInfo file, Directory dir) async {
    final local = File(p.join(dir.path, 'read_${file.id}.json'));
    try {
      await drive.download(file.id, local);
      try {
        return BackupManifest.fromJson(jsonDecode(await local.readAsString()) as Map<String, Object?>);
      } catch (_) {
        return null;
      }
    } finally {
      if (await local.exists()) await local.delete();
    }
  }

  /// The backups in [drive], newest first, each shop's newest first.
  Future<List<BackupEntry>> list(BackupDrive drive) async {
    final files = await drive.list();
    final byName = {for (final f in files) f.name: f};
    final dir = await (await _tempRoot()).createTemp('bb_list');
    try {
      final entries = <BackupEntry>[];
      for (final f in files.where((f) => f.name.startsWith(_manifestPrefix))) {
        final BackupManifest? manifest;
        try {
          manifest = await _readManifest(drive, f, dir);
        } catch (_) {
          continue;
        }
        final snapshot = manifest == null ? null : byName[manifest.snapshotName];
        if (manifest == null || snapshot == null) continue;
        entries.add(BackupEntry(manifest, manifestFileId: f.id, snapshotFileId: snapshot.id));
      }
      entries.sort((a, b) => b.manifest.createdAt.compareTo(a.manifest.createdAt));
      return entries;
    } finally {
      await dir.delete(recursive: true);
    }
  }

  /// Downloads [entry]'s snapshot and checks it before anything on the device
  /// changes: the manifest (a backup from a newer app is refused), the
  /// unzipped file's integrity, that it holds the shop the manifest names, and
  /// that it is not an account database. Throws [BackupException].
  Future<PreparedRestore> prepare(BackupDrive drive, BackupEntry entry) async {
    final manifest = entry.manifest;
    final db = await _helper.database;
    if (manifest.format > backupFormat ||
        manifest.schemaVersion > backupSchemaVersion ||
        manifest.psMigration > await _psMigration(db)) {
      throw const BackupTooNewException();
    }
    final dir = await (await _tempRoot()).createTemp('bb_restore');
    try {
      final zipped = File(p.join(dir.path, 'snapshot.db.gz'));
      await drive.download(entry.snapshotFileId, zipped);
      final file = File(p.join(dir.path, 'snapshot.db'));
      try {
        await zipped.openRead().transform(gzip.decoder).pipe(file.openWrite());
      } catch (_) {
        throw const BackupException('The backup file is damaged and cannot be restored.');
      }
      await zipped.delete();
      _check(file, manifest);
      return PreparedRestore(entry, file, dir);
    } catch (_) {
      await dir.delete(recursive: true);
      rethrow;
    }
  }

  void _check(File file, BackupManifest manifest) {
    final sqlite.Database snapshot;
    try {
      snapshot = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    } catch (_) {
      throw const BackupException('The backup file is damaged and cannot be restored.');
    }
    try {
      final String integrity;
      try {
        integrity = snapshot.select('PRAGMA integrity_check').first.values.first as String;
      } catch (_) {
        throw const BackupException('The backup file is damaged and cannot be restored.');
      }
      if (integrity != 'ok') throw const BackupException('The backup file is damaged and cannot be restored.');
      final sqlite.ResultSet shop;
      try {
        shop = snapshot.select('SELECT id FROM business_profile WHERE id = ?', [manifest.profileId]);
      } catch (_) {
        throw const BackupException('This file is not a BusyBuddy backup.');
      }
      if (shop.isEmpty) throw const BackupException('This backup does not contain its shop.');
      bool has(String sql) {
        try {
          return snapshot.select(sql).isNotEmpty;
        } catch (_) {
          return false;
        }
      }
      String? kind;
      try {
        kind = snapshot.select("SELECT kind FROM license_state WHERE id = 'license'").firstOrNull?['kind'] as String?;
      } catch (_) {}
      if (_isAccountDatabase(
          owned: has('SELECT 1 FROM local_owner LIMIT 1'),
          kind: kind,
          synced: has(r"SELECT 1 FROM ps_buckets WHERE name <> '$local' LIMIT 1"))) {
        throw const BackupException(
            'This backup is of a shop saved online with an account. Sign in to that account instead.');
      }
    } finally {
      snapshot.close();
    }
  }

  /// Replaces the device's database with [restore]'s snapshot. Run it with no
  /// providers holding the database (see AppRestart).
  ///
  /// What the snapshot says of the license is not trusted: this device keeps
  /// its own license kind and purchase (the app re-checks the purchase with
  /// the store at startup), and keeps the earlier trial start of the two, so
  /// a restore never extends a trial. The Drive link becomes [email], the
  /// account the restore came from.
  Future<void> apply(PreparedRestore restore, {required String email}) async {
    final device = await LicenseStore.read(await _helper.database);
    final db = await _helper.replaceWith(restore.snapshot);
    await LicenseStore.adoptAfterRestore(db, device);
    final now = _clock();
    await DriveLink.write(db, email, now);
    await BackupLogDao().add(BackupLog(
        id: const Uuid().v4(),
        lastBackupAt: now,
        createdAt: now,
        status: BackupStatus.restored,
        googleAccountId: email,
        driveFileId: restore.entry.snapshotFileId,
        message: 'Restored the backup of ${toDbTime(restore.entry.manifest.createdAt)}.'));
  }

  /// Downloads the pictures that products name, are missing on this device and
  /// are in [drive], e.g. after a restore. Returns how many it got. A picture
  /// that fails is skipped: it shows a placeholder until a later run.
  Future<int> downloadPictures(BackupDrive drive) async {
    final db = await _helper.database;
    final referenced = {
      for (final row in await db.getAll('SELECT DISTINCT image_path FROM product WHERE image_path IS NOT NULL'))
        row['image_path'] as String,
    };
    return _downloadMissing(drive, {for (final f in await drive.list()) f.name: f}, referenced);
  }

  Future<int> _downloadMissing(BackupDrive drive, Map<String, DriveFileInfo> inDrive, Set<String> paths) async {
    final root = (await _helper.productImageDir()).path;
    var count = 0;
    for (final path in paths) {
      final remote = inDrive['$_picturePrefix$path'];
      final file = _imageFile(root, path);
      if (remote == null || file == null || await file.exists()) continue;
      // Written beside, then renamed: a half-written picture is never shown.
      final part = File('${file.path}.part');
      try {
        await drive.download(remote.id, part);
        await part.rename(file.path);
        count++;
      } catch (_) {
        if (await part.exists()) await part.delete();
      }
    }
    return count;
  }

  // Paths come from the database: never let one leave the image directory.
  File? _imageFile(String root, String path) {
    final file = File(p.joinAll([root, ...p.posix.split(path)]));
    return p.isWithin(root, file.path) ? file : null;
  }

  static Future<int> _psMigration(PowerSyncDatabase db) async =>
      (await db.get('SELECT MAX(id) AS v FROM ps_migration'))['v'] as int? ?? 0;

  static Future<bool> _hasSynced(PowerSyncDatabase db) async {
    try {
      return await db.getOptional(r"SELECT 1 FROM ps_buckets WHERE name <> '$local' LIMIT 1") != null;
    } catch (_) {
      return false;
    }
  }

  // Sortable UTC time for file names, e.g. 20261206T101500123Z.
  static String _stamp(DateTime t) => toDbTime(t).replaceAll(RegExp(r'[-:.]'), '');
}

/// Whether this device may back up to Drive, judged from its database alone
/// (the background run has no providers): a local license kind (see
/// [driveBackupAllowed]) and not an account database.
Future<bool> driveBackupAllowedOnDevice(PowerSyncDatabase db) async {
  final kind = (await LicenseStore.read(db))?.kind;
  if (!driveBackupAllowed(kind, accountMode: false)) return false;
  return !_isAccountDatabase(
      owned: await db.getOptional('SELECT 1 FROM local_owner LIMIT 1') != null,
      kind: kind?.dbName,
      synced: await DriveBackup._hasSynced(db));
}
