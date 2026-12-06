import 'package:busybuddy/core/app_restart.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Page extends StatefulWidget {
  const _Page();

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  static var built = 0;
  static var disposed = 0;

  @override
  void initState() {
    super.initState();
    built++;
  }

  @override
  void dispose() {
    disposed++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const Text('app', textDirection: TextDirection.ltr);
}

void main() {
  testWidgets('replaceData takes the app down during the swap, then builds it anew', (tester) async {
    await tester.pumpWidget(AppRestart(builder: (_) => const _Page()));
    expect(_PageState.built, 1);
    final restart = tester.state<AppRestartState>(find.byType(AppRestart));

    var appGoneDuringSwap = false;
    var after = false;
    final done = restart.replaceData(() async {
      appGoneDuringSwap = _PageState.disposed == 1;
    }, after: () async => after = true);
    await tester.pump();
    await tester.pump();
    await done;
    await tester.pump();

    expect(appGoneDuringSwap, isTrue, reason: 'nothing holds the old data while it is replaced');
    expect(_PageState.built, 2);
    expect(find.text('app'), findsOneWidget);
    expect(after, isTrue);
  });

  testWidgets('a failed swap shows why and goes back to the app on request', (tester) async {
    await tester.pumpWidget(AppRestart(builder: (_) => const _Page()));
    final restart = tester.state<AppRestartState>(find.byType(AppRestart));
    final done = restart.replaceData(() async => throw Exception('disk full'));
    await tester.pump();
    await tester.pump();
    await done;
    await tester.pump();
    expect(find.byKey(const Key('restoreFailed')), findsOneWidget);
    expect(find.textContaining('disk full'), findsOneWidget);

    await tester.tap(find.text('Back to the app'));
    await tester.pump();
    expect(find.text('app'), findsOneWidget);
  });
}
