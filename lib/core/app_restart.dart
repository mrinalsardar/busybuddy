import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'theme/app_theme.dart';

/// Holds the whole app ([builder]: the ProviderScope and everything under it)
/// so that it can be rebuilt from scratch, as after a restart.
///
/// [replaceData] is how a restore swaps the database: the app is taken down
/// first, so no provider, stream or screen holds the old database while it is
/// replaced, then built again on the new data, with every provider new and
/// navigation back at the start.
class AppRestart extends StatefulWidget {
  const AppRestart({super.key, required this.builder});

  final WidgetBuilder builder;

  /// Null in tests that build a screen without the app around it.
  static AppRestartState? maybeOf(BuildContext context) => context.findAncestorStateOfType<AppRestartState>();

  @override
  State<AppRestart> createState() => AppRestartState();
}

class AppRestartState extends State<AppRestart> {
  var _generation = 0;
  bool _busy = false;
  String? _error;

  /// Takes the app down, runs [swap], then starts the app again. [after] runs
  /// once the new app is up, without being awaited (e.g. downloading pictures).
  /// When [swap] throws, its message is shown with a button back to the app.
  Future<void> replaceData(Future<void> Function() swap, {Future<void> Function()? after}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    // Let the old app unmount, which disposes its providers.
    await WidgetsBinding.instance.endOfFrame;
    Object? failure;
    try {
      await swap();
    } catch (e) {
      failure = e;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = failure?.toString();
      if (failure == null) _generation++;
    });
    if (failure == null && after != null) unawaited(after().catchError((Object _) {}));
  }

  void _restart() => setState(() {
        _error = null;
        _generation++;
      });

  @override
  Widget build(BuildContext context) {
    if (_busy || _error != null) {
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        darkTheme: AppTheme.darkTheme,
        home: Scaffold(
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: _busy
                    ? const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(),
                          SizedBox(height: 16),
                          Text('Restoring your shop...', key: Key('restoringShop')),
                        ],
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.error_outline_rounded, size: 40),
                          const SizedBox(height: 16),
                          Text('The restore did not complete.\n\n$_error',
                              key: const Key('restoreFailed'), textAlign: TextAlign.center),
                          const SizedBox(height: 16),
                          FilledButton(onPressed: _restart, child: const Text('Back to the app')),
                        ],
                      ),
              ),
            ),
          ),
        ),
      );
    }
    return KeyedSubtree(key: ValueKey(_generation), child: Builder(builder: widget.builder));
  }
}
