import 'package:busybuddy/core/models/models.dart';
import 'package:busybuddy/core/providers/core_providers.dart';
import 'package:busybuddy/core/router/app_router.dart';
import 'package:busybuddy/core/theme/theme_mode_provider.dart';
import 'package:busybuddy/features/profile/screens/business_details_screen.dart';
import 'package:busybuddy/features/settings/screens/settings_screen.dart';
import 'package:busybuddy/main.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _shop = BusinessProfile(
    id: 'shop-1', name: 'Shop', type: BusinessType.general, currency: 'KWD', currencyDecimals: 3);

/// Holds the profile in memory and keeps the one the user creates.
class _FakeProfile extends StateNotifier<AsyncValue<BusinessProfile?>>
    implements ActiveProfileNotifier {
  _FakeProfile(BusinessProfile? profile) : super(AsyncValue.data(profile));

  BusinessProfile? created;

  @override
  Future<void> setProfile(BusinessProfile profile) async {
    created = profile;
    state = AsyncValue.data(profile);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _pump(WidgetTester tester, _FakeProfile profile, Widget screen, {bool isOwner = true}) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  await tester.pumpWidget(ProviderScope(
    overrides: [
      preferencesProvider.overrideWithValue(prefs),
      activeProfileProvider.overrideWith((ref) => profile),
      isOwnerProvider.overrideWithValue(isOwner),
      routerProvider.overrideWithValue(GoRouter(routes: [
        GoRoute(path: '/', builder: (_, _) => screen),
      ])),
    ],
    child: const BusyBuddyApp(),
  ));
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, Key field, String option) async {
  await tester.tap(find.byKey(field));
  await tester.pumpAndSettle();
  await tester.tap(find.text(option).last);
  await tester.pumpAndSettle();
}

int _decimals(WidgetTester tester) =>
    tester.widget<DropdownButton<int>>(find.byType(DropdownButton<int>)).value!;

void main() {
  for (final isOwner in [true, false]) {
    testWidgets('Settings shows the currency read-only to the ${isOwner ? 'owner' : 'staff'}',
        (tester) async {
      await _pump(tester, _FakeProfile(_shop), const SettingsScreen(), isOwner: isOwner);

      final tile = find.byKey(const Key('currency'));
      expect(find.descendant(of: tile, matching: find.text('KWD · 3 decimal places')), findsOneWidget);
      expect(find.descendant(of: tile, matching: find.text('Fixed once the shop is created.')),
          findsOneWidget);
      expect(find.byType(DropdownButton<String>), findsNothing);
      expect(find.byType(DropdownButton<int>), findsNothing);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.byType(DropdownMenuItem<String>), findsNothing);
    });
  }

  testWidgets('a new shop gets the currency and decimals chosen when it is created', (tester) async {
    final profile = _FakeProfile(null);
    await _pump(tester, profile, const BusinessDetailsScreen(businessType: 'general'));
    expect(find.text("Currency and decimal places can't be changed after the shop is created."),
        findsOneWidget);
    expect(_decimals(tester), 2);

    // A currency brings its usual decimals, and they can be changed before the shop exists.
    await _choose(tester, const Key('currency'), 'JPY');
    expect(_decimals(tester), 0);
    await _choose(tester, const Key('currency'), 'KWD');
    expect(_decimals(tester), 3);
    await tester.tap(find.byType(DropdownButtonFormField<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2').last);
    await tester.pumpAndSettle();
    expect(_decimals(tester), 2);

    await tester.enterText(find.byType(TextFormField).first, 'Corner Shop');
    await tester.tap(find.text('Get Started'));
    // Not settled: the screen goes on showing its spinner.
    await tester.pump(const Duration(milliseconds: 100));

    expect(profile.created!.name, 'Corner Shop');
    expect((profile.created!.currency, profile.created!.currencyDecimals), ('KWD', 2));
  });
}
