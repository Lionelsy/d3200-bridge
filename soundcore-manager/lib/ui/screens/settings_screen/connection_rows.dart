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
      _showSettingsToast(context, '保存失败：无法写入设置');
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final value = _value;
    if (!_available || value == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-auto-join-softap'),
          title: '导出时自动连接设备热点',
          subtitle:
              '默认关闭：批量导出时尝试自动连接设备热点。自动连接失败或无权限时会回退到'
              '手动加入，并在导出弹窗提供「打开 Wi-Fi 设置」引导；下次导出时生效。',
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
    return _SettingsSwitch(
      key: const ValueKey('settings-auto-restore-input'),
      title: '防止蓝牙耳机抢走麦克风',
      subtitle:
          '默认关闭：即默认输入守护（自动切回默认输入）。仅当你原本使用 '
          '$virtualMicDeviceName 作为默认输入，且因蓝牙耳机戴上或摘下被系统切走时，'
          '尝试自动切回；手动切换输入时通常不会自动切回，实际表现取决于系统如何触发切换。',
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

  String get _bluetoothValue {
    if (widget.connected && widget.recording) return '已连接 · 录音中';
    if (widget.connected) return '已连接';
    if (widget.bound) return '已绑定，未连接';
    return '未连接';
  }

  String get _driverValue {
    final status = widget.status;
    if (!status.supported) return '未检测';
    if (!status.pluginInstalled) return '未安装';
    if (status.deviceId == null) return '已安装，设备不可用';
    return 'D3200Mic.driver 已安装';
  }

  String get _systemInputValue {
    final status = widget.status;
    if (!status.supported) return '未检测';
    if (status.isDefault == true) return virtualMicDeviceName;
    if (status.isDefault == false) {
      final name = status.defaultInputName;
      if (name == null) return '其他设备（不是 $virtualMicDeviceName）';
      return '$name（不是 $virtualMicDeviceName）';
    }
    return '无法读取系统默认输入';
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
          ? '已设为默认输入：$virtualMicDeviceName'
          : '未能自动切换，已尝试打开系统设置；若系统设置未打开，请手动打开「系统设置 → 声音 → 输入」'
                '选择 $virtualMicDeviceName。',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoRow(
          key: const ValueKey('settings-input-device'),
          label: '蓝牙设备',
          value: _bluetoothValue,
        ),
        const Divider(),
        InfoRow(
          key: const ValueKey('settings-input-driver'),
          label: '驱动',
          value: _driverValue,
        ),
        const Divider(),
        InfoRow(
          key: const ValueKey('settings-input-system'),
          label: '系统输入',
          value: _systemInputValue,
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            key: const ValueKey('settings-fix-default-input'),
            style: _rowActionStyle,
            onPressed: _fixing ? null : _fixDefaultInput,
            child: const Text('设为默认输入'),
          ),
        ),
      ],
    );
  }
}
