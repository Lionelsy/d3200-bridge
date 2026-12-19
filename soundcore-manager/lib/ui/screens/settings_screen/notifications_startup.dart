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
      _showSettingsToast(context, '保存失败：无法写入设置');
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    if (settings == null) return const SizedBox.shrink();
    final master = settings.systemNotificationsEnabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSwitch(
          key: const ValueKey('settings-notify-master'),
          title: '启用提醒',
          subtitle: '总开关：关闭后不再显示应用内提醒与提示音；各类提醒保留各自设置。',
          value: master,
          onChanged: _saving
              ? null
              : (value) => _toggle(_NotificationPref.master, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-recording-disconnected'),
          title: '录音意外中断',
          subtitle: '设备连接中断、录音意外结束时提示。',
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
          title: '设备电量低',
          subtitle: '设备电量不足、可能中断录音时提示。',
          value: settings.notifyLowBattery,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.lowBattery, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-bridge-unhealthy'),
          title: '桥接未就绪',
          subtitle: '虚拟麦克风暂时无法送出声音时提示。',
          value: settings.notifyBridgeUnhealthy,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.bridgeUnhealthy, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-transcription-done'),
          title: '后台转写完成',
          subtitle: '后台转写完成且超过 30 秒时提醒，避免打断当前操作。',
          value: settings.notifyTranscriptionDone,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.transcriptionDone, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-input-guard-paused'),
          title: '自动切回暂停',
          subtitle: '「防止蓝牙耳机抢走麦克风」连续触发后暂停时提示。',
          value: settings.notifyInputGuardPaused,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.inputGuardPaused, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-alert-sound'),
          title: '提示音',
          subtitle: '应用内提醒出现时播放系统提示音。',
          value: settings.alertSoundEnabled,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.alertSound, value),
        ),
      ],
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
    _toast('无法打开登录项设置，请手动打开「系统设置 → 通用 → 登录项」。');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final state = c.loginItemState;
    final status = state?.status;
    final detail = state?.detail;
    final busy = c.loginItemBusy;
    final showApproval = status == LoginItemStatus.requiresApproval;
    final showError = status == LoginItemStatus.error;
    final showUnsupported = status == LoginItemStatus.unsupported;
    final statusColor = switch (status) {
      LoginItemStatus.requiresApproval => AppColors.warning,
      LoginItemStatus.error => AppColors.danger,
      LoginItemStatus.unsupported => AppColors.textMuted,
      _ => AppColors.textSecondary,
    };
    final statusText = busy ? '正在处理登录项状态…' : state?.label ?? '正在读取登录项状态…';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSwitch(
          key: const ValueKey('settings-launch-at-login'),
          title: '登录时自动启动',
          subtitle: '登录 macOS 后自动在菜单栏启动（使用系统登录项）。',
          // Drive the switch only by the system status. requiresApproval is
          // "registered but still needs the user", so it also shows as on.
          value: state?.isEnabled ?? false,
          onChanged: (!busy && (state?.canToggle ?? false))
              ? _setLaunchAtLogin
              : null,
        ),
        // The page lives in an IndexedStack and reads the login-item status
        // only on mount, so after the user approves the item in System
        // Settings this read-only refresh is the way back to an accurate
        // status. It never registers or unregisters. The error state already
        // owns an equivalent 重试 action below, so do not show both.
        //
        // Status and refresh share one line: the action stays at the row end
        // instead of floating between the status and the next divider.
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
                  child: const Text('刷新状态'),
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
                color: showError ? AppColors.danger : AppColors.textMuted,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
        if (showApproval) ...[
          const Padding(
            padding: EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              '系统已登记，但还需要允许本 App。请打开登录项设置并开启本 App。',
              key: ValueKey('settings-login-item-approval'),
              style: TextStyle(
                color: AppColors.warning,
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
              child: const Text('打开登录项设置'),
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
              child: const Text('重试'),
            ),
          ),
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-silent-start'),
          title: '静默启动',
          subtitle: '启动后只显示菜单栏图标，不自动打开主窗口。仍可从菜单栏打开工作台。',
          value: c.silentStart,
          onChanged: c.settingsReady ? _setSilentStart : null,
        ),
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-hide-on-close'),
          title: '关闭窗口时隐藏到菜单栏',
          subtitle: c.hideOnClose
              ? '点关闭按钮时隐藏主窗口，App 和菜单栏图标继续运行。'
              : '点关闭按钮时退出 App。录音中会先安全结束本次录音，不会截断设备文件。',
          value: c.hideOnClose,
          onChanged: c.settingsReady ? _setHideOnClose : null,
        ),
      ],
    );
  }
}
