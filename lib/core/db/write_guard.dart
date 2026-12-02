import 'data_exceptions.dart';

/// Whether shop data may be written on this device. The DAOs check it before
/// every write, as a backstop for the UI, which disables its write actions
/// from `canWriteProvider` (the one source; it keeps [allowed] in step).
///
/// Only the DAO layer's shop-data writes check it. Writes that are not shop
/// data stay possible when read-only: license state, theme, sign-out, the
/// local-only tables (`upload_error`, `image_queue`, `backup_log`,
/// `local_owner`), resending or discarding changes already in the upload queue
/// (`rejected_changes.dart`), and sync applying server data, which PowerSync
/// does outside the DAOs.
class WriteGuard {
  WriteGuard._();

  /// True until the license is known to forbid writing.
  static bool allowed = true;

  /// Throws [ReadOnlyException] unless writing is [allowed].
  static void require() {
    if (!allowed) throw const ReadOnlyException();
  }
}
