import 'package:intl/intl.dart';

/// "4.2 MB", for the backup size in Settings.
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
}

/// "6 Dec 2026, 14:05" in local time.
String formatBackupTime(DateTime t) => DateFormat('d MMM yyyy, HH:mm').format(t.toLocal());
