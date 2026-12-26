part of '../files_screen.dart';

/// Opens the system Wi-Fi settings pane (macOS) or the iOS Wi-Fi app-prefs
/// fallback. Shared by the join sheet and the home attention banner.
Future<void> _openWifiSettingsFrom(BuildContext context) async {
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
    // like this one and jumps straight to the Wi-Fi pane. If it's ever
    // blocked by the OS, fall back to this app's own Settings page.
    final opened = await launchUrl(
      Uri.parse('App-Prefs:root=WIFI'),
      mode: LaunchMode.externalApplication,
    ).catchError((_) => false);
    if (opened) return;
    await openAppSettings();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.l10n.wifiSheetIosOpenSettingsHint),
        duration: const Duration(seconds: 4),
      ),
    );
  }
}

/// Kick SoftAP export + join sheet (shared by Home / Files body).
///
/// The sheet opens immediately and starts [RecorderController.beginWifiExport]
/// itself so the one-click notice, manual-switch and cancel controls are
/// available during the very first automatic join (which can take tens of
/// seconds).
Future<void> startWifiExport(BuildContext context, RecorderController c) async {
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: false,
    // No drag handle and no swipe-to-dismiss: the sheet owns the export
    // session, so the only exits are its own buttons.
    enableDrag: false,
    backgroundColor: context.appColors.bgElevated,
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
  bool _beginning = true;
  bool _running = false;
  bool _reachable = false;
  bool _probing = true;
  bool _autoStarted = false;

  /// True after an attempt finished without a verified, non-empty save set.
  /// The sheet stays open and its primary action becomes 「关闭」 so a failed
  /// all-rejected transfer can never look like the old "导出完成" path.
  bool _attemptFailed = false;
  bool _manualExpanded = false;
  bool _completedStage = false;
  int _waitGeneration = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _startSession());
  }

  Future<void> _startSession() async {
    final c = widget.controller;
    WifiEndpoint? ep;
    try {
      ep = await c.beginWifiExport();
    } catch (_) {
      ep = null;
    }
    if (!mounted) return;
    setState(() => _beginning = false);
    if (ep == null) {
      // Preparation refused or failed before an endpoint existed; the error
      // is already published on the controller, so close the sheet and let
      // the Files error card/banner carry it.
      Navigator.of(context).maybePop();
      return;
    }
    await _awaitNetwork();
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
      _completedStage = false;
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
    final stage = c.exportProgress.autoJoinStage;
    final hasStage =
        stage == WifiAutoJoinStage.attention ||
        stage == WifiAutoJoinStage.restored ||
        stage == WifiAutoJoinStage.left;
    if (c.wifiExportVerified && saved.isNotEmpty && hasStage) {
      setState(() {
        _running = false;
        _completedStage = true;
        _attemptFailed = false;
      });
      return;
    }
    if (c.wifiExportVerified && saved.isNotEmpty) {
      Navigator.of(context).pop();
      final savedText = c.connected
          ? context.l10n.wifiSheetSavedCount(saved.length)
          : context.l10n.wifiSheetSavedCountBle(saved.length);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(savedText),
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
      final colors = context.appColors;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              message,
              style: TextStyle(color: colors.danger),
            ),
            backgroundColor: colors.dangerFill,
            duration: const Duration(seconds: 4),
          ),
        );
    }
  }

  Future<void> _openWifiSettings() => _openWifiSettingsFrom(context);

  Future<void> _copyJoinHint(String ssid, String password) async {
    final l = context.l10n;
    await Clipboard.setData(
      ClipboardData(text: l.wifiSheetJoinHintClipboard(ssid, password)),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(l.wifiSheetCopiedCredentials)),
    );
  }

  /// Copies one credential row and confirms which value landed on the
  /// clipboard. The row action used to write silently, leaving the user to
  /// wonder whether the tap registered.
  Future<void> _copyField(WifiCredentialKind kind, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    final l = context.l10n;
    final text = switch (kind) {
      WifiCredentialKind.ssid => l.wifiSheetCopiedSsid,
      WifiCredentialKind.password => l.wifiSheetCopiedPassword,
      WifiCredentialKind.endpoint => l.wifiSheetCopiedEndpoint,
    };
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = context.watch<RecorderController>();
    final p = c.exportProgress;
    final ssid = p.ssid ?? '—';
    final password = p.password ?? '—';
    final ep = p.endpoint;
    final stage = p.autoJoinStage;
    final leaving = p.phase == ExportPhase.leaving;
    final joining =
        _beginning ||
        (p.phase == ExportPhase.awaitJoin &&
            (stage == WifiAutoJoinStage.starting ||
                stage == WifiAutoJoinStage.joining));
    final attention =
        stage == WifiAutoJoinStage.attention || _completedStage;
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
    final showManual =
        !transferring &&
        !leaving &&
        !attention &&
        !_completedStage &&
        (!joining || _manualExpanded);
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
              (transferring || leaving)
                  ? l.wifiSheetTitleTransferring
                  : l.wifiSheetTitle,
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 12),
            // Step checklist
            _ExportStep(
              index: 1,
              title: l.wifiSheetStep1Title,
              done: true,
            ),
            _ExportStep(
              index: 2,
              title: _probing
                  ? l.wifiSheetStep2Probing
                  : _reachable
                  ? l.wifiSheetStep2Connected
                  : l.wifiSheetStep2Manual,
              done: _reachable || transferring,
              active: _probing && !transferring,
            ),
            _ExportStep(
              index: 3,
              title: transferring
                  ? (p.message.isNotEmpty
                        ? p.message
                        : l.wifiSheetStep3TransferringFallback)
                  : l.wifiSheetStep3Title,
              // Green only when the controller verified real saved files. A
              // raw `done` (all rejected / partial) must not look finished.
              done: verified && saved.isNotEmpty,
              active: transferring,
              last: true,
            ),
            const SizedBox(height: 12),
            if (!transferring && !leaving && p.message.isNotEmpty) ...[
              Column(
                key: const ValueKey('wifi-join-status'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    p.message,
                    style: TextStyle(
                      color: context.appColors.textSecondary,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            if (joining) ...[
              const SizedBox(height: 8),
              SurfaceCard(
                key: const ValueKey('wifi-join-oneclick-notice'),
                padding: const EdgeInsets.all(12),
                child: Text(
                  l.wifiSheetOneClickNotice,
                  style: TextStyle(
                    color: context.appColors.textSecondary,
                    fontSize: 12,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                l.wifiSheetJoiningHotspot,
                style: TextStyle(
                  color: context.appColors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (!_manualExpanded) ...[
                const SizedBox(height: 8),
                AccentButton(
                  key: const ValueKey('wifi-join-switch-manual'),
                  label: l.wifiSheetSwitchToManual,
                  filled: false,
                  wrapLabel: true,
                  onPressed: () => setState(() => _manualExpanded = true),
                ),
              ],
            ],
            if (showManual) ...[
            SurfaceCard(
              borderColor: context.appColors.amber.withValues(alpha: 0.45),
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.visibility_off_outlined,
                    color: context.appColors.amber,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l.wifiSheetHotspotInfoCard(ssid),
                      style: TextStyle(
                        color: context.appColors.textSecondary,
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
                    kind: WifiCredentialKind.ssid,
                    value: ssid,
                    onCopy: () => _copyField(WifiCredentialKind.ssid, ssid),
                  ),
                  Divider(height: 18, color: context.appColors.border),
                  _CredRow(
                    kind: WifiCredentialKind.password,
                    value: password,
                    onCopy: () =>
                        _copyField(WifiCredentialKind.password, password),
                  ),
                  if (ep != null) ...[
                    Divider(height: 18, color: context.appColors.border),
                    _CredRow(
                      kind: WifiCredentialKind.endpoint,
                      value: ep.displayEndpoint,
                      onCopy: () => _copyField(
                        WifiCredentialKind.endpoint,
                        ep.displayEndpoint,
                      ),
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
                  label: l.wifiSheetOpenWifiSettings,
                  icon: Icons.settings_rounded,
                  filled: false,
                  wrapLabel: true,
                  onPressed: transferring ? null : _openWifiSettings,
                );
                final copyButton = AccentButton(
                  label: l.wifiSheetCopyCredentials,
                  icon: Icons.copy_all_rounded,
                  filled: false,
                  wrapLabel: true,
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
            Text(
              l.wifiSheetAutoDetectNote,
              style: TextStyle(
                color: context.appColors.textSecondary,
                fontSize: 11,
              ),
            ),
            // Only shown before the first (automatic) attempt — once that's
            // resolved (success navigates away; failure shows p.error below
            // instead), this must not linger next to an idle "开始导出"
            // button implying a start that already stalled.
            if (_reachable && !transferring && !_autoStarted) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    Icons.check_circle_rounded,
                    color: context.appColors.mint,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      l.wifiSheetAutoStartNotice,
                      style: TextStyle(
                        color: context.appColors.mint,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            ],
            if (leaving) ...[
              const SizedBox(height: 12),
              Text(
                l.wifiSheetLeavingHotspot,
                key: const ValueKey('wifi-join-leaving'),
                style: TextStyle(
                  color: context.appColors.textSecondary,
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
            ],
            if (_completedStage) ...[
              const SizedBox(height: 12),
              Row(
                key: const ValueKey('wifi-join-network-status'),
                children: [
                  Icon(
                    stage == WifiAutoJoinStage.attention
                        ? Icons.warning_amber_rounded
                        : Icons.check_circle_rounded,
                    color: stage == WifiAutoJoinStage.attention
                        ? context.appColors.amber
                        : context.appColors.mint,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      stage == WifiAutoJoinStage.attention
                          ? (c.wifiHotspotRestoreUnconfirmed
                                ? l.wifiSheetNetworkAttentionRestore
                                : l.wifiSheetNetworkAttention)
                          : stage == WifiAutoJoinStage.restored
                          ? l.wifiSheetNetworkRestored
                          : l.wifiSheetNetworkLeftHotspot,
                      style: TextStyle(
                        color: stage == WifiAutoJoinStage.attention
                            ? context.appColors.amber
                            : context.appColors.mint,
                        fontSize: 12,
                      ),
                    ),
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
                    backgroundColor: context.appColors.border,
                    color: context.appColors.mint,
                  ),
                ),
              if (p.totalFiles > 0) ...[
                const SizedBox(height: 6),
                Text(
                  _exportFileProgressText(
                    l,
                    p,
                    current:
                        p.currentFileIndex.clamp(0, p.totalFiles) +
                        (p.phase == ExportPhase.transferring &&
                                p.currentFileIndex < p.totalFiles
                            ? 1
                            : 0),
                  ),
                  style: TextStyle(
                    color: context.appColors.textMuted,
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
              InlineBanner(
                key: const ValueKey('wifi-export-error'),
                message: l.wifiSheetExportFailedNoFiles,
                maxLines: 4,
              ),
            ],
            if (rejected.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                l.wifiSheetIntegrityFailed(
                  rejected.join(l.wifiSheetRejectedListSeparator),
                ),
                key: const ValueKey('wifi-export-rejected'),
                style: TextStyle(
                  color: context.appColors.coral,
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
            ],
            const SizedBox(height: 16),
            if (leaving)
              AccentButton(
                key: const ValueKey('wifi-export-close'),
                label: l.commonClose,
                icon: Icons.close_rounded,
                color: context.appColors.textMuted,
                wrapLabel: true,
                onPressed: () => Navigator.of(context).pop(),
              )
            else if (_completedStage) ...[
              if (stage == WifiAutoJoinStage.attention) ...[
                AccentButton(
                  key: const ValueKey('wifi-join-retry-leave'),
                  label: l.wifiSheetRetryLeave,
                  icon: Icons.refresh_rounded,
                  wrapLabel: true,
                  onPressed: () async {
                    await c.retryWifiHotspotCleanup();
                    if (!mounted) return;
                    setState(() {});
                  },
                ),
                const SizedBox(height: 8),
                AccentButton(
                  label: l.wifiSheetOpenWifiSettings,
                  icon: Icons.settings_rounded,
                  filled: false,
                  wrapLabel: true,
                  onPressed: _openWifiSettings,
                ),
                const SizedBox(height: 8),
              ],
              AccentButton(
                key: const ValueKey('wifi-export-close'),
                label: l.commonClose,
                icon: Icons.close_rounded,
                filled: false,
                color: context.appColors.textMuted,
                wrapLabel: true,
                onPressed: () => Navigator.of(context).pop(),
              ),
            ] else if (failure)
              AccentButton(
                key: const ValueKey('wifi-export-close'),
                label: l.commonClose,
                icon: Icons.close_rounded,
                color: context.appColors.textMuted,
                wrapLabel: true,
                onPressed: () {
                  // Nothing verified was saved: drop the failed session state
                  // before leaving so the Files banner does not keep showing a
                  // dead transfer.
                  c.clearExportState();
                  Navigator.of(context).pop();
                },
              )
            else ...[
              if (!joining &&
                  !transferring &&
                  !_reachable &&
                  p.phase == ExportPhase.awaitJoin &&
                  c.wifiAutoJoinHotspot) ...[
                AccentButton(
                  key: const ValueKey('wifi-join-retry-auto'),
                  label: l.wifiSheetRetryAutoJoin,
                  icon: Icons.wifi_rounded,
                  filled: false,
                  wrapLabel: true,
                  onPressed: () async {
                    await c.retryWifiAutoJoin();
                    if (mounted) await _awaitNetwork();
                  },
                ),
                const SizedBox(height: 8),
              ],
              if (!joining) ...[
                AccentButton(
                  key: const ValueKey('wifi-export-primary'),
                  label: transferring
                      ? l.wifiSheetExportingButton
                      : _reachable
                      ? l.wifiSheetStartExport
                      : l.wifiSheetJoinedWifiContinue,
                  icon: Icons.download_done_rounded,
                  color: context.appColors.mint,
                  wrapLabel: true,
                  onPressed: transferring ? null : _continueExport,
                ),
                const SizedBox(height: 10),
              ],
              AccentButton(
                key: const ValueKey('wifi-export-cancel'),
                label: l.wifiSheetCancelExport,
                filled: false,
                color: context.appColors.textMuted,
                wrapLabel: true,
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
        ? context.appColors.mint
        : active
        ? context.appColors.accent
        : context.appColors.textMuted;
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
                  ? context.appColors.mint.withValues(alpha: 0.15)
                  : active
                  ? context.appColors.accent.withValues(alpha: 0.12)
                  : context.appColors.bgElevated,
              shape: BoxShape.circle,
              border: Border.all(color: color.withValues(alpha: 0.5)),
            ),
            child: done
                ? Icon(
                    Icons.check_rounded,
                    size: 14,
                    color: context.appColors.mint,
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
                    ? context.appColors.textPrimary
                    : context.appColors.textMuted,
              ),
            ),
          ),
          if (active && !done)
            SizedBox(
              width: 14,
              height: 14,
              child: reduceMotion
                  ? Icon(
                      Icons.hourglass_top_rounded,
                      size: 13,
                      color: context.appColors.accent,
                    )
                  : CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: context.appColors.accent,
                    ),
            ),
        ],
      ),
    );
  }
}

/// Which credential a [_CredRow] displays; drives the row label, copy tooltip
/// and copied-confirmation copy without inspecting localized text.
enum WifiCredentialKind { ssid, password, endpoint }

class _CredRow extends StatelessWidget {
  const _CredRow({
    required this.kind,
    required this.value,
    required this.onCopy,
  });

  final WifiCredentialKind kind;
  final String value;
  final VoidCallback onCopy;

  static String _label(WifiCredentialKind kind, AppLocalizations l) =>
      switch (kind) {
        WifiCredentialKind.ssid => 'SSID',
        WifiCredentialKind.password => l.wifiSheetPasswordLabel,
        WifiCredentialKind.endpoint => l.wifiSheetEndpointLabel,
      };

  static String _copyTooltip(WifiCredentialKind kind, AppLocalizations l) =>
      switch (kind) {
        WifiCredentialKind.ssid => l.wifiSheetCopySsidTooltip,
        WifiCredentialKind.password => l.wifiSheetCopyPasswordTooltip,
        WifiCredentialKind.endpoint => l.wifiSheetCopyEndpointTooltip,
      };

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Row(
      children: [
        SizedBox(
          width: 72,
          child: Text(
            _label(kind, l),
            style: TextStyle(
              color: context.appColors.textSecondary,
              fontSize: 12,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              color: context.appColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
              fontSize: 13,
            ),
          ),
        ),
        IconButton(
          tooltip: _copyTooltip(kind, l),
          onPressed: onCopy,
          icon: const Icon(Icons.copy_rounded, size: 18),
          color: context.appColors.accent,
        ),
      ],
    );
  }
}
