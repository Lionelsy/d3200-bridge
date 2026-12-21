import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_l10n.dart';

/// Native menu-bar copy table shared with the Swift `MenuBarStrings` struct.
///
/// Keys are the Swift field names verbatim; values are final strings with
/// `{name}` / `{value}` / `{text}` placeholders left for the native side to
/// substitute. `payload` is a pure function of the passed localizations.
///
/// Parameterized ARB entries generate methods (`menuConnectNamed(String)`),
/// so the placeholder token itself is passed as the argument: the result is
/// the final template string the native side substitutes into.
abstract final class MenuBarLocalization {
  static const String method = 'updateLocalization';

  static Map<String, Object?> payload(AppLocalizations l) => <String, Object?>{
    'locale': l.localeName.startsWith('zh') ? 'zh' : 'en',
    'strings': <String, Object?>{
      'stateConnecting': l.menuStateConnecting,
      'stateTakeUnknown': l.menuStateTakeUnknown,
      'stateDisconnected': l.menuStateDisconnected,
      'stateConnected': l.menuStateConnected,
      'busyPleaseWait': l.menuBusyPleaseWait,
      'startRecording': l.menuStartRecording,
      'pauseRecording': l.menuPauseRecording,
      'resumeRecording': l.menuResumeRecording,
      'stopRecording': l.menuStopRecording,
      'cancelQueuedStart': l.menuCancelQueuedStart,
      'disconnectDevice': l.menuDisconnectDevice,
      'bindDevice': l.menuBindDevice,
      'unbindDevice': l.menuUnbindDevice,
      'connectDevice': l.menuConnectDevice,
      'connectMenuTitle': l.menuConnectMenuTitle,
      'connectNamed': l.menuConnectNamed('{name}'),
      'boundSuffix': l.menuBoundSuffix('{name}'),
      'scanNearby': l.menuScanNearby,
      'stopScan': l.menuStopScan,
      'showMainWindow': l.menuShowMainWindow,
      'openWorkbench': l.menuOpenWorkbench,
      'more': l.menuMore,
      'quitApp': l.menuQuitApp,
      'audioProfileMenuTitle': l.menuAudioProfileMenuTitle,
      'soundFieldLabel': l.menuSoundFieldLabel,
      'profileFar': l.menuProfileFar,
      'profileShirt': l.menuProfileShirt,
      'profileClose': l.menuProfileClose,
      'profileOff': l.menuProfileOff,
      'stateRowPrefix': l.menuStateRowPrefix('{value}'),
      'deviceRowPrefix': l.menuDeviceRowPrefix('{value}'),
      'micBatteryPrefix': l.menuMicBatteryPrefix('{value}'),
      'boxBatteryPrefix': l.menuBoxBatteryPrefix('{value}'),
      'micBatteryShort': l.menuMicBatteryShort('{value}'),
      'boxBatteryShort': l.menuBoxBatteryShort('{value}'),
      'batteryReading': l.menuBatteryReading,
      'batteryChargingSuffix': l.menuBatteryChargingSuffix,
      'batteryChargingShort': l.menuBatteryChargingShort,
      'setDefaultInput': l.menuSetDefaultInput,
      'defaultInput': l.menuDefaultInput,
      'defaultInputIsDefault': l.menuDefaultInputIsDefault,
      'defaultInputNotDefault': l.menuDefaultInputNotDefault,
      'defaultInputUnknown': l.menuDefaultInputUnknown,
      'rowUnavailableSuffix': l.menuRowUnavailableSuffix,
      'recentAlerts': l.menuRecentAlerts,
      'badgeUnread': l.menuBadgeUnread,
      'axDevice': l.menuAxDevice('{name}'),
      'axListSeparator': l.menuAxListSeparator,
      'axError': l.menuAxError('{text}'),
      'unbindTitle': l.menuUnbindTitle,
      'unbindBody1': l.menuUnbindBody1,
      'unbindBody2': l.menuUnbindBody2,
      'unbindBody3': l.menuUnbindBody3,
      'unbindBody4': l.menuUnbindBody4,
      'cancel': l.commonCancel,
      'unbind': l.menuUnbind,
      'micBatteryTooltip': l.menuMicBatteryTooltip('{value}'),
      'boxBatteryTooltip': l.menuBoxBatteryTooltip('{value}'),
    },
  };
}

String? _lastPushedLocale;

/// Pushes the current menu-bar copy table to the native side.
///
/// Repeated calls for the same language are skipped. Failures (including a
/// missing plugin in tests) are logged and swallowed so startup and locale
/// switches never fail on the best-effort channel call.
Future<void> pushMenuBarLocalization() async {
  final l10n = AppL10n.current;
  final locale = l10n.localeName.startsWith('zh') ? 'zh' : 'en';
  if (_lastPushedLocale == locale) return;
  _lastPushedLocale = locale;
  try {
    await const MethodChannel('soundcore/menubar').invokeMethod<void>(
      MenuBarLocalization.method,
      MenuBarLocalization.payload(l10n),
    );
  } catch (error) {
    if (_lastPushedLocale == locale) _lastPushedLocale = null;
    debugPrint('[MenuBar] localization push failed: $error');
  }
}

/// Clears the remembered language so the next push sends again.
@visibleForTesting
void resetMenuBarLocalizationPushState() {
  _lastPushedLocale = null;
}
