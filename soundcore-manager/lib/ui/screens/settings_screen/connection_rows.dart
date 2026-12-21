part of '../settings_screen.dart';

/// 「导出时自动连接设备热点」：only rendered when this Mac can auto-join.
///
/// The capability probe runs when the settings page becomes visible for the
/// first time (and again after it was hidden and shown again). A page that
/// sits offstage inside the shell's `IndexedStack` must not query Wi-Fi.
class _AutoJoinSoftApRow extends StatefulWidget {
  const _AutoJoinSoftApRow({this.canAutoJoinProbe});

  final Future<bool> Function()? canAutoJoinProbe;

  @override
  State<_AutoJoinSoftApRow> createState() => _AutoJoinSoftApRowState();
}

class _AutoJoinSoftApRowState extends State<_AutoJoinSoftApRow> {
  bool _wasVisible = false;
  int _revision = 0;
  bool _available = false;
  bool? _value;
  bool _saving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (visible && !_wasVisible) {
      _wasVisible = true;
      unawaited(_probe());
    } else if (!visible) {
      _wasVisible = false;
      _revision++;
    }
  }

  Future<void> _probe() async {
    final revision = ++_revision;
    bool available = false;
    try {
      final probe =
          widget.canAutoJoinProbe ??
          () => WifiNetworkService.instance.canAutoJoin;
      available = await probe();
    } catch (_) {
      available = false;
    }
    if (!mounted || revision != _revision) return;
    if (!available) {
      setState(() {
        _available = false;
        _value = null;
      });
      return;
    }
    AppSettings settings;
    try {
      settings = await AppSettingsStore.load();
    } catch (_) {
      settings = const AppSettings();
    }
    if (!mounted || revision != _revision) return;
    setState(() {
      _available = true;
      _value = settings.autoJoinSoftAp;
    });
  }

  Future<void> _toggle(bool next) async {
    final previous = _value;
    if (previous == null || _saving) return;
    setState(() {
      _value = next;
      _saving = true;
    });
    try {
      await AppSettingsStore.update(
        (current) => current.copyWith(autoJoinSoftAp: next),
        strict: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _value = previous;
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
    final value = _value;
    if (!_available || value == null) return const SizedBox.shrink();
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-auto-join-softap'),
          title: l.settingsAutoJoinSoftApTitle,
          subtitle: l.settingsAutoJoinSoftApSubtitle,
          value: value,
          onChanged: _saving ? null : _toggle,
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
