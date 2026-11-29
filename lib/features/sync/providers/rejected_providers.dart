import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/database_helper.dart';
import '../../../core/db/rejected_changes.dart';
import '../../../core/providers/watch_tables.dart';

/// The changes that are not saved on the server, oldest first.
final unsentChangesProvider = FutureProvider<List<UnsentChange>>((ref) async {
  watchTables(ref, {'upload_error'});
  return (await DatabaseHelper().database).readTransaction(loadUnsentChanges);
});

/// How many of them there are; 0 until they are read.
final unsentCountProvider =
    Provider<int>((ref) => ref.watch(unsentChangesProvider).value?.length ?? 0);
