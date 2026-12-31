import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../state/recorder_controller.dart';
import 'app_l10n.dart';

/// Binds the persisted [RecorderController.appLocale] preference and the
/// platform locales to [AppL10n], rebuilding the root [MaterialApp] whenever
/// the resolved locale changes.
class AppLocaleBinding extends StatefulWidget {
  const AppLocaleBinding({
    super.key,
    required this.builder,
    this.onLocaleApplied,
  });

  final Widget Function(BuildContext context, Locale locale) builder;
  final void Function(Locale locale)? onLocaleApplied;

  @override
  State<AppLocaleBinding> createState() => _AppLocaleBindingState();
}

class _AppLocaleBindingState extends State<AppLocaleBinding>
    with WidgetsBindingObserver {
  Locale? _pendingLocale;
  Locale? _reportedLocale;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppL10n.addListener(_onLocaleChanged);
  }

  @override
  void dispose() {
    AppL10n.removeListener(_onLocaleChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onLocaleChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    if (mounted) setState(() {});
  }

  /// Applies [next] once the widget is mounted and reports every effective
  /// locale to [AppLocaleBinding.onLocaleApplied], including the first one
  /// after the controller's settings load completes. The callback must see the
  /// initial locale too: the async bootstrap may already have applied it while
  /// an earlier startup push still sent the default table.
  void _scheduleApply(Locale next) {
    if (_pendingLocale == next) return;
    if (_pendingLocale == null &&
        next == AppL10n.locale &&
        _reportedLocale == next) {
      return;
    }
    _pendingLocale = next;
    scheduleMicrotask(() {
      if (!mounted) return;
      final pending = _pendingLocale;
      _pendingLocale = null;
      if (pending == null) return;
      final firstReport = _reportedLocale == null;
      final applied = AppL10n.apply(pending);
      if (mounted && (applied || firstReport)) {
        context.read<RecorderController>().retranslate();
      }
      if (applied && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(
            context.read<RecorderController>().refreshLoginItemStatus(
              silent: true,
            ),
          );
        });
      }
      if (_reportedLocale == pending) return;
      _reportedLocale = pending;
      widget.onLocaleApplied?.call(pending);
    });
  }

  @override
  Widget build(BuildContext context) {
    final preference = context.select<RecorderController, AppLocale>(
      (controller) => controller.appLocale,
    );
    final settingsReady = context.select<RecorderController, bool>(
      (controller) => controller.settingsReady,
    );
    // Until the controller's settings load has adopted the persisted locale,
    // `preference` is only the initial `system` default: resolving it here
    // would overwrite the locale that `bootstrapAppL10n` already applied.
    if (settingsReady) {
      final next = AppLocaleResolver.resolve(
        preference,
        AppLocaleResolver.systemLocales,
      );
      _scheduleApply(next);
    }
    return widget.builder(context, AppL10n.locale);
  }
}

/// Applies the persisted language preference at startup from the platform
/// locales (unless the preference is explicit). The controller's own settings
/// load corrects the locale later if this read fails or times out.
Future<void> bootstrapAppL10n({
  required Future<AppLocale> Function() loadPreference,
  Duration budget = const Duration(milliseconds: 250),
}) async {
  AppLocale preference = AppLocale.system;
  try {
    preference = await loadPreference().timeout(budget);
  } catch (_) {
    preference = AppLocale.system;
  }
  AppL10n.apply(
    AppLocaleResolver.resolve(preference, AppLocaleResolver.systemLocales),
  );
}
