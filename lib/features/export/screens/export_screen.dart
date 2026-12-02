import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/export/csv_export.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/plural.dart';

/// Replaced in tests, which have no share sheet.
final shareCsvFilesProvider = Provider<ShareCsvFiles>((_) => shareCsvFiles);

/// Replaced in tests to write into a temp folder or to count rows quickly.
final csvExporterProvider = Provider<CsvExporter>((_) => CsvExporter());

/// Exports the shop's data as CSV files and opens the share sheet. It only
/// reads, so it works in read-only mode: an owner is never locked out of their
/// own data. Staff cannot export (shop-management data, owner-only).
class ExportScreen extends ConsumerStatefulWidget {
  const ExportScreen({super.key, this.backPath = '/settings'});

  final String backPath;

  @override
  ConsumerState<ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends ConsumerState<ExportScreen> {
  bool _running = false;
  String _step = '';
  int _rows = 0;
  List<ExportFile>? _done;
  Object? _error;

  Future<void> _run(BuildContext buttonContext) async {
    final profile = ref.read(activeProfileProvider).value;
    if (profile == null || _running) return;
    final box = buttonContext.findRenderObject() as RenderBox?;
    final origin = box == null ? null : box.localToGlobal(Offset.zero) & box.size;
    setState(() {
      _running = true;
      _done = null;
      _error = null;
      _step = '';
      _rows = 0;
    });
    try {
      final files = await ref.read(csvExporterProvider).export(profile.id, profile.money,
          onProgress: (label, rows) {
        if (mounted) {
          setState(() {
            _step = label;
            _rows = rows;
          });
        }
      });
      if (!mounted) return;
      setState(() => _done = files);
      await ref.read(shareCsvFilesProvider)(files, origin);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isOwner = ref.watch(isOwnerProvider);
    final roleLoading = ref.watch(shopRoleProvider).isLoading;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => context.go(widget.backPath),
        ),
        title: const Text('Export data', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: !isOwner
          ? Center(
              child: roleLoading
                  ? const CircularProgressIndicator()
                  : const Padding(
                      padding: EdgeInsets.all(24),
                      child: Text('Only the shop owner can export the shop\'s data.',
                          key: Key('exportOwnerOnly'), textAlign: TextAlign.center),
                    ),
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  'Saves your sales, sale items, stock, expenses, customers and suppliers as CSV files you can '
                  'open in Excel or Google Sheets, then lets you send or save them. Amounts are in the '
                  'shop\'s currency. It works even when the app is read-only.',
                ),
                const SizedBox(height: 16),
                Builder(
                  builder: (buttonContext) => FilledButton.icon(
                    key: const Key('exportButton'),
                    onPressed: _running ? null : () => _run(buttonContext),
                    icon: const Icon(Icons.ios_share_rounded),
                    label: Text(_done == null ? 'Export CSV files' : 'Export again'),
                  ),
                ),
                const SizedBox(height: 16),
                if (_running) ...[
                  const LinearProgressIndicator(key: Key('exportProgress')),
                  const SizedBox(height: 8),
                  Text(_step.isEmpty ? 'Starting…' : '$_step: ${countLabel(_rows, 'row')}',
                      key: const Key('exportStatus')),
                ] else if (_error != null)
                  Text('Could not export: $_error',
                      key: const Key('exportError'), style: TextStyle(color: context.colors.error))
                else if (_done != null) ...[
                  const Text('Exported:', key: Key('exportDone'), style: TextStyle(fontWeight: FontWeight.w700)),
                  for (final f in _done!) Text('${f.label}: ${countLabel(f.rows, 'row')}'),
                ],
              ],
            ),
    );
  }
}
