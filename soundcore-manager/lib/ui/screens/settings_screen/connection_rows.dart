part of '../settings_screen.dart';

/// 「加入设备热点的方式」：always rendered, with a capability-driven subtitle.
///
/// The capability probe runs when the settings page becomes visible for the
/// first time (and again after it was hidden and shown again). A page that
/// sits offstage inside the shell's `IndexedStack` must not query Wi-Fi.
class _AutoJoinSoftApRow extends StatefulWidget {
  const _AutoJoinSoftApRow({this.canAutoJoinProbe, this.wifiCapabilityProbe});

  final Future<bool> Function()? canAutoJoinProbe;
  final Future<WifiNetworkStatus> Function()? wifiCapabilityProbe;

  @override
  State<_AutoJoinSoftApRow> createState() => _AutoJoinSoftApRowState();
}

class _AutoJoinSoftApRowState extends State<_AutoJoinSoftApRow> {
  bool _wasVisible = false;
  int _revision = 0;
  WifiJoinMode _mode = WifiJoinMode.auto;
  WifiNetworkStatus _status = const WifiNetworkStatus.unknown();
  bool _saving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (visible && !_wasVisible) {
      _wasVisible = true;
      unawaited(_load());
    } else if (!visible) {
      _wasVisible = false;
      _revision++;
    }
  }

  Future<WifiNetworkStatus> _probe() async {
    final probe = widget.wifiCapabilityProbe;
    if (probe != null) return probe();
    final legacy = widget.canAutoJoinProbe;
    if (legacy != null) {
      final available = await legacy();
      return available
          ? const WifiNetworkStatus(
              supported: true,
              poweredOn: true,
              ssidState: WifiSsidState.known,
              ssid: 'Home',
              canDisassociate: true,
            )
          : const WifiNetworkStatus.unknown();
    }
    return WifiNetworkService.instance.readStatus();
  }

  Future<void> _load() async {
    final revision = ++_revision;
    AppSettings settings;
    try {
      settings = await AppSettingsStore.load();
    } catch (_) {
      settings = const AppSettings();
    }
    WifiNetworkStatus status;
    try {
      status = await _probe();
    } catch (_) {
      status = const WifiNetworkStatus.unknown();
    }
    if (!mounted || revision != _revision) return;
    setState(() {
      _mode = settings.wifiJoinMode;
      _status = status;
    });
  }

  Future<void> _select(WifiJoinMode next) async {
    if (_saving || next == _mode) return;
    final previous = _mode;
    setState(() {
      _mode = next;
      _saving = true;
    });
    try {
      await AppSettingsStore.update(
        (current) => current.copyWith(wifiJoinMode: next),
        strict: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _mode = previous;
        _saving = false;
      });
      _showSettingsToast(context, context.l10n.settingsSaveWriteFailed);
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  String _capabilityText(AppLocalizations l, WifiNetworkStatus status) {
    if (!status.supported || status.ssidState == WifiSsidState.unknown) {
      return l.settingsWifiCapabilityUnknown;
    }
    if (!status.poweredOn) return l.settingsWifiCapabilityOff;
    return switch (status.ssidState) {
      WifiSsidState.known => l.settingsWifiCapabilityNamed,
      WifiSsidState.unnamed => l.settingsWifiCapabilityUnnamed,
      WifiSsidState.notAssociated => l.settingsWifiCapabilityNotAssociated,
      WifiSsidState.unknown => l.settingsWifiCapabilityUnknown,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      key: const ValueKey('settings-auto-join-softap'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: AppSpacing.xxl),
        Text(l.settingsWifiJoinModeTitle, style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary)),
        const SizedBox(height: AppSpacing.xs),
        Text(
          _capabilityText(l, _status),
          style: TextStyle(
            color: context.appColors.textSecondary,
            fontSize: 12,
            height: 1.3,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        AdaptiveSegmented<WifiJoinMode>(
          controlKey: const ValueKey('settings-wifi-join-mode'),
          segments: [
            ButtonSegment(
              value: WifiJoinMode.auto,
              label: Text(l.settingsWifiJoinModeAuto),
            ),
            ButtonSegment(
              value: WifiJoinMode.manual,
              label: Text(l.settingsWifiJoinModeManual),
            ),
          ],
          selected: {_mode},
          showSelectedIcon: false,
          onSelectionChanged: _saving
              ? null
              : (selection) {
                  if (selection.isNotEmpty) {
                    unawaited(_select(selection.first));
                  }
                },
        ),
      ],
    );
  }
}

/// 「防止蓝牙耳机抢走麦克风」：waits for the write before re-enabling so a
/// double click cannot call the controller twice.
class _AutoRestoreGuardSwitch extends StatefulWidget {
  const _AutoRestoreGuardSwitch({
    required this.value,
    required this.ready,
    required this.onSet,
  });

  final bool value;
  final bool ready;
  final Future<void> Function(bool value) onSet;

  @override
  State<_AutoRestoreGuardSwitch> createState() =>
      _AutoRestoreGuardSwitchState();
}

class _AutoRestoreGuardSwitchState extends State<_AutoRestoreGuardSwitch> {
  bool _saving = false;

  Future<void> _toggle(bool next) async {
    if (_saving || !widget.ready) return;
    setState(() => _saving = true);
    try {
      await widget.onSet(next);
    } catch (_) {
      // The audio-input adapter never throws; keep the switch usable anyway.
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return _SettingsSwitch(
      key: const ValueKey('settings-auto-restore-input'),
      title: l.connectionAutoRestoreGuardTitle,
      subtitle: l.connectionAutoRestoreGuardSubtitle(virtualMicDeviceName),
      value: widget.value,
      onChanged: (widget.ready && !_saving) ? _toggle : null,
    );
  }
}

/// The read-only identity rows added after 「目标设备」: Bluetooth link, driver
/// state and the current system default input.
///
/// 「是不是虚拟麦克风」 is decided only by [AudioInputStatus.isDefault] (the
/// native `AudioDeviceID` comparison). The display name is rendered but never
/// compared: the Bluetooth peripheral carries the same name, so a string check
/// would misreport it as the virtual microphone.
class _AudioInputRows extends StatefulWidget {
  const _AudioInputRows({
    required this.connected,
    required this.recording,
    required this.bound,
    required this.status,
    required this.onFixDefaultInput,
  });

  final bool connected;
  final bool recording;
  final bool bound;
  final AudioInputStatus status;
  final Future<bool> Function() onFixDefaultInput;

  @override
  State<_AudioInputRows> createState() => _AudioInputRowsState();
}

class _AudioInputRowsState extends State<_AudioInputRows> {
  bool _fixing = false;

  String _bluetoothValue(AppLocalizations l) {
    if (widget.connected && widget.recording) {
      return l.connectionBluetoothConnectedRecording;
    }
    if (widget.connected) return l.menuStateConnected;
    if (widget.bound) return l.connectionBluetoothBoundNotConnected;
    return l.menuStateDisconnected;
  }

  String _driverValue(AppLocalizations l) {
    final status = widget.status;
    if (!status.supported) return l.connectionStatusNotChecked;
    if (!status.pluginInstalled) return l.connectionDriverNotInstalled;
    if (status.deviceId == null) return l.connectionDriverInstalledUnavailable;
    return l.connectionDriverInstalled;
  }

  String _systemInputValue(AppLocalizations l) {
    final status = widget.status;
    if (!status.supported) return l.connectionStatusNotChecked;
    if (status.isDefault == true) return virtualMicDeviceName;
    if (status.isDefault == false) {
      final name = status.defaultInputName;
      if (name == null) {
        return l.connectionSystemInputOtherDevice(virtualMicDeviceName);
      }
      return l.connectionSystemInputNamedDevice(name, virtualMicDeviceName);
    }
    return l.connectionSystemInputUnreadable;
  }

  Future<void> _fixDefaultInput() async {
    if (_fixing) return;
    setState(() => _fixing = true);
    var switched = false;
    try {
      switched = await widget.onFixDefaultInput();
    } catch (_) {
      switched = false;
    }
    if (!mounted) return;
    setState(() => _fixing = false);
    _showSettingsToast(
      context,
      switched
          ? context.l10n.connectionDefaultInputSetToast(virtualMicDeviceName)
          : context.l10n.connectionDefaultInputSwitchFailedToast(
              virtualMicDeviceName,
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoRow(
          key: const ValueKey('settings-input-device'),
          label: l.connectionBluetoothDeviceLabel,
          value: _bluetoothValue(l),
        ),
        const Divider(),
        InfoRow(
          key: const ValueKey('settings-input-driver'),
          label: l.connectionDriverLabel,
          value: _driverValue(l),
        ),
        const Divider(),
        InfoRow(
          key: const ValueKey('settings-input-system'),
          label: l.connectionSystemInputLabel,
          value: _systemInputValue(l),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            key: const ValueKey('settings-fix-default-input'),
            style: _rowActionStyle,
            onPressed: _fixing ? null : _fixDefaultInput,
            child: Text(l.menuSetDefaultInput),
          ),
        ),
      ],
    );
  }
}
