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
///
/// The subscription's staff seats head the list ("2 of 2 seats used"; staff
/// and unused codes hold seats), with Add seats (the subscription screen). A
/// smaller tier bought for the next renewal is announced with its date, and
/// the owner picks who keeps a seat then; staff already without a seat are
/// marked, and the owner can swap who has one.
class StaffScreen extends ConsumerStatefulWidget {
  const StaffScreen({super.key});

  @override
  ConsumerState<StaffScreen> createState() => _StaffScreenState();
}

class _StaffScreenState extends ConsumerState<StaffScreen> {
  ({List<StaffMember> members, List<StaffInvite> invites, ShopSeats? seats})? _data;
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
      ShopSeats? seats;
      try {
        seats = await repo.shopSeats(profileId);
      } on AuthFailure catch (_) {
        // A server without seats yet: the lists still show.
      }
      if (mounted) setState(() => _data = (members: members, invites: invites, seats: seats));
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

  /// Lets the owner pick up to [ShopSeats.keepLimit] staff who keep a seat.
  Future<void> _chooseWhoStays(String profileId, List<StaffMember> members, ShopSeats seats) async {
    final staff = members.where((m) => !m.isOwner).toList();
    final limit = seats.keepLimit;
    // Starts from the current choice, else those with a seat now.
    final chosen = <String>{
      ...(seats.keepStaff.any((id) => staff.any((m) => m.userId == id))
          ? seats.keepStaff.where((id) => staff.any((m) => m.userId == id))
          : staff.where((m) => !m.isSuspended).map((m) => m.userId)),
    }.take(limit).toSet();
    final result = await showDialog<Set<String>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Who keeps a seat?'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                Text('Choose up to ${_seatsLabel(limit)}. The others lose access to the shop until a seat is '
                    'free again; their data on the shop stays.'),
                const SizedBox(height: 8),
                for (final m in staff)
                  CheckboxListTile(
                    key: Key('keep-${m.userId}'),
                    value: chosen.contains(m.userId),
                    title: Text(m.email ?? 'Unknown account'),
                    onChanged: !chosen.contains(m.userId) && chosen.length >= limit
                        ? null
                        : (v) => setDialogState(() => v == true ? chosen.add(m.userId) : chosen.remove(m.userId)),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            TextButton(
              key: const Key('keepSave'),
              onPressed: () => Navigator.pop(ctx, chosen),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    await _change(profileId,
        () => ref.read(authRepositoryProvider).chooseStaffToKeep(profileId, result.toList()), 'Saved who keeps a seat');
  }

  static String _seatsLabel(int n) => n == 1 ? '1 staff member' : '$n staff';

  List<Widget> _seatTiles(String profileId, List<StaffMember> members, ShopSeats seats, TextStyle secondary) => [
        ListTile(
          key: const Key('seatCounter'),
          leading: const Icon(Icons.event_seat_outlined),
          title: Text('${seats.used} of ${seats.staffSeats} ${seats.staffSeats == 1 ? 'seat' : 'seats'} used'),
          subtitle: Text(
            [
              _seatsLabel(seats.staff),
              if (seats.invites > 0) '${seats.invites} unused ${seats.invites == 1 ? 'code' : 'codes'}',
              if (seats.suspended > 0) '${seats.suspended} without a seat',
            ].join(' · '),
            style: secondary,
          ),
          trailing: TextButton(
            key: const Key('addSeats'),
            onPressed: _busy ? null : () => context.go('/settings/license/subscribe'),
            child: const Text('Add seats'),
          ),
        ),
        if (seats.downgradeShortOfSeats)
          ListTile(
            key: const Key('downgradeWarning'),
            leading: Icon(Icons.warning_amber_rounded, color: context.colors.warning),
            title: Text('From ${seats.pendingFrom == null ? 'your next renewal' : _date.format(seats.pendingFrom!.toLocal())} '
                'you have ${seats.pendingStaffSeats} ${seats.pendingStaffSeats == 1 ? 'seat' : 'seats'}; '
                '${_seatsLabel(seats.staff)}'),
            subtitle: Text(
                'Choose who stays. Otherwise the most recently joined staff lose access then.', style: secondary),
          )
        else if (seats.suspended > 0)
          ListTile(
            key: const Key('suspendedNotice'),
            leading: Icon(Icons.person_off_outlined, color: context.colors.warning),
            title: Text('${_seatsLabel(seats.suspended)} without a seat'),
            subtitle: Text('They cannot use the shop. Add seats, or choose who has one.', style: secondary),
          ),
        if (seats.mustChoose)
          Padding(
            padding: const EdgeInsets.fromLTRB(72, 0, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton(
                key: const Key('chooseWhoStays'),
                onPressed: _busy ? null : () => _chooseWhoStays(profileId, members, seats),
                child: const Text('Choose who stays'),
              ),
            ),
          ),
      ];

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
          if (data.seats case final seats?) ...[
            _section('Seats'),
            ..._seatTiles(profileId, data.members, seats, secondary),
            const SizedBox(height: 16),
          ],
          _section('People with access'),
          for (final m in data.members)
            ListTile(
              leading: Icon(m.isOwner
                  ? Icons.storefront_rounded
                  : m.isSuspended
                      ? Icons.person_off_outlined
                      : Icons.person_outline_rounded),
              title: Text(m.email ?? 'Unknown account'),
              subtitle: Text([
                m.isOwner ? 'Owner' : 'Staff',
                if (m.isSuspended) 'no seat, cannot use the shop',
                if (m.joinedAt case final at?) 'joined ${_date.format(at.toLocal())}',
              ].join(' · '), style: m.isSuspended ? secondary.copyWith(color: context.colors.warning) : secondary),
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
