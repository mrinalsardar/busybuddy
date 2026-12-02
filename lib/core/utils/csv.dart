/// CSV writing for the data export (RFC 4180 quoting, opened by Excel).
library;

/// Written first in every file, so Excel reads the file as UTF-8 and keeps
/// non-ASCII names (Devanagari, Arabic, accents) intact.
const csvBom = '﻿';

/// Rows end in CRLF, as RFC 4180 and Excel expect.
const csvNewline = '\r\n';

/// One field, quoted when it holds a comma, quote, CR or LF, or has spaces
/// around it. Null is an empty field.
String csvField(String? value) {
  if (value == null || value.isEmpty) return '';
  final needsQuotes = value.contains(RegExp(r'[",\r\n]')) || value != value.trim();
  return needsQuotes ? '"${value.replaceAll('"', '""')}"' : value;
}

/// A free-text field typed by a person (name, note, category). A spreadsheet
/// runs a cell that starts with `=`, `+`, `-`, `@`, tab or CR as a formula, so
/// such a value gets a leading apostrophe. Opening a CSV shows that apostrophe
/// as part of the value, so a signed plain number ("+919876543210", "-5",
/// "-12.50"), which a spreadsheet reads as that same number, is left unchanged.
/// Anything else, even "+1-555-0100", keeps the apostrophe, since a spreadsheet
/// would compute it as arithmetic.
String csvText(String? value) {
  if (value == null || value.isEmpty) return '';
  final first = value.codeUnitAt(0);
  final risky = first == 0x3D || first == 0x2B || first == 0x2D || first == 0x40 || first == 0x09 || first == 0x0D;
  return csvField(risky && !_numberLike.hasMatch(value) ? "'$value" : value);
}

final _numberLike = RegExp(r'^[+-]?[0-9]+(\.[0-9]+)?$');

/// A finished row from already-formatted fields, with its line ending.
String csvRow(Iterable<String> fields) => '${fields.join(',')}$csvNewline';

/// A stored UTC timestamp as local ISO-8601 with the UTC offset, e.g.
/// "2026-12-02T14:30:00.123+05:30". Empty for null, and the raw text when it
/// does not parse, so nothing is silently lost.
String csvLocalTime(String? stored) {
  if (stored == null || stored.isEmpty) return '';
  final parsed = DateTime.tryParse(stored);
  if (parsed == null) return stored;
  final t = parsed.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final offset = t.timeZoneOffset;
  final minutes = offset.inMinutes.abs();
  final sign = offset.isNegative ? '-' : '+';
  final ms = t.millisecond.toString().padLeft(3, '0');
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)}'
      'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}.$ms'
      '$sign${two(minutes ~/ 60)}:${two(minutes % 60)}';
}
