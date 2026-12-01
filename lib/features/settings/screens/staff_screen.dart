import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/auth/auth_repository.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/theme/app_colors.dart';

/// Owner only: who has access to the shop, and the invite codes that can
/// still be used. The owner removes staff and cancels codes here. Both lists
/// come from the server, so this needs a connection.
class StaffScreen extends ConsumerStatefulWidget {
  const StaffScreen({super.key});

  @override
  ConsumerState<StaffScreen> createState() => _StaffScreenState();
}

class _StaffScreenState extends ConsumerState<StaffScreen> {
  ({List<StaffMember> members, List<StaffInvite> invites})? _data;
  String? _error;
  var _busy = false;
  String? _loadedFor;

  static final _date = DateFormat('dd MMM yyyy');

  Future<void> _load(String profileId) async {
    setState(() => _error = null);
    final repo = ref.read(authRepositoryProvider);
    try {
      final members = await repo.listMembers(profileId);
      final invites = await repo.listInvites(profileId);
      if (mounted) setState(() => _data = (members: members, invites: invites));
    } on AuthFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<bool> _confirm(String title, String body, String action, {String cancel = 'Cancel'}) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(cancel)),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(action, style: TextStyle(color: ctx.colors.error)),
            ),
          ],
        ),
      ) ==
      true;

  /// Runs [change] on the server, then reloads the lists.
  Future<void> _change(String profileId, Future<void> Function() change, String done) async {
    setState(() => _busy = true);
    String? error;
    try {
      await change();
    } on AuthFailure catch (e) {
      error = e.message;
    }
    if (!mounted) return;
    await _load(profileId);
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(error ?? done), backgroundColor: error == null ? null : context.colors.error));
  }

  Future<void> _remove(String profileId, String shopName, StaffMember member) async {
    final name = member.email ?? 'this staff member';
    final confirmed = await _confirm(
      'Remove $name?',
      'They lose access to $shopName the next time their device syncs. Changes on their device '
          'that are not saved online yet will not reach the shop. You can invite them again later.',
      'Remove',
    );
    if (!confirmed || !mounted) return;
    await _change(profileId, () => ref.read(authRepositoryProvider).removeMember(profileId, member.userId),
        '$name was removed');
  }

  Future<void> _revoke(String profileId, StaffInvite invite) async {
    final confirmed = await _confirm(
      'Cancel invite code ${invite.code}?',
      'Nobody can join the shop with this code any more.',
      'Cancel code',
      cancel: 'Keep',
    );
    if (!confirmed || !mounted) return;
    await _change(profileId, () => ref.read(authRepositoryProvider).revokeInvite(profileId, invite.code),
        'Invite code cancelled');
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(activeProfileProvider).value;
    final role = ref.watch(shopRoleProvider);
    final Widget body;
    if (profile == null || !role.hasValue) {
      body = const Center(child: CircularProgressIndicator());
    } else if (role.value != ShopRole.owner) {
      body = const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('Only the shop owner can manage staff.', textAlign: TextAlign.center),
        ),
      );
    } else {
      if (_loadedFor != profile.id) {
        // Loads once the shop and the owner role are known.
        _loadedFor = profile.id;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _load(profile.id);
        });
      }
      body = _body(profile.id, profile.name);
    }

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => context.go('/settings'),
        ),
        title: const Text('Staff', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: body,
    );
  }

  Widget _body(String profileId, String shopName) {
    final error = _error;
    final data = _data;
    if (error != null && data == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(onPressed: () => _load(profileId), child: const Text('Try again')),
            ],
          ),
        ),
      );
    }
    if (data == null) return const Center(child: CircularProgressIndicator());
    final secondary = TextStyle(fontSize: 13, color: context.colors.textSecondary);
    return RefreshIndicator(
      onRefresh: () => _load(profileId),
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          if (error != null)
            ListTile(
              leading: Icon(Icons.error_outline_rounded, color: context.colors.error),
              title: Text('This list may be out of date. $error',
                  style: TextStyle(color: context.colors.error)),
              subtitle: Text('Pull down to try again.', style: secondary),
            ),
          _section('People with access'),
          for (final m in data.members)
            ListTile(
              leading: Icon(m.isOwner ? Icons.storefront_rounded : Icons.person_outline_rounded),
              title: Text(m.email ?? 'Unknown account'),
              subtitle: Text([
                m.isOwner ? 'Owner' : 'Staff',
                if (m.joinedAt case final at?) 'joined ${_date.format(at.toLocal())}',
              ].join(' · '), style: secondary),
              trailing: m.isOwner
                  ? null
                  : TextButton(
                      onPressed: _busy ? null : () => _remove(profileId, shopName, m),
                      child: Text('Remove', style: TextStyle(color: context.colors.error)),
                    ),
            ),
          const SizedBox(height: 16),
          _section('Unused invite codes'),
          if (data.invites.isEmpty)
            ListTile(title: Text('No unused invite codes.', style: secondary))
          else
            for (final i in data.invites)
              ListTile(
                leading: const Icon(Icons.vpn_key_outlined),
                title: Text(i.code,
                    style: const TextStyle(fontWeight: FontWeight.w700, letterSpacing: 2)),
                subtitle: Text('Expires ${_date.format(i.expiresAt.toLocal())}', style: secondary),
                trailing: TextButton(
                  onPressed: _busy ? null : () => _revoke(profileId, i),
                  child: Text('Cancel code', style: TextStyle(color: context.colors.error)),
                ),
              ),
        ],
      ),
    );
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Text(
          title,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: context.colors.textSecondary,
          ),
        ),
      );
}
