import '../db/base_dao.dart';
import '../models/backup_log.dart';

class BackupLogDao extends BaseDao<BackupLog> {
  @override
  String get tableName => 'backup_log';

  @override
  Map<String, dynamic> toMap(BackupLog item) => item.toMap();

  @override
  BackupLog fromMap(Map<String, dynamic> map) => BackupLog.fromMap(map);

  Future<BackupLog?> getLatest() async {
    final list = await query(orderBy: 'last_backup_at DESC', limit: 1);
    return list.isEmpty ? null : list.first;
  }

  /// The latest successful run, or null.
  Future<BackupLog?> getLatestSuccess() async {
    final list = await query(
        where: 'status = ?', whereArgs: [BackupStatus.success.dbName], orderBy: 'last_backup_at DESC', limit: 1);
    return list.isEmpty ? null : list.first;
  }

  /// Records a run. Not a shop-data write, so it works in read-only mode,
  /// where an owner can still back up (see WriteGuard).
  Future<void> add(BackupLog log) async {
    final map = toMap(log);
    await (await db).execute(
        'INSERT INTO backup_log (${map.keys.join(', ')}) VALUES (${List.filled(map.length, '?').join(', ')})',
        map.values.toList());
  }
}
