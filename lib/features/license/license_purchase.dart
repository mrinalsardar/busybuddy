import '../../core/billing/billing.dart';
import '../../core/providers/license_provider.dart';

/// What a purchase or restore did, with a message fit to show the user.
class PurchaseReport {
  const PurchaseReport(this.message, {this.unlocked = false, this.pending = false});

  final String message;

  /// The device now has the one-time license.
  final bool unlocked;

  /// A payment is waiting for the store's confirmation; nothing is unlocked.
  final bool pending;
}

/// Buys the lifetime license through [billing] and records it in [license].
/// A pending payment unlocks nothing: the license follows when the store
/// reports it complete (see [licenseProvider]).
Future<PurchaseReport> buyLifetime(BillingRepository billing, LicenseNotifier license) async {
  final result = await billing.buyLifetime();
  switch (result.outcome) {
    case BillingOutcome.success:
      return await _unlock(license, result.purchaseToken)
          ? const PurchaseReport('Thank you! The lifetime license is unlocked on this device.', unlocked: true)
          : _notRecorded;
    case BillingOutcome.alreadyOwned:
      final restored = await billing.restore();
      if (restored.outcome == BillingOutcome.success && await _unlock(license, restored.purchaseToken)) {
        return const PurchaseReport('You already own the lifetime license. It is unlocked on this device again.',
            unlocked: true);
      }
      return const PurchaseReport(
          'This Google account already owns the lifetime license. Tap Restore purchase to unlock it.');
    case BillingOutcome.pending:
      return const PurchaseReport(
          'Your payment is pending. The license unlocks once Google Play confirms the payment, which can take '
          'a while for some payment methods. Nothing changes until then.',
          pending: true);
    case BillingOutcome.cancelled:
      return const PurchaseReport('Purchase cancelled. You were not charged.');
    case BillingOutcome.networkError:
      return _offline;
    case BillingOutcome.unavailable:
      return _unavailable;
    case BillingOutcome.notOwned:
    case BillingOutcome.failed:
      return const PurchaseReport('The purchase could not be completed. Please try again later.');
  }
}

/// Looks up a lifetime license bought with the Google account on this phone,
/// e.g. on a new phone, and unlocks the device if there is one.
Future<PurchaseReport> restoreLifetime(BillingRepository billing, LicenseNotifier license) async {
  final result = await billing.restore();
  switch (result.outcome) {
    case BillingOutcome.success:
    case BillingOutcome.alreadyOwned:
      return await _unlock(license, result.purchaseToken)
          ? const PurchaseReport('Purchase restored. The lifetime license is unlocked on this device.',
              unlocked: true)
          : _notRecorded;
    case BillingOutcome.notOwned:
      return const PurchaseReport('No lifetime license was found for the Google account on this phone. '
          'If you bought it with another Google account, add that account in Google Play and try again.');
    case BillingOutcome.pending:
      return const PurchaseReport(
          'Your payment is still pending. The license unlocks once Google Play confirms the payment.',
          pending: true);
    case BillingOutcome.networkError:
      return _offline;
    case BillingOutcome.unavailable:
      return _unavailable;
    case BillingOutcome.cancelled:
    case BillingOutcome.failed:
      return const PurchaseReport('Your purchase could not be restored. Please try again later.');
  }
}

Future<bool> _unlock(LicenseNotifier license, String? purchaseToken) =>
    license.applyEntitlement(Entitlement(EntitlementState.active, purchaseToken: purchaseToken));

const _offline =
    PurchaseReport('Could not reach Google Play. Check your internet connection and try again.');

const _unavailable = PurchaseReport('Google Play purchases are not available on this phone. '
    'Check that the Play Store is installed and signed in, then try again.');

const _notRecorded = PurchaseReport('The purchase went through, but this device could not be unlocked. '
    'Tap Restore purchase to try again.');
