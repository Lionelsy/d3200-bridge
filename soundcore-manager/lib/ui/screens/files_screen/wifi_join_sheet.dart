part of '../files_screen.dart';

/// Kick SoftAP export + join sheet (shared by Home / Files body).
Future<void> startWifiExport(BuildContext context, RecorderController c) async {
  final ep = await c.beginWifiExport();
  if (ep == null || !context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: false,
    // No drag handle and no swipe-to-dismiss: the sheet owns the export
    // session, so the only exits are its own buttons.
    enableDrag: false,
    backgroundColor: AppColors.bgElevated,
    constraints: const BoxConstraints(maxWidth: AppLayout.contentMaxWidth),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(AppRadius.popover),
      ),
    ),
    builder: (ctx) => _WifiJoinSheet(controller: c),
  );
}

class _WifiJoinSheet extends StatefulWidget {
  const _WifiJoinSheet({required this.controller});

  final RecorderController controller;

  @override
  State<_WifiJoinSheet> createState() => _WifiJoinSheetState();
}

class _WifiJoinSheetState extends State<_WifiJoinSheet> {
  bool _running = false;
  bool _reachable = false;
  bool _probing = true;
  bool _autoStarted = false;

  /// True after an attempt finished without a verified, non-empty save set.
  /// The sheet stays open and its primary action becomes 「关闭」 so a failed
  /// all-rejected transfer can never look like the old "导出完成" path.
  bool _attemptFailed = false;
  int _waitGeneration = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _awaitNetwork());
  }

  @override
  void dispose() {
    _waitGeneration++;
    super.dispose();
  }

  Future<void> _awaitNetwork() async {
    final generation = ++_waitGeneration;
    final c = widget.controller;
    bool ok;
    try {
      ok = await c.awaitSoftApNetwork();
    } catch (_) {
      ok = false;
    }
    if (!mounted || generation != _waitGeneration) return;
    setState(() {
      _probing = false;
      _reachable = ok;
    });
    if (ok && !_autoStarted && !_running) {
      await _continueExport();
    }
  }

  Future<void> _continueExport() async {
    if (_running) return;
    // A manual tap after a failed auto-attempt still counts as "started" —
    // it must never race another automatic start underneath it.
    _autoStarted = true;
    setState(() {
      _running = true;
      _attemptFailed = false;
      _probing = false;
    });
    final c = widget.controller;
    try {
      await c.continueWifiExport();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _attemptFailed = true;
      });
      return;
    }
    if (!mounted) return;
    // Only the controller's verified list counts as success. A raw `done`
    // phase with zero verified paths (every file rejected, or a transfer
    // failure) must keep the sheet open with its error visible.
    final saved = c.wifiExportSavedPaths;
    if (c.wifiExportVerified && saved.isNotEmpty) {
      Navigator.of(context).pop();
      final bleNote = c.connected ? '' : ' 蓝牙已断开，正在自动重连…';
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('已保存 ${saved.length} 个文件$bleNote'),
            duration: const Duration(seconds: 5),
          ),
        );
      return;
    }
    // Leave _autoStarted set: the automatic start must not retry underneath
    // the error card.
    setState(() {
      _running = false;
      _attemptFailed = true;
    });
    // The inline error card below is easy to miss (esp. on an auto-fired
    // attempt the user didn't watch) — a toast makes the failure obvious.
    final message = c.exportProgress.error ?? c.errorMessage;
    if (message != null && message.isNotEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(message),
            backgroundColor: AppColors.coral,
            duration: const Duration(seconds: 4),
          ),
        );
    }
  }

  Future<void> _openWifiSettings() async {
    if (Platform.isMacOS) {
      try {
        // Opens System Settings → Wi‑Fi on modern macOS.
        await Process.run('open', [
          'x-apple.systempreferences:com.apple.wifi-settings-extension',
        ]);
      } catch (_) {
        try {
          await Process.run('open', [
            '/System/Library/PreferencePanes/Network.prefPane',
          ]);
        } catch (_) {}
      }
      return;
    }
    if (Platform.isIOS) {
      // App-Prefs:root=WIFI is a private, undocumented scheme (not usable
      // for App Store review) but works for sideloaded/dev-signed installs
      // like this one and jumps straight to the Wi‑Fi pane. If it's ever
      // blocked by the OS, fall back to this app's own Settings page.
      final opened = await launchUrl(
        Uri.parse('App-Prefs:root=WIFI'),
        mode: LaunchMode.externalApplication,
      ).catchError((_) => false);
      if (opened) return;
      await openAppSettings();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请返回「设置」首页，点击「无线局域网」加入热点'),
          duration: Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _copyJoinHint(String ssid, String password) async {
    await Clipboard.setData(
      ClipboardData(
        text:
            '网络名称：$ssid\n密码：$password\n'
            '（若列表里找不到，用「其他…」手动加入，可能为隐藏网络）',
      ),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已复制 SSID 与密码')));
  }

  /// Copies one credential row and confirms which value landed on the
  /// clipboard. The row action used to write silently, leaving the user to
  /// wonder whether the tap registered.
  Future<void> _copyField(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('已复制 $label')));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final p = c.exportProgress;
    final ssid = p.ssid ?? '—';
    final password = p.password ?? '—';
    final ep = p.endpoint;
    final transferring =
        _running ||
        p.phase == ExportPhase.connectingWs ||
        p.phase == ExportPhase.transferring;
    final verified = c.wifiExportVerified;
    final saved = c.wifiExportSavedPaths;
    final rejected = c.wifiExportRejectedPaths;
    // Only a verified, non-empty save set is success. Everything else that
    // came back from an attempt keeps this sheet open with a close action.
    final failure = _attemptFailed && !transferring;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final transferValue = p.phase == ExportPhase.transferring
        ? p.batchFraction
        : null;

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // No drag handle: the sheet cannot be dragged or tapped away, so a
            // 40×4 grabber would advertise an interaction that does not exist.
            Text(
              transferring ? '正在导出…' : 'Wi‑Fi 导出',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 12),
            // Step checklist
            _ExportStep(index: 1, title: '设备已应答热点（IP 已就绪）', done: true),
            _ExportStep(
              index: 2,
              title: _probing
                  ? '正在检测热点…'
                  : _reachable
                  ? '已连接到设备 Wi‑Fi'
                  : '手动加入热点（可能隐藏）',
              done: _reachable || transferring,
              active: _probing && !transferring,
            ),
            _ExportStep(
              index: 3,
              title: transferring
                  ? (p.message.isNotEmpty ? p.message : '传输文件中…')
                  : '传输并保存到本机',
              // Green only when the controller verified real saved files. A
              // raw `done` (all rejected / partial) must not look finished.
              done: verified && saved.isNotEmpty,
              active: transferring,
              last: true,
            ),
            const SizedBox(height: 12),
            if (!transferring && p.message.isNotEmpty) ...[
              Column(
                key: const ValueKey('wifi-join-status'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    p.message,
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            SurfaceCard(
              borderColor: AppColors.amber.withValues(alpha: 0.45),
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.visibility_off_outlined,
                    color: AppColors.amber,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'SSID「$ssid」是发给录音豆的热点名（与飞书相同：WiFi-时间戳）。\n'
                      '列表里经常看不到它——多为隐藏网络，请用系统「其他…」手动输入加入，'
                      '不要只在「其他网络」列表里找。\n'
                      '录音豆请保持开机并打开充电盒；热点为 2.4GHz，约需几秒才就绪。',
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            SurfaceCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: [
                  _CredRow(
                    label: 'SSID',
                    value: ssid,
                    onCopy: () => _copyField('SSID', ssid),
                  ),
                  const Divider(height: 18, color: AppColors.border),
                  _CredRow(
                    label: '密码',
                    value: password,
                    onCopy: () => _copyField('密码', password),
                  ),
                  if (ep != null) ...[
                    const Divider(height: 18, color: AppColors.border),
                    _CredRow(
                      label: '端点',
                      value: ep.displayEndpoint,
                      onCopy: () => _copyField('端点', ep.displayEndpoint),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                final stackButtons =
                    constraints.maxWidth < 340 ||
                    MediaQuery.textScalerOf(context).scale(12) > 18;
                final settingsButton = AccentButton(
                  label: '打开 Wi‑Fi 设置',
                  icon: Icons.settings_rounded,
                  filled: false,
                  onPressed: transferring ? null : _openWifiSettings,
                );
                final copyButton = AccentButton(
                  label: '复制凭证',
                  icon: Icons.copy_all_rounded,
                  filled: false,
                  onPressed: transferring
                      ? null
                      : () => _copyJoinHint(ssid, password),
                );
                if (stackButtons) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpacing.sm,
                    children: [settingsButton, copyButton],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: settingsButton),
                    const SizedBox(width: 10),
                    Expanded(child: copyButton),
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            const Text(
              '检测到设备热点网络后会自动开始导出；若未检测到，可手动加入热点后点下方按钮继续。'
              '检测仅检查本机网络，不会提前占用设备的 WebSocket 端口。',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 11),
            ),
            // Only shown before the first (automatic) attempt — once that's
            // resolved (success navigates away; failure shows p.error below
            // instead), this must not linger next to an idle "开始导出"
            // button implying a start that already stalled.
            if (_reachable && !transferring && !_autoStarted) ...[
              const SizedBox(height: 8),
              const Row(
                children: [
                  Icon(
                    Icons.check_circle_rounded,
                    color: AppColors.mint,
                    size: 16,
                  ),
                  SizedBox(width: 6),
                  Text(
                    '已检测到设备网络，正在开始导出…',
                    style: TextStyle(color: AppColors.mint, fontSize: 12),
                  ),
                ],
              ),
            ],
            if (transferring) ...[
              const SizedBox(height: 12),
              if (!reduceMotion || transferValue != null)
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: transferValue,
                    minHeight: 6,
                    backgroundColor: AppColors.border,
                    color: AppColors.mint,
                  ),
                ),
              if (p.totalFiles > 0) ...[
                const SizedBox(height: 6),
                Text(
                  '文件 ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.phase == ExportPhase.transferring && p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                  '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}',
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ],
            if (p.error != null) ...[
              const SizedBox(height: 12),
              InlineBanner(
                key: const ValueKey('wifi-export-error'),
                message: p.error!,
                maxLines: 4,
              ),
            ] else if (failure) ...[
              const SizedBox(height: 12),
              const InlineBanner(
                key: ValueKey('wifi-export-error'),
                message: '导出未完成，没有可用的本地文件。',
                maxLines: 4,
              ),
            ],
            if (rejected.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '未通过完整性校验：${rejected.join('、')}',
                key: const ValueKey('wifi-export-rejected'),
                style: const TextStyle(
                  color: AppColors.coral,
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
            ],
            const SizedBox(height: 16),
            if (failure)
              AccentButton(
                key: const ValueKey('wifi-export-close'),
                label: '关闭',
                icon: Icons.close_rounded,
                color: AppColors.textMuted,
                onPressed: () {
                  // Nothing verified was saved: drop the failed session state
                  // before leaving so the Files banner does not keep showing a
                  // dead transfer.
                  c.clearExportState();
                  Navigator.of(context).pop();
                },
              )
            else ...[
              AccentButton(
                key: const ValueKey('wifi-export-primary'),
                label: transferring
                    ? '导出中…'
                    : _reachable
                    ? '开始导出'
                    : '我已加入 Wi‑Fi — 继续',
                icon: Icons.download_done_rounded,
                color: AppColors.mint,
                onPressed: transferring ? null : _continueExport,
              ),
              const SizedBox(height: 10),
              AccentButton(
                label: '取消导出',
                filled: false,
                color: AppColors.textMuted,
                onPressed: () async {
                  await c.cancelWifiExport();
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ExportStep extends StatelessWidget {
  const _ExportStep({
    required this.index,
    required this.title,
    required this.done,
    this.active = false,
    this.last = false,
  });

  final int index;
  final String title;
  final bool done;
  final bool active;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final badgeSize = math.max(
      22.0,
      MediaQuery.textScalerOf(context).scale(11) + 10.0,
    );
    final color = done
        ? AppColors.mint
        : active
        ? AppColors.accent
        : AppColors.textMuted;
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : 8),
      child: Row(
        children: [
          Container(
            width: badgeSize,
            height: badgeSize,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: done
                  ? AppColors.mint.withValues(alpha: 0.15)
                  : active
                  ? AppColors.accent.withValues(alpha: 0.12)
                  : AppColors.bgElevated,
              shape: BoxShape.circle,
              border: Border.all(color: color.withValues(alpha: 0.5)),
            ),
            child: done
                ? const Icon(
                    Icons.check_rounded,
                    size: 14,
                    color: AppColors.mint,
                  )
                : Text(
                    '$index',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: active || done ? FontWeight.w600 : FontWeight.w500,
                color: done || active
                    ? AppColors.textPrimary
                    : AppColors.textMuted,
              ),
            ),
          ),
          if (active && !done)
            SizedBox(
              width: 14,
              height: 14,
              child: reduceMotion
                  ? const Icon(
                      Icons.hourglass_top_rounded,
                      size: 13,
                      color: AppColors.accent,
                    )
                  : const CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: AppColors.accent,
                    ),
            ),
        ],
      ),
    );
  }
}

class _CredRow extends StatelessWidget {
  const _CredRow({
    required this.label,
    required this.value,
    required this.onCopy,
  });

  final String label;
  final String value;
  final VoidCallback onCopy;

  static String _copyTooltip(String label) => switch (label) {
    'SSID' => '复制 SSID',
    '密码' => '复制密码',
    '端点' => '复制端点',
    _ => '复制$label',
  };

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 72,
          child: Text(
            label,
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
              fontSize: 13,
            ),
          ),
        ),
        IconButton(
          tooltip: _copyTooltip(label),
          onPressed: onCopy,
          icon: const Icon(Icons.copy_rounded, size: 18),
          color: AppColors.accent,
        ),
      ],
    );
  }
}
