import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/db/data_exceptions.dart';
import '../../../core/db/database_helper.dart';
import '../../../core/db/rejected_changes.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/money.dart';
import '../../../core/utils/plural.dart';
import '../providers/rejected_providers.dart';
import 'change_description.dart';

/// "Not saved online": what the server refused and what waits for it, to send
/// again, correct or delete.
class RejectedScreen extends ConsumerStatefulWidget {
  const RejectedScreen({super.key, this.backPath = '/settings'});

  /// Where the back button goes.
  final String backPath;

  @override
  ConsumerState<RejectedScreen> createState() => _RejectedScreenState();
}

class _RejectedScreenState extends ConsumerState<RejectedScreen> {
  var _busy = false;

  MoneyFormat get _money =>
      ref.read(activeProfileProvider).value?.money ?? ref.read(lostShopProvider)?.money ?? MoneyFormat.fallback;

  /// [changes] as the confirmations list them.
  List<Widget> _listed(List<UnsentChange> changes, List<UnsentChange> all) {
    final showCost = ref.read(isOwnerProvider);
    return [
      for (final description in [
        for (final c in changes) describeChange(c, all, money: _money, showCost: showCost),
      ]) ...[
        const SizedBox(height: 12),
        Text('• ${description.title}'),
        for (final line in description.details) Text(line),
      ],
    ];
  }

  Future<void> _run(Future<void> Function() action, {String? done}) async {
    setState(() => _busy = true);
    String? error;
    try {
      await action();
    } on DataException catch (e) {
      error = e.message;
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() => _busy = false);
    ref.invalidate(unsentChangesProvider);
    final message = error ?? done;
    if (message == null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(message), backgroundColor: error == null ? null : context.colors.error));
  }

  /// Asks first when an edit or a removal would go: it may be older than what
  /// is saved online by now.
  Future<void> _sendAgain(RejectedCard card, List<UnsentChange> all) async {
    final sent = sendableChanges(card.changes, all);
    if (sent.any((c) => c.ops.any((o) => o.op == 'PATCH' || o.op == 'DELETE'))) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Send again?'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('These will be sent. They may replace newer changes already saved online.',
                    style: TextStyle(fontWeight: FontWeight.w700)),
                ..._listed(sent, all),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Send again')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    await _run(
        () async => sendRejectedAgain(await DatabaseHelper().database, card.id, {for (final c in sent) c.id}),
        done: 'Waiting to upload');
  }

  Future<void> _delete(RejectedCard card, List<RejectedCard> cards, List<UnsentChange> all) async {
    final doomed = deletedWith(card, cards);
    final sales = doomed.where((c) => c.isNewSale).toList();
    final salesTotal = sales.fold(0, (sum, c) => sum + (c.main.data?['total_minor'] as int? ?? 0));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete for good?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('These will be removed from this device and never saved online:'),
              ..._listed(doomed, all),
              if (sales.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  'This includes ${countLabel(sales.length, 'sale')} totalling ${_money.format(salesTotal)}.',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Delete for good', style: TextStyle(color: ctx.colors.error)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(() async =>
        deleteRejected(await DatabaseHelper().database, card.id, {for (final c in doomed) c.id}));
  }

  @override
  Widget build(BuildContext context) {
    final changes = ref.watch(unsentChangesProvider);
    // Rebuilds when the shop's currency or the role arrives.
    ref.watch(activeProfileProvider);
    final showCost = ref.watch(isOwnerProvider);

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => context.go(widget.backPath),
        ),
        title: const Text('Not saved online', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: changes.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('Error: $e')),
        data: (all) {
          if (all.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('Nothing here. Every refused change has been dealt with.',
                    textAlign: TextAlign.center),
              ),
            );
          }
          final cards = buildCards(all);
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            itemCount: cards.length,
            separatorBuilder: (_, _) => const SizedBox(height: 12),
            itemBuilder: (_, i) => _card(cards[i], cards, all, showCost),
          );
        },
      ),
    );
  }

  Widget _card(RejectedCard card, List<RejectedCard> cards, List<UnsentChange> all, bool showCost) {
    return Container(
      key: ValueKey(card.id),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: context.colors.card,
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _change(card.root, all, showCost),
          for (final c in card.dependents)
            Padding(
              padding: const EdgeInsets.only(top: 12, left: 16),
              child: _change(c, all, showCost),
            ),
          if (card.soldBeforeSizesRemoved) ...[
            const SizedBox(height: 12),
            Text(fixUnavailableReason,
                style: TextStyle(fontSize: 13, color: context.colors.warning)),
          ],
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            children: [
              TextButton(
                onPressed: _busy ? null : () => _delete(card, cards, all),
                child: Text('Delete', style: TextStyle(color: context.colors.error)),
              ),
              TextButton(
                onPressed: _busy ? null : () => _sendAgain(card, all),
                child: const Text('Send again'),
              ),
              // Fixing opens the product, which needs the shop on this device.
              if (card.canFix && ref.read(activeProfileProvider).value != null)
                FilledButton(
                  onPressed: _busy ? null : () => context.go('/settings/rejected/fix/${card.root.main.rowId}'),
                  child: const Text('Fix and send'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _change(UnsentChange change, List<UnsentChange> all, bool showCost) {
    final description = describeChange(change, all, money: _money, showCost: showCost);
    final secondary = TextStyle(fontSize: 13, color: context.colors.textSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(description.title,
            style: TextStyle(
                fontSize: 15, fontWeight: FontWeight.w700, color: context.colors.textPrimary)),
        for (final line in description.details) Text(line, style: secondary),
        for (final line in describeReason(change, all, money: _money))
          Text(line, style: TextStyle(fontSize: 13, color: context.colors.warning)),
      ],
    );
  }
}
