import 'package:equatable/equatable.dart';
import '../db/db_time.dart';

/// What a run of the Google Drive backup ended with (`backup_log.status`).
enum BackupStatus {
  success('success'),
  failed('failed'),

  /// A background run could not get Drive access without the user: the app
  /// must be opened to reconnect.
  needsAttention('needs_attention'),

  /// The shop on this device was restored from a backup.
  restored('restored');

  const BackupStatus(this.dbName);
  final String dbName;

  static BackupStatus fromDb(Object? value) =>
      values.firstWhere((s) => s.dbName == value, orElse: () => BackupStatus.failed);
}

/// One run of the Google Drive backup (local-only table `backup_log`).
class BackupLog extends Equatable {
  final String id;
  final DateTime lastBackupAt;
  final String? driveFileId;
  final BackupStatus status;
  final String? googleAccountId;
  final DateTime? createdAt;

  /// On success: bytes of the shop's backup in Drive, snapshot and pictures.
  final int? sizeBytes;

  /// Why the run failed.
  final String? message;

  const BackupLog({required this.id, required this.lastBackupAt, this.driveFileId,
    required this.status, this.googleAccountId, this.createdAt, this.sizeBytes, this.message});

  Map<String, dynamic> toMap() => {
    'id': id, 'last_backup_at': toDbTime(lastBackupAt),
    'drive_file_id': driveFileId, 'status': status.dbName,
    'google_account_id': googleAccountId,
    'created_at': toDbTime(createdAt ?? DateTime.now()),
    'size_bytes': sizeBytes, 'message': message,
  };

  factory BackupLog.fromMap(Map<String, dynamic> map) => BackupLog(
    id: map['id'] as String,
    lastBackupAt: fromDbTime(map['last_backup_at'])!,
    driveFileId: map['drive_file_id'] as String?,
    status: BackupStatus.fromDb(map['status']),
    googleAccountId: map['google_account_id'] as String?,
    createdAt: fromDbTime(map['created_at']),
    sizeBytes: map['size_bytes'] as int?,
    message: map['message'] as String?,
  );

  @override
  List<Object?> get props => [id, lastBackupAt, status];
}
