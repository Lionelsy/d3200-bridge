part of '../settings_screen.dart';

/// 「提醒」 group: the app's in-app alerts and sound preference.
class _NotificationsSection extends StatefulWidget {
  const _NotificationsSection();

  @override
  State<_NotificationsSection> createState() => _NotificationsSectionState();
}

enum _NotificationPref {
  master,
  recordingDisconnected,
  lowBattery,
  bridgeUnhealthy,
  transcriptionDone,
  inputGuardPaused,
  alertSound,
}

AppSettings _writeNotificationPref(
  AppSettings settings,
  _NotificationPref pref,
  bool value,
) {
  switch (pref) {
    case _NotificationPref.master:
      return settings.copyWith(systemNotificationsEnabled: value);
    case _NotificationPref.recordingDisconnected:
      return settings.copyWith(notifyRecordingDisconnected: value);
    case _NotificationPref.lowBattery:
      return settings.copyWith(notifyLowBattery: value);
    case _NotificationPref.bridgeUnhealthy:
      return settings.copyWith(notifyBridgeUnhealthy: value);
    case _NotificationPref.transcriptionDone:
      return settings.copyWith(notifyTranscriptionDone: value);
    case _NotificationPref.inputGuardPaused:
      return settings.copyWith(notifyInputGuardPaused: value);
    case _NotificationPref.alertSound:
      return settings.copyWith(alertSoundEnabled: value);
  }
}

class _NotificationsSectionState extends State<_NotificationsSection> {
  AppSettings? _settings;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await SystemNotifications.instance.ensureLoaded();
    } catch (_) {
      // The switches still come from the persisted settings snapshot.
    }
    AppSettings settings;
    try {
      settings = await AppSettingsStore.load();
    } catch (_) {
      settings = const AppSettings();
    }
    if (!mounted) return;
    setState(() => _settings = settings);
  }

  Future<void> _toggle(_NotificationPref pref, bool next) async {
    final previous = _settings;
    if (previous == null || _saving) return;
    setState(() {
      _saving = true;
      _settings = _writeNotificationPref(previous, pref, next);
    });
    try {
      await AppSettingsStore.update(
        (current) => _writeNotificationPref(current, pref, next),
        strict: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _settings = previous;
        _saving = false;
      });
      _showSettingsToast(context, context.l10n.settingsSaveWriteFailed);
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    if (settings == null) return const SizedBox.shrink();
    final l = context.l10n;
    final master = settings.systemNotificationsEnabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSwitch(
          key: const ValueKey('settings-notify-master'),
          title: l.notifyMasterTitle,
          subtitle: l.notifyMasterSubtitle,
          value: master,
          onChanged: _saving
              ? null
              : (value) => _toggle(_NotificationPref.master, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-recording-disconnected'),
          title: l.notifyRecordingInterruptedTitle,
          subtitle: l.notifyRecordingInterruptedSubtitle,
          value: settings.notifyRecordingDisconnected,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(
                  _NotificationPref.recordingDisconnected,
                  value,
                ),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-low-battery'),
          title: l.notifyLowBatteryTitle,
          subtitle: l.notifyLowBatterySubtitle,
          value: settings.notifyLowBattery,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.lowBattery, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-bridge-unhealthy'),
          title: l.notifyBridgeUnhealthyTitle,
          subtitle: l.notifyBridgeUnhealthySubtitle,
          value: settings.notifyBridgeUnhealthy,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.bridgeUnhealthy, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-transcription-done'),
          title: l.notifyTranscriptionDoneTitle,
          subtitle: l.notifyTranscriptionDoneSubtitle,
          value: settings.notifyTranscriptionDone,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.transcriptionDone, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-input-guard-paused'),
          title: l.notifyInputGuardPausedTitle,
          subtitle: l.notifyInputGuardPausedSubtitle,
          value: settings.notifyInputGuardPaused,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.inputGuardPaused, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-alert-sound'),
          title: l.notifyAlertSoundTitle,
          subtitle: l.notifyAlertSoundSubtitle,
          value: settings.alertSoundEnabled,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.alertSound, value),
        ),
      ],
    );
  }
}

/// Controller state observed by the startup/window section.
///
/// Realtime recording notifications must not rebuild this group; only login
/// item, window preference and settings-ready changes do.
class _StartupSectionSnapshot {
  const _StartupSectionSnapshot({
    required this.loginItemState,
    required this.loginItemBusy,
    required this.silentStart,
    required this.hideOnClose,
    required this.settingsReady,
  });

  final LoginItemState? loginItemState;
  final bool loginItemBusy;
  final bool silentStart;
  final bool hideOnClose;
  final bool settingsReady;

  static bool _sameLoginItem(LoginItemState? a, LoginItemState? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.status == b.status &&
        a.detail == b.detail &&
        a.reason == b.reason &&
        a.errorText == b.errorText &&
        a.errorCode == b.errorCode;
  }

  @override
  bool operator ==(Object other) =>
      other is _StartupSectionSnapshot &&
      _sameLoginItem(other.loginItemState, loginItemState) &&
      other.loginItemBusy == loginItemBusy &&
      other.silentStart == silentStart &&
      other.hideOnClose == hideOnClose &&
      other.settingsReady == settingsReady;

  @override
  int get hashCode {
    final item = loginItemState;
    return Object.hash(
      item?.status,
      item?.detail,
      item?.reason,
      item?.errorText,
      item?.errorCode,
      loginItemBusy,
      silentStart,
      hideOnClose,
      settingsReady,
    );
  }
}

/// 「启动与窗口」: login item (system state only) plus the two persisted window
/// preferences. The login-item switch is never optimistic: its value is the
/// last status read from macOS, and register/unregister is followed by a
/// mandatory re-read.
class _StartupSection extends StatefulWidget {
  const _StartupSection();

  @override
  State<_StartupSection> createState() => _StartupSectionState();
}

class _StartupSectionState extends State<_StartupSection> {
  @override
  void initState() {
    super.initState();
    // Mount only reads the status. Post-frame keeps notifyListeners() out of
    // the first build and makes opening the page unable to change login items.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(context.read<RecorderController>().refreshLoginItemStatus());
    });
  }

  void _toast(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _setLaunchAtLogin(bool value) async {
    final controller = context.read<RecorderController>();
    final result = await controller.setLaunchAtLogin(value);
    if (!mounted || result.ok) return;
    _toast(result.message);
  }

  Future<void> _setSilentStart(bool value) async {
    final controller = context.read<RecorderController>();
    final result = await controller.setSilentStart(value);
    if (!mounted || result.ok) return;
    _toast(result.message);
  }

  Future<void> _setHideOnClose(bool value) async {
    final controller = context.read<RecorderController>();
    final result = await controller.setHideOnClose(value);
    if (!mounted || result.ok) return;
    _toast(result.message);
  }

  Future<void> _openLoginItems() async {
    final controller = context.read<RecorderController>();
    final opened = await controller.openLoginItemsSettings();
    if (!mounted || opened) return;
    _toast(context.l10n.startupOpenLoginItemsFailed);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<RecorderController, _StartupSectionSnapshot>(
      selector: (_, c) => _StartupSectionSnapshot(
        loginItemState: c.loginItemState,
        loginItemBusy: c.loginItemBusy,
        silentStart: c.silentStart,
        hideOnClose: c.hideOnClose,
        settingsReady: c.settingsReady,
      ),
      builder: (context, s, _) {
        final c = context.read<RecorderController>();
        final state = s.loginItemState;
        final status = state?.status;
        final detail = state?.localizedDetail(l);
        final busy = s.loginItemBusy;
        final showApproval = status == LoginItemStatus.requiresApproval;
        final showError = status == LoginItemStatus.error;
        final showUnsupported = status == LoginItemStatus.unsupported;
        final statusColor = switch (status) {
          LoginItemStatus.requiresApproval => context.appColors.warning,
          LoginItemStatus.error => context.appColors.danger,
          LoginItemStatus.unsupported => context.appColors.textMuted,
          _ => context.appColors.textSecondary,
        };
        final statusText = busy
            ? l.startupLoginItemBusy
            : state?.label ?? l.startupLoginItemLoading;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSwitch(
              key: const ValueKey('settings-launch-at-login'),
              title: l.startupLaunchAtLoginTitle,
              subtitle: l.startupLaunchAtLoginSubtitle,
              // Drive the switch only by the system status. requiresApproval
              // is "registered but still needs the user", so it also shows as
              // on.
              value: state?.isEnabled ?? false,
              onChanged: (!busy && (state?.canToggle ?? false))
                  ? _setLaunchAtLogin
                  : null,
            ),
            // The page lives in an IndexedStack and reads the login-item
            // status only on mount, so after the user approves the item in
            // System Settings this read-only refresh is the way back to an
            // accurate status. It never registers or unregisters. The error
            // state already owns an equivalent 重试 action below, so do not
            // show both.
            //
            // Status and refresh share one line: the action stays at the row
            // end instead of floating between the status and the next
            // divider.
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      statusText,
                      key: const ValueKey('settings-login-item-status'),
                      style: TextStyle(
                        color: statusColor,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                  if (state != null && !busy && !showUnsupported && !showError)
                    TextButton(
                      key: const ValueKey('settings-login-item-refresh'),
                      style: _rowActionStyle,
                      onPressed: () {
                        unawaited(c.refreshLoginItemStatus());
                      },
                      child: Text(l.startupRefreshStatus),
                    ),
                ],
              ),
            ),
            if (detail != null && (showError || showUnsupported))
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs),
                child: Text(
                  detail,
                  key: const ValueKey('settings-login-item-detail'),
                  style: TextStyle(
                    color: showError ? context.appColors.danger : context.appColors.textMuted,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ),
            if (showApproval) ...[
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs),
                child: Text(
                  l.startupLoginItemApprovalHint,
                  key: const ValueKey('settings-login-item-approval'),
                  style: TextStyle(
                    color: context.appColors.warning,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const ValueKey('settings-open-login-items'),
                  style: _rowActionStyle,
                  onPressed: busy ? null : _openLoginItems,
                  child: Text(l.startupOpenLoginItems),
                ),
              ),
            ],
            if (showError)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const ValueKey('settings-login-item-retry'),
                  style: _rowActionStyle,
                  onPressed: busy
                      ? null
                      : () {
                          unawaited(c.refreshLoginItemStatus());
                        },
                  child: Text(l.libraryRetry),
                ),
              ),
            const Divider(height: AppSpacing.xxl),
            _SettingsSwitch(
              key: const ValueKey('settings-silent-start'),
              title: l.startupSilentStartTitle,
              subtitle: l.startupSilentStartSubtitle,
              value: s.silentStart,
              onChanged: s.settingsReady ? _setSilentStart : null,
            ),
            const Divider(height: AppSpacing.xxl),
            _SettingsSwitch(
              key: const ValueKey('settings-hide-on-close'),
              title: l.startupHideOnCloseTitle,
              subtitle: s.hideOnClose
                  ? l.startupHideOnCloseSubtitleOn
                  : l.startupHideOnCloseSubtitleOff,
              value: s.hideOnClose,
              onChanged: s.settingsReady ? _setHideOnClose : null,
            ),
          ],
        );
      },
    );
  }
}
