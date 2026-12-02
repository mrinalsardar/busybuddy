import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';
import '../../../core/models/business_profile.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/providers/license_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/money.dart';

class BusinessDetailsScreen extends ConsumerStatefulWidget {
  final String businessType;
  const BusinessDetailsScreen({super.key, required this.businessType});

  @override
  ConsumerState<BusinessDetailsScreen> createState() => _BusinessDetailsScreenState();
}

class _BusinessDetailsScreenState extends ConsumerState<BusinessDetailsScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameCtrl = TextEditingController();
  String _currency = 'INR';
  int _decimals = currencyDecimals['INR']!;
  final _taxLabelCtrl = TextEditingController(text: 'GST');
  bool _saving = false;

  BusinessType get _type =>
      BusinessType.values.firstWhere((e) => e.name == widget.businessType);

  @override
  void dispose() {
    _nameCtrl.dispose();
    _taxLabelCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);

    final profile = BusinessProfile(
      id: const Uuid().v4(),
      name: _nameCtrl.text.trim(),
      type: _type,
      currency: _currency,
      currencyDecimals: _decimals,
      taxLabel: _taxLabelCtrl.text.trim(),
      variantSupport: _type.hasVariantSupport,
      expiryTracking: _type.hasExpiryTracking,
      createdAt: DateTime.now(),
    );

    try {
      await ref.read(activeProfileProvider.notifier).setProfile(profile);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not save profile: $e'), backgroundColor: context.colors.error),
      );
      return;
    }
    if (mounted) context.go('/');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => context.go('/onboarding'),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 8),
                // Header
                Row(
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: AppTheme.primaryPurple.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Center(
                        child: Text(_type.icon, style: const TextStyle(fontSize: 28)),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _type.label,
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            color: context.colors.textPrimary,
                          ),
                        ),
                        Text(
                          'Set up your business',
                          style: TextStyle(
                            fontWeight: FontWeight.w400,
                            fontSize: 14,
                            color: context.colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 32),

                // Features enabled banner
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: context.colors.accent.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                    border: Border.all(color: context.colors.accent.withValues(alpha: 0.25)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.auto_awesome, color: context.colors.accent, size: 20),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          _type.hasVariantSupport
                              ? 'Size & color variants enabled'
                              : _type.hasExpiryTracking
                                  ? 'Expiry date tracking enabled'
                                  : 'Standard product management',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: context.colors.accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 28),

                // Form fields
                _label('Business Name'),
                const SizedBox(height: 8),
                TextFormField(
                  controller: _nameCtrl,
                  textCapitalization: TextCapitalization.words,
                  decoration: const InputDecoration(
                    hintText: 'e.g. My Awesome Store',
                    prefixIcon: Icon(Icons.store_rounded),
                  ),
                  validator: (v) =>
                      (v == null || v.trim().isEmpty) ? 'Required' : null,
                ),
                const SizedBox(height: 20),

                _label('Currency'),
                const SizedBox(height: 8),
                // Fixed once the shop is created (shown read-only in Settings).
                DropdownButtonFormField<String>(
                  key: const Key('currency'),
                  initialValue: _currency,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.currency_exchange_rounded),
                  ),
                  items: [
                    for (final code in currencyDecimals.keys)
                      DropdownMenuItem(value: code, child: Text(code)),
                  ],
                  onChanged: (code) => setState(() {
                    _currency = code!;
                    _decimals = currencyDecimals[code]!;
                  }),
                ),
                const SizedBox(height: 20),

                _label('Decimal places'),
                const SizedBox(height: 8),
                DropdownButtonFormField<int>(
                  // A new currency resets it to that currency's default.
                  key: ValueKey('decimals-$_currency'),
                  initialValue: _decimals,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.pin_outlined),
                  ),
                  items: [
                    for (var d = 0; d <= 3; d++) DropdownMenuItem(value: d, child: Text('$d')),
                  ],
                  onChanged: (d) => setState(() => _decimals = d!),
                ),
                const SizedBox(height: 8),
                Text(
                  "Currency and decimal places can't be changed after the shop is created.",
                  style: TextStyle(fontSize: 13, color: context.colors.textSecondary),
                ),
                const SizedBox(height: 20),

                _label('Tax Label'),
                const SizedBox(height: 8),
                TextFormField(
                  controller: _taxLabelCtrl,
                  decoration: const InputDecoration(
                    hintText: 'GST',
                    prefixIcon: Icon(Icons.receipt_long_rounded),
                  ),
                ),
                const SizedBox(height: 40),

                // Save button
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _saving || !ref.watch(canWriteProvider) ? null : _save,
                    child: _saving
                        ? SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              color: context.colors.buttonSpinner,
                            ),
                          )
                        : const Text('Get Started'),
                  ),
                ),
                const SizedBox(height: 32),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _label(String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: context.colors.textSecondary,
        letterSpacing: 0.5,
      ),
    );
  }
}
