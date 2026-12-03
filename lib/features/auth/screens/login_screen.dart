import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/auth/auth_repository.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';

/// Email one-time-code sign-in. Step 1 asks for the email and sends a code;
/// step 2 asks for the code. A successful sign-in changes [authProvider], and
/// the router leaves this screen.
///
/// Reached from onboarding through an [AccountFlow], the user can go back,
/// which ends the flow. A device in account mode has no way back: it needs
/// its account.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _emailCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  bool _codeSent = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  String get _email => _emailCtrl.text.trim();

  /// Runs [action] with the busy flag and error message handled.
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

  Future<void> _sendCode() {
    if (!_email.contains('@')) {
      setState(() => _error = 'Enter a valid email address');
      return Future.value();
    }
    return _run(() async {
      await ref.read(authRepositoryProvider).sendOtp(_email);
      if (mounted) setState(() => _codeSent = true);
    });
  }

  Future<void> _verify() {
    final code = _codeCtrl.text.trim();
    if (code.isEmpty) {
      setState(() => _error = 'Enter the code from the email');
      return Future.value();
    }
    return _run(() => ref.read(authRepositoryProvider).verifyOtp(_email, code));
  }

  @override
  Widget build(BuildContext context) {
    final flow = ref.watch(accountFlowProvider);
    final canGoBack = flow != null && ref.watch(accountModeProvider) == false;
    return PopScope(
      canPop: !canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) ref.read(accountFlowProvider.notifier).end();
      },
      child: Scaffold(
        appBar: canGoBack
            ? AppBar(
                leading: IconButton(
                  key: const Key('loginBack'),
                  icon: const Icon(Icons.arrow_back_rounded),
                  onPressed: () => ref.read(accountFlowProvider.notifier).end(),
                ),
              )
            : null,
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(height: canGoBack ? 8 : 64),
                Text(flow == AccountFlow.join ? 'Sign in to\njoin a shop' : 'Sign in to\nBusyBuddy',
                    style: TextStyle(
                        fontSize: 34,
                        fontWeight: FontWeight.w800,
                        color: context.colors.textPrimary,
                        height: 1.15)),
                const SizedBox(height: 8),
                Text(
                  _codeSent
                      ? 'We emailed a code to $_email.'
                      : flow == AccountFlow.join
                          ? 'Then enter the invite code from the shop owner. We email you a one-time code. '
                              'No password needed.'
                          : 'We email you a one-time code. No password needed.',
                  style: TextStyle(fontSize: 15, color: context.colors.textSecondary),
                ),
                const SizedBox(height: 32),
                if (!_codeSent)
                  TextField(
                    key: const Key('email'),
                    controller: _emailCtrl,
                    enabled: !_busy,
                    keyboardType: TextInputType.emailAddress,
                    autofillHints: const [AutofillHints.email],
                    decoration: const InputDecoration(
                      hintText: 'you@example.com',
                      prefixIcon: Icon(Icons.mail_outline_rounded),
                    ),
                    onSubmitted: (_) => _sendCode(),
                  )
                else
                  TextField(
                    key: const Key('code'),
                    controller: _codeCtrl,
                    enabled: !_busy,
                    keyboardType: TextInputType.number,
                    autofillHints: const [AutofillHints.oneTimeCode],
                    decoration: const InputDecoration(
                      hintText: 'Code',
                      prefixIcon: Icon(Icons.pin_outlined),
                    ),
                    onSubmitted: (_) => _verify(),
                  ),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(_error!, style: TextStyle(color: context.colors.error)),
                ],
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _busy ? null : (_codeSent ? _verify : _sendCode),
                    child: _busy
                        ? SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2.5, color: context.colors.buttonSpinner))
                        : Text(_codeSent ? 'Verify' : 'Send code'),
                  ),
                ),
                if (_codeSent) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      TextButton(
                        onPressed: _busy ? null : _sendCode,
                        child: const Text('Resend code'),
                      ),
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
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
