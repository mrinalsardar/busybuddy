import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/auth/auth_repository.dart';
import '../../../core/billing/billing.dart';
import '../../../core/billing/subscription.dart';
import '../../../core/db/license_state.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/plural.dart';

enum _Step { signIn, choose, activating, uploading }

/// Buys, renews or changes the monthly shop subscription (License B).
///
/// A device without an account (a trial or one-time license) first signs in
/// with an email code: the purchase belongs to that BusyBuddy account. The
/// session is held (see [AuthRepository.beginSubscribeSignIn]) until the
/// server confirms the subscription; then the device becomes kind
/// subscription and its shop, with every change made on it so far, uploads to
/// the account, with the number of changes left shown. Leaving before that
/// signs the account out again and changes nothing on the device.
///
/// The tiers and prices come from the store (RevenueCat offerings). A new
/// subscription for an owner who bought the one-time license uses the store's
/// offer for them, when there is one. On an existing subscription, a larger
/// tier applies at once and a smaller one at the next renewal.
class SubscribeScreen extends ConsumerStatefulWidget {
  const SubscribeScreen({
    super.key,
    this.pollInterval = const Duration(seconds: 3),
    this.pollTries = 20,
  });

  /// Wait between checks that the server has the purchase (RevenueCat's
  /// webhook usually arrives within seconds).
  final Duration pollInterval;
  final int pollTries;

  @override
  ConsumerState<SubscribeScreen> createState() => _SubscribeScreenState();
}

class _SubscribeScreenState extends ConsumerState<SubscribeScreen> {
  static final _date = DateFormat('d MMM yyyy');

  final _emailCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  late final AuthRepository _auth;
  late final AccountFlowNotifier _flow;
  late final bool _lifetimeOwner;

  var _step = _Step.choose;
  var _codeSent = false;
  var _busy = false;
  String? _error;

  /// This screen signed in, and the session is held until subscribed.
  var _held = false;
  var _subscribed = false;
  var _activationTimedOut = false;
  String? _userId;
  Future<({List<SubscriptionTier> tiers, StoreSubscription current, int? staff})>? _offer;
  int? _queueAtStart;

  String get _email => _emailCtrl.text.trim();
  String get _profileId => ref.read(activeProfileProvider).value?.id ?? '';
  String get _backPath => '/settings/license';

  @override
  void initState() {
    super.initState();
    _auth = ref.read(authRepositoryProvider);
    _flow = ref.read(accountFlowProvider.notifier);
    _lifetimeOwner = ref.read(licenseProvider).value?.kind == LicenseKind.oneTime;
    _userId = ref.read(authProvider);
    if (_userId == null) {
      _step = _Step.signIn;
      // Keeps the router from sending the device to /login once it becomes
      // an account, before its session is reported.
      Future.microtask(() {
        if (mounted && _flow.mounted) _flow.start(AccountFlow.subscribe);
      });
    } else {
      _loadOffer();
    }
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    if (_held && !_subscribed) unawaited(_auth.endSubscribeSignIn(subscribed: false));
    Future.microtask(() {
      if (_flow.mounted) _flow.endIf(AccountFlow.subscribe);
    });
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on AuthFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String message) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));

  // ── Sign-in ─────────────────────────────────────────

  Future<void> _sendCode() {
    if (!_email.contains('@')) {
      setState(() => _error = 'Enter a valid email address');
      return Future.value();
    }
    return _run(() async {
      await _auth.sendOtp(_email);
      if (mounted) setState(() => _codeSent = true);
    });
  }

  Future<void> _verify() {
    final code = _codeCtrl.text.trim();
    if (code.isEmpty) {
      setState(() => _error = 'Enter the code from the email');
      return Future.value();
    }
    return _run(() async {
      if (!_held) {
        await _auth.beginSubscribeSignIn();
        _held = true;
      }
      await _auth.verifyOtp(_email, code);
      final userId = _auth.userId;
      if (userId == null) throw const AuthFailure('Could not sign in. Please try again.');
      _userId = userId;
      await _checkAccount(userId);
    });
  }

  /// Signs the held session out and goes back to the email step with [message].
  Future<void> _refuseAccount(String message) async {
    await _auth.endSubscribeSignIn(subscribed: false);
    _held = false;
    _userId = null;
    if (!mounted) return;
    setState(() {
      _codeSent = false;
      _codeCtrl.clear();
      _step = _Step.signIn;
    });
    throw AuthFailure(message);
  }

  /// After signing in: the account must be the one that owns this device's
  /// data (if any), and have no other shop online. A purchase already made
  /// (an earlier attempt that did not finish) skips to the activation.
  Future<void> _checkAccount(String userId) async {
    final owner = await ref.refresh(localOwnerProvider.future);
    if (owner != null && owner.userId != userId) {
      return _refuseAccount("This shop's data belongs to ${owner.email ?? 'another account'}. "
          'Sign in with that account to subscribe.');
    }
    final claim = await _auth.claimSubscription(_profileId);
    if (claim.otherShop && !claim.status.subscribed) {
      // The account would open its other shop on this phone, not this one.
      return _refuseAccount('$_email already owns or works in a shop online. One subscription covers one '
          'shop: sign in with another email for this shop.');
    }
    if (claim.status.subscribed) return _activate();
    if (mounted) setState(() => _step = _Step.choose);
    _loadOffer();
  }

  // ── Choosing and buying ─────────────────────────────

  void _loadOffer() {
    final userId = _userId!;
    final repo = ref.read(subscriptionRepositoryProvider);
    // Staff count for the downgrade warning: only a shop already online has it.
    final online = !_held && _profileId.isNotEmpty;
    setState(() {
      _offer = () async {
        final tiers = await repo.tiers(lifetimeOwner: _lifetimeOwner);
        final current = await repo.current(userId);
        int? staff;
        if (online && current.active) {
          try {
            staff = (await _auth.shopSeats(_profileId)).staff;
          } on AuthFailure catch (_) {}
        }
        return (tiers: tiers, current: current, staff: staff);
      }();
    });
  }

  Future<void> _choose(SubscriptionTier tier, StoreSubscription current, int? staff) async {
    if (current.active) {
      final seats = tierStaffSeats(current.productId) ?? 0;
      if (tier.staffSeats == seats) return;
      final upgrade = tier.staffSeats > seats;
      final when = current.expiresAt == null ? 'your next renewal' : _date.format(current.expiresAt!.toLocal());
      final body = upgrade
          ? 'Your plan includes ${countLabel(tier.staffSeats, 'staff member', 'staff')} from now on. '
              'Google Play charges the difference for the rest of this month, then ${tier.price} a month.'
          : [
              'From $when your plan includes ${countLabel(tier.staffSeats, 'staff member', 'staff')}, '
                  'for ${tier.price} a month.',
              if (staff != null && staff > tier.staffSeats)
                'You have $staff staff now. Choose who stays on the Staff screen before then; '
                    'otherwise the most recently joined lose access.',
            ].join(' ');
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(upgrade ? 'Add seats now?' : 'Fewer seats from $when?'),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(
                key: const Key('confirmChange'),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(upgrade ? 'Add seats' : 'Change plan')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await _buy(tier);
  }

  Future<void> _buy(SubscriptionTier tier) => _run(() async {
        final result = await ref.read(subscriptionRepositoryProvider).buy(_userId!, tier);
        if (!mounted) return;
        switch (result.outcome) {
          case BillingOutcome.success || BillingOutcome.alreadyOwned:
            switch (result.change) {
              case SubscriptionChange.none:
                await _activate();
              case SubscriptionChange.upgrade:
                _toast('Your plan now includes ${countLabel(tier.staffSeats, 'staff member', 'staff')}.');
                context.go('/settings/staff');
              case SubscriptionChange.downgrade:
                final at = result.effectiveAt;
                _toast('From ${at == null ? 'your next renewal' : _date.format(at.toLocal())} your plan includes '
                    '${countLabel(tier.staffSeats, 'staff member', 'staff')}.');
                context.go('/settings/staff');
            }
          case BillingOutcome.pending:
            throw const AuthFailure('Your payment is pending. The subscription starts once Google Play confirms '
                'it, which can take a while for some payment methods. Come back here to finish then.');
          case BillingOutcome.cancelled:
            _toast('Purchase cancelled. You were not charged.');
          case BillingOutcome.networkError:
            throw const AuthFailure('Could not reach Google Play. Check your internet connection and try again.');
          case BillingOutcome.unavailable:
            throw const AuthFailure('Google Play purchases are not available on this phone. '
                'Check that the Play Store is installed and signed in, then try again.');
          case BillingOutcome.notOwned || BillingOutcome.failed:
            throw const AuthFailure('The purchase could not be completed. Please try again later.');
        }
      });

  // ── Activation and upload ───────────────────────────

  /// Waits until the server has the subscription (the store tells it through
  /// RevenueCat's webhook), then makes this device a subscription device.
  Future<void> _activate() async {
    setState(() {
      _step = _Step.activating;
      _activationTimedOut = false;
    });
    for (var i = 0; i < widget.pollTries; i++) {
      if (i > 0) await Future<void>.delayed(widget.pollInterval);
      if (!mounted) return;
      final SubscriptionClaim claim;
      try {
        claim = await _auth.claimSubscription(_profileId);
      } on AuthFailure catch (_) {
        continue;
      }
      if (!claim.status.subscribed) continue;
      await ref.read(licenseProvider.notifier).markSubscribed();
      _subscribed = true;
      if (_held) {
        _held = false;
        await _auth.endSubscribeSignIn(subscribed: true);
      } else {
        await _auth.resumeSync();
      }
      if (mounted) setState(() => _step = _Step.uploading);
      return;
    }
    if (mounted) setState(() => _activationTimedOut = true);
  }

  // ── UI ──────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final Widget body;
    if (!_auth.enabled) {
      body = _message(Icons.cloud_off_rounded, 'Subscriptions need the online version of BusyBuddy.');
    } else if (!ref.watch(subscriptionRepositoryProvider).available && _step != _Step.uploading) {
      body = _message(Icons.block_rounded, 'Subscriptions are not available in this version of the app.');
    } else {
      body = switch (_step) {
        _Step.signIn => _signIn(),
        _Step.choose => _choices(),
        _Step.activating => _activating(),
        _Step.uploading => _uploading(),
      };
    }
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => context.go(_backPath),
        ),
        title: const Text('Monthly subscription', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(child: body),
    );
  }

  Widget _message(IconData icon, String text) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 40, color: context.colors.textSecondary),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center),
          ]),
        ),
      );

  Widget _errorText() => _error == null
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(_error!, key: const Key('subscribeError'), style: TextStyle(color: context.colors.error)),
        );

  Widget _signIn() => ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('Sign in to subscribe',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: context.colors.textPrimary)),
          const SizedBox(height: 8),
          Text(
            _codeSent
                ? 'We emailed a code to $_email.'
                : 'The subscription belongs to your BusyBuddy account, so your shop syncs to it and your staff '
                    'can join. We email you a one-time code; no password needed. Your shop stays on this phone '
                    'and is uploaded to your account once you have subscribed.',
            style: TextStyle(fontSize: 15, color: context.colors.textSecondary),
          ),
          const SizedBox(height: 24),
          if (!_codeSent)
            TextField(
              key: const Key('subscribeEmail'),
              controller: _emailCtrl,
              enabled: !_busy,
              keyboardType: TextInputType.emailAddress,
              autofillHints: const [AutofillHints.email],
              decoration: const InputDecoration(hintText: 'you@example.com', prefixIcon: Icon(Icons.mail_outline_rounded)),
              onSubmitted: (_) => _sendCode(),
            )
          else
            TextField(
              key: const Key('subscribeCode'),
              controller: _codeCtrl,
              enabled: !_busy,
              keyboardType: TextInputType.number,
              autofillHints: const [AutofillHints.oneTimeCode],
              decoration: const InputDecoration(hintText: 'Code', prefixIcon: Icon(Icons.pin_outlined)),
              onSubmitted: (_) => _verify(),
            ),
          _errorText(),
          const SizedBox(height: 24),
          SizedBox(
            height: 52,
            child: ElevatedButton(
              key: const Key('subscribeSignIn'),
              onPressed: _busy ? null : (_codeSent ? _verify : _sendCode),
              child: _busy
                  ? SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2.5, color: context.colors.buttonSpinner))
                  : Text(_codeSent ? 'Verify' : 'Send code'),
            ),
          ),
          if (_codeSent)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                        _codeSent = false;
                        _codeCtrl.clear();
                        _error = null;
                      }),
              child: const Text('Change email'),
            ),
        ],
      );

  Widget _choices() {
    final offer = _offer;
    if (offer == null) return const Center(child: CircularProgressIndicator());
    return FutureBuilder(
      future: offer,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Text('Could not load the plans from Google Play. Check your connection.',
                    textAlign: TextAlign.center),
                const SizedBox(height: 12),
                FilledButton(onPressed: _loadOffer, child: const Text('Try again')),
              ]),
            ),
          );
        }
        final data = snapshot.data;
        if (data == null) return const Center(child: CircularProgressIndicator());
        final secondary = TextStyle(fontSize: 13, color: context.colors.textSecondary);
        final current = data.current;
        final currentSeats = current.active ? tierStaffSeats(current.productId) : null;
        return ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Text(
                current.active
                    ? 'Change how many staff can use your shop. More seats apply at once; fewer seats apply '
                        'from your next renewal.'
                    : 'Each plan includes you, the owner, plus staff on their own phones. Your shop syncs to your '
                        'account. Billed monthly by Google Play; cancel any time in Google Play.',
                style: secondary,
              ),
            ),
            if (data.tiers.isEmpty)
              ListTile(title: Text('No plans are available right now. Please try again later.', style: secondary)),
            for (final tier in data.tiers)
              ListTile(
                key: Key('tier-${tier.staffSeats}'),
                enabled: !_busy,
                leading: const Icon(Icons.groups_outlined),
                title: Text('You + ${countLabel(tier.staffSeats, 'staff member', 'staff')}'),
                subtitle: Text(_priceText(tier, current.active)),
                trailing: currentSeats == tier.staffSeats
                    ? Text('Current plan', style: TextStyle(fontWeight: FontWeight.w700, color: context.colors.accent))
                    : const Icon(Icons.chevron_right_rounded),
                onTap: _busy || currentSeats == tier.staffSeats ? null : () => _choose(tier, current, data.staff),
              ),
            if (_busy)
              const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator())),
            Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: _errorText()),
          ],
        );
      },
    );
  }

  /// The price line of [tier]; the one-time owners' offer first, if any (a new
  /// subscription only).
  String _priceText(SubscriptionTier tier, bool changing) {
    final offer = tier.offer;
    if (offer == null || changing) return '${tier.price} a month';
    final cycles = offer.cycles;
    final length = switch (offer.billingPeriod) {
      'P1M' when cycles != null => 'for the first ${countLabel(cycles, 'month')}',
      'P1Y' when cycles != null => 'for the first ${countLabel(cycles, 'year')}',
      _ => 'at first',
    };
    return 'Lifetime license owners: ${offer.price} $length, then ${tier.price} a month';
  }

  Widget _activating() => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: _activationTimedOut
                ? [
                    Icon(Icons.hourglass_top_rounded, size: 40, color: context.colors.textSecondary),
                    const SizedBox(height: 12),
                    const Text(
                      'Google Play took your payment, but your subscription is not confirmed yet. This can take a '
                      'few minutes. Your shop stays on this phone meanwhile.',
                      key: Key('activationTimedOut'),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    FilledButton(onPressed: _activate, child: const Text('Check again')),
                  ]
                : const [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Starting your subscription...', key: Key('activating')),
                  ],
          ),
        ),
      );

  Widget _uploading() {
    final count = ref.watch(uploadQueueCountProvider).value;
    if (count != null) _queueAtStart ??= count;
    final start = _queueAtStart ?? 0;
    final done = count == 0;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(done ? Icons.cloud_done_rounded : Icons.cloud_upload_rounded,
                size: 48, color: done ? context.colors.success : context.colors.accent),
            const SizedBox(height: 12),
            Text(done ? 'Your shop is online' : 'Uploading your shop',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            if (count == null)
              const LinearProgressIndicator()
            else if (!done) ...[
              LinearProgressIndicator(
                  key: const Key('uploadProgress'), value: start <= 0 ? null : (1 - count / start).clamp(0.0, 1.0)),
              const SizedBox(height: 8),
              Text('${countLabel(count, 'change')} left to upload.', key: const Key('uploadCount')),
              const SizedBox(height: 4),
              Text('You can keep using the app; the upload continues in the background while you are online.',
                  textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: context.colors.textSecondary)),
            ] else
              const Text('Your subscription is active and everything on this phone is saved to your account.',
                  textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(onPressed: () => context.go(_backPath), child: const Text('Done')),
          ],
        ),
      ),
    );
  }
}
