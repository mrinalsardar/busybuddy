import 'package:powersync/powersync.dart';

import 'image_queue.dart';
import 'rejected_changes.dart';

/// The account that owns the data on this device.
///
/// A forced sign-out keeps local data and the upload queue, so a different
/// account can sign in on top of them. Recording the owner lets sign-in
/// notice that, instead of showing one user's shop to another or uploading
/// their queued changes under the wrong token. The row is local-only and is
/// cleared together with the data.
class LocalOwner {
  const LocalOwner({required this.userId, this.email});

  final String userId;

  /// Shown to the user so they know which account to sign back in with.
  final String? email;

  static const _rowId = 'owner';

  /// The owner, or null when no account has claimed the data yet (a fresh
  /// install, or data from before owners were recorded).
  static Future<LocalOwner?> read(PowerSyncDatabase db) async {
    final row = await db.getOptional('SELECT user_id, email FROM local_owner WHERE id = ?', [_rowId]);
    final userId = row?['user_id'] as String?;
    return userId == null ? null : LocalOwner(userId: userId, email: row?['email'] as String?);
  }

  /// Makes [userId] the owner of the data.
  static Future<void> write(PowerSyncDatabase db, String userId, String? email) =>
      db.writeTransaction((tx) async {
        await tx.execute('DELETE FROM local_owner');
        await tx.execute(
            'INSERT INTO local_owner (id, user_id, email) VALUES (?, ?, ?)', [_rowId, userId, email]);
      });

  /// True while the device holds changes that are not saved on the server: row
  /// changes in the PowerSync queue, product image files in `image_queue`, or
  /// rejected and waiting changes (see rejected_changes.dart).
  static Future<bool> hasPendingUploads(PowerSyncDatabase db) async =>
      await db.getNextCrudTransaction() != null ||
      await db.getOptional('SELECT 1 FROM image_queue') != null ||
      (await db.readTransaction(loadUnsentChanges)).isNotEmpty;

  /// How many changes made on this device would be lost with its data: row
  /// changes in the PowerSync queue, product pictures not yet uploaded, and
  /// rejected and waiting changes. A picture removal is not counted: losing it
  /// only leaves an unused file on the server.
  static Future<({int changes, int pictures, int rejected})> unsentCounts(PowerSyncDatabase db) async {
    final changes = (await db.getUploadQueueStats()).count;
    final row = await db.get('SELECT COUNT(*) AS cnt FROM image_queue WHERE op = ?', [imageUpload]);
    final rejected = (await db.readTransaction(loadUnsentChanges)).length;
    return (changes: changes, pictures: row['cnt'] as int, rejected: rejected);
  }
}
