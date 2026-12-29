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
Future<void> startWifiExport(
  BuildContext context,
  RecorderController c, {
  VoidCallback? onViewLocalRecordings,
}) async {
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
    builder: (ctx) => _WifiJoinSheet(
      controller: c,
      onViewLocalRecordings: onViewLocalRecordings,
    ),
  );
}

class _WifiJoinSheet extends StatefulWidget {
  const _WifiJoinSheet({required this.controller, this.onViewLocalRecordings});

  final RecorderController controller;

  /// Switches the library to the local exports tab from the result footer.
  final VoidCallback? onViewLocalRecordings;

  @override
  State<_WifiJoinSheet> createState() => _WifiJoinSheetState();
}

class _WifiJoinSheetState extends State<_WifiJoinSheet> {
  bool _beginning = true;
  bool _running = false;
  bool _reachable = false;
  bool _probing = true;
  bool _autoStarted = false;
  bool _manualExpanded = false;
  int _waitGeneration = 0;

  /// True once the attempt reached a terminal result (success with a network
  /// stage, partial result or failure); the sheet then renders the staged
  /// result tree instead of the join/transfer stages.
  bool _showResult = false;

  /// Whether the result's file diagnostics list is expanded.
  bool _detailsExpanded = false;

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
      _probing = false;
    });
    final c = widget.controller;
    try {
      await c.continueWifiExport();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _showResult = true;
        _detailsExpanded = false;
      });
      return;
    }
    if (!mounted) return;
    final s = c.wifiExportResultSummary;
    if (s.kind == WifiExportResultKind.allSaved && s.networkStage == null) {
      Navigator.of(context).pop();
      final savedText = c.connected
          ? context.l10n.wifiSheetSavedCount(s.savedCount)
          : context.l10n.wifiSheetSavedCountBle(s.savedCount);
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
    if (s.kind == WifiExportResultKind.none &&
        c.exportProgress.phase == ExportPhase.idle) {
      setState(() => _running = false);
      return;
    }
    setState(() {
      _running = false;
      _showResult = true;
      _detailsExpanded = false;
    });
  }

  Future<void> _restartSession() async {
    if (_running) return;
    _waitGeneration++;
    setState(() {
      _beginning = true;
      _running = false;
      _reachable = false;
      _probing = true;
      _autoStarted = false;
      _manualExpanded = false;
      _showResult = false;
      _detailsExpanded = false;
    });
    await _startSession();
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

  Future<void> _copyDiagnostics(
    AppLocalizations l,
    WifiExportResultSummary s,
  ) async {
    await Clipboard.setData(ClipboardData(text: _wifiDiagnosticsBlock(l, s)));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(l.wifiResultDiagnosticsCopied)));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = context.watch<RecorderController>();
    final p = c.exportProgress;
    final leaving = p.phase == ExportPhase.leaving;
    final verifying = !_showResult && c.wifiExportVerifying;
    final transferring =
        !_showResult &&
        !leaving &&
        !verifying &&
        (_running ||
            p.phase == ExportPhase.connectingWs ||
            p.phase == ExportPhase.transferring);
    final joining =
        !_showResult &&
        !leaving &&
        !verifying &&
        !transferring &&
        (_beginning ||
            (p.phase == ExportPhase.awaitJoin &&
                (p.autoJoinStage == WifiAutoJoinStage.starting ||
                    p.autoJoinStage == WifiAutoJoinStage.joining)));
    final showManual =
        !_showResult &&
        !leaving &&
        !verifying &&
        !transferring &&
        (!joining || _manualExpanded);

    final live = c.wifiExportResultSummary;
    final WifiExportResultSummary? summary = !_showResult
        ? null
        : live.kind != WifiExportResultKind.none
        ? live
        : (p.phase == ExportPhase.idle
              ? null
              : WifiExportResultSummary.unverifiedFailure(
                  progress: p,
                  restoreUnconfirmed: c.wifiHotspotRestoreUnconfirmed,
                  errorMessage: c.errorMessage,
                ));

    final padding = EdgeInsets.only(
      left: 20,
      right: 20,
      top: 16,
      bottom: MediaQuery.of(context).viewInsets.bottom + 24,
    );

    if (_showResult) {
      return Padding(
        padding: padding,
        child: summary == null
            ? const SizedBox.shrink()
            : _buildResult(context, l, context.appColors, c, summary),
      );
    }

    final ssid = p.ssid ?? '—';
    final password = p.password ?? '—';
    final ep = p.endpoint;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final transferValue = p.phase == ExportPhase.transferring
        ? p.batchFraction
        : null;

    if (verifying) {
      return Padding(
        padding: padding,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l.wifiSheetTitleVerifying,
                style: Theme.of(context).textTheme.headlineMedium,
              ),
              const SizedBox(height: 12),
              Row(
                key: const ValueKey('wifi-join-verifying'),
                children: [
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
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      l.wifiSheetVerifyingDetail,
                      style: AppType.body.copyWith(
                        color: context.appColors.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final verified = c.wifiExportVerified;
    final saved = c.wifiExportSavedPaths;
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
            if (!leaving) ...[
              const SizedBox(height: 12),
              // Step checklist
              _ExportStep(index: 1, title: l.wifiSheetStep1Title, done: true),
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
            ],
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
                _beginning
                    ? l.wifiSheetPreparingHotspot
                    : l.wifiSheetJoiningHotspot,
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

  Widget _buildResult(
    BuildContext context,
    AppLocalizations l,
    AppThemeColors colors,
    RecorderController c,
    WifiExportResultSummary s,
  ) {
    final reasons = _wifiResultReasonLines(l, s);
    final nextStep = _wifiResultNextStep(l, s);
    final networkLine = _wifiResultNetworkLine(l, s);
    final networkTone = _wifiResultNetworkTone(s);
    final netColor = _wifiResultToneColor(colors, networkTone);
    final netIcon = _wifiResultToneIcon(networkTone);
    final footerButtons = <Widget>[
      AccentButton(
        key: const ValueKey('wifi-export-close'),
        label: l.commonClose,
        icon: Icons.close_rounded,
        filled: false,
        color: colors.textMuted,
        height: AppLayout.controlMd,
        expand: false,
        wrapLabel: true,
        onPressed: () {
          if (s.kind == WifiExportResultKind.failed) {
            c.clearExportState();
            Navigator.of(context).pop();
          } else {
            Navigator.of(context).pop();
          }
        },
      ),
      if (s.networkStage == WifiAutoJoinStage.attention)
        AccentButton(
          key: const ValueKey('wifi-join-retry-leave'),
          label: l.wifiSheetRetryLeave,
          icon: Icons.refresh_rounded,
          filled: false,
          height: AppLayout.controlMd,
          expand: false,
          wrapLabel: true,
          onPressed: () async {
            await c.retryWifiHotspotCleanup();
            if (mounted) setState(() {});
          },
        )
      else if (s.retryable &&
          c.connected &&
          c.files.isNotEmpty &&
          !c.isExporting &&
          !c.isWifiExportSession)
        AccentButton(
          key: const ValueKey('wifi-export-retry'),
          label: l.wifiSheetRetryExport,
          icon: Icons.refresh_rounded,
          filled: false,
          height: AppLayout.controlMd,
          expand: false,
          wrapLabel: true,
          onPressed: _restartSession,
        ),
      AccentButton(
        key: const ValueKey('wifi-export-view-local'),
        label: l.wifiResultViewLocal,
        icon: Icons.folder_open_rounded,
        filled: true,
        height: AppLayout.controlMd,
        expand: false,
        wrapLabel: true,
        onPressed: () {
          Navigator.of(context).pop();
          widget.onViewLocalRecordings?.call();
        },
      ),
    ];

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Flexible(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 480,
              maxHeight: MediaQuery.sizeOf(context).height * 0.8,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.8 * 0.5,
                  ),
                  child: SingleChildScrollView(
                    key: const ValueKey('wifi-result-header-scroll'),
                    child: Column(
                      key: const ValueKey('wifi-result-header'),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Icon(
                              _wifiResultToneIcon(s.tone),
                              size: 22,
                              color: _wifiResultToneColor(colors, s.tone),
                            ),
                            const SizedBox(width: AppSpacing.sm),
                            Expanded(
                              child: Text(
                                _wifiResultTitle(l, s),
                                key: const ValueKey('wifi-result-title'),
                                style: AppType.pageTitle.copyWith(
                                  fontSize: 17,
                                  height: 22 / 17,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.md),
                        Text(
                          _wifiResultConclusion(l, s),
                          key: const ValueKey('wifi-join-status'),
                          style: AppType.body.copyWith(
                            fontWeight: FontWeight.w500,
                            color: colors.textPrimary,
                          ),
                        ),
                        if (reasons.isNotEmpty || nextStep != null) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Column(
                            key: const ValueKey('wifi-export-error'),
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final line in reasons)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    bottom: AppSpacing.xs,
                                  ),
                                  child: Text(
                                    line,
                                    style: AppType.body.copyWith(
                                      color: colors.textSecondary,
                                    ),
                                  ),
                                ),
                              if (nextStep != null)
                                Text(
                                  nextStep,
                                  style: AppType.body.copyWith(
                                    color: colors.textSecondary,
                                  ),
                                ),
                            ],
                          ),
                        ],
                        if (networkLine != null) ...[
                          const SizedBox(height: AppSpacing.md),
                          Row(
                            key: const ValueKey('wifi-join-network-status'),
                            children: [
                              Icon(netIcon, size: 16, color: netColor),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  networkLine,
                                  style: TextStyle(
                                    color: netColor,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (s.hasDiagnostics) ...[
                  const SizedBox(height: AppSpacing.md),
                  Flexible(
                    child: SingleChildScrollView(
                      key: const ValueKey('wifi-result-middle'),
                      child: _buildDiagnostics(l, colors, s),
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.lg),
                Wrap(
                  key: const ValueKey('wifi-result-footer'),
                  alignment: WrapAlignment.end,
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.sm,
                  children: footerButtons,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDiagnostics(
    AppLocalizations l,
    AppThemeColors colors,
    WifiExportResultSummary s,
  ) {
    final detail = AppType.secondary.copyWith(height: 17 / 12);
    return Column(
      key: const ValueKey('wifi-export-rejected'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('wifi-result-details-toggle'),
            style: TextButton.styleFrom(
              minimumSize: const Size(0, AppLayout.controlMd),
              foregroundColor: colors.accent,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
            ),
            onPressed: () =>
                setState(() => _detailsExpanded = !_detailsExpanded),
            icon: Icon(
              _detailsExpanded
                  ? Icons.expand_more_rounded
                  : Icons.chevron_right_rounded,
              size: 18,
            ),
            label: Text(
              l.wifiResultDetailsToggle(s.diagnostics.length),
              style: AppType.body.copyWith(
                fontWeight: FontWeight.w500,
                color: colors.accent,
              ),
            ),
          ),
        ),
        if (_detailsExpanded) ...[
          ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: AppLayout.resultScrollMaxHeight,
            ),
            child: SingleChildScrollView(
              key: const ValueKey('wifi-result-details-list'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l.wifiResultDetailsColumnFile,
                          style: AppType.meta.copyWith(color: colors.textMuted),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Flexible(
                        child: Text(
                          l.wifiResultDetailsColumnStatus,
                          textAlign: TextAlign.right,
                          style: AppType.meta.copyWith(color: colors.textMuted),
                        ),
                      ),
                    ],
                  ),
                  Divider(height: AppSpacing.sm, color: colors.border),
                  for (var i = 0; i < s.diagnostics.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.xs,
                      ),
                      child: Row(
                        key: ValueKey('wifi-result-details-row-$i'),
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              s.diagnostics[i].fileName,
                              style: detail.copyWith(color: colors.textPrimary),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Flexible(
                            child: Text(
                              _wifiResultStatusLabel(
                                l,
                                s.diagnostics[i].status,
                              ),
                              textAlign: TextAlign.right,
                              style: detail.copyWith(
                                color: _wifiResultStatusColor(
                                  colors,
                                  s.diagnostics[i].status,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Align(
            alignment: Alignment.centerRight,
            child: AccentButton(
              key: const ValueKey('wifi-result-copy-diagnostics'),
              label: l.wifiResultCopyDiagnostics,
              icon: Icons.copy_rounded,
              filled: false,
              height: AppLayout.controlMd,
              expand: false,
              wrapLabel: true,
              onPressed: () => _copyDiagnostics(l, s),
            ),
          ),
        ],
      ],
    );
  }
}

String _wifiResultTitle(AppLocalizations l, WifiExportResultSummary s) {
  switch (s.kind) {
    case WifiExportResultKind.allSaved:
      return l.wifiResultTitleSaved;
    case WifiExportResultKind.partial:
      return s.unsavedCount > 0
          ? l.wifiResultTitlePartial
          : l.wifiResultTitleSaved;
    case WifiExportResultKind.failed:
      return s.hasOwnershipUnconfirmed
          ? l.wifiResultTitleNotConfirmed
          : l.libraryExportIncomplete;
    case WifiExportResultKind.none:
      return '';
  }
}

String _wifiResultConclusion(AppLocalizations l, WifiExportResultSummary s) {
  switch (s.kind) {
    case WifiExportResultKind.allSaved:
      return l.wifiResultSummarySaved(s.savedCount);
    case WifiExportResultKind.partial:
      return s.unsavedCount > 0
          ? l.wifiResultSummaryPartial(s.savedCount, s.unsavedCount)
          : l.wifiResultSummarySaved(s.savedCount);
    case WifiExportResultKind.failed:
      if (s.hasOwnershipUnconfirmed) {
        return s.hasIntegrityFailure || s.hasMissingOrUnusable
            ? l.wifiResultSummaryMixed(s.unsavedCount)
            : l.wifiResultSummaryNotConfirmed(
                s.countOf(WifiExportFileStatus.ownershipUnconfirmed),
              );
      }
      return l.wifiResultSummaryNoneSaved;
    case WifiExportResultKind.none:
      return '';
  }
}

List<String> _wifiResultReasonLines(
  AppLocalizations l,
  WifiExportResultSummary s,
) {
  final lines = <String>[
    if (s.countOf(WifiExportFileStatus.integrityFailed) > 0)
      l.wifiResultReasonIntegrityFailed(
        s.countOf(WifiExportFileStatus.integrityFailed),
      ),
    if (s.countOf(WifiExportFileStatus.wavConversionFailed) > 0)
      l.wifiResultReasonWavConversionFailed(
        s.countOf(WifiExportFileStatus.wavConversionFailed),
      ),
    if (s.countOf(WifiExportFileStatus.ownershipUnconfirmed) > 0)
      l.wifiResultReasonOwnershipUnconfirmed(
        s.countOf(WifiExportFileStatus.ownershipUnconfirmed),
      ),
    if (s.countOf(WifiExportFileStatus.missingOrUnusable) > 0)
      l.wifiResultReasonMissingOrUnusable(
        s.countOf(WifiExportFileStatus.missingOrUnusable),
      ),
  ];
  if (s.kind == WifiExportResultKind.failed && s.diagnostics.isEmpty) {
    lines.add(s.detailText ?? l.wifiSheetExportFailedNoFiles);
  }
  return lines;
}

String? _wifiResultNextStep(AppLocalizations l, WifiExportResultSummary s) {
  switch (s.nextStep) {
    case WifiExportNextStep.none:
      return null;
    case WifiExportNextStep.retryExport:
      return l.wifiResultNextStepRetry;
    case WifiExportNextStep.checkLibrary:
      return l.wifiResultNextStepCheckLibrary;
    case WifiExportNextStep.originalsKept:
      return l.wifiResultNextStepOriginalsKept;
  }
}

String? _wifiResultNetworkLine(AppLocalizations l, WifiExportResultSummary s) {
  switch (s.networkStage) {
    case WifiAutoJoinStage.restored:
      return l.wifiSheetNetworkRestored;
    case WifiAutoJoinStage.left:
      return l.wifiSheetNetworkLeftHotspot;
    case WifiAutoJoinStage.attention:
      return s.restoreUnconfirmed
          ? l.wifiSheetNetworkAttentionRestore
          : l.wifiSheetNetworkAttention;
    case null:
    case WifiAutoJoinStage.starting:
    case WifiAutoJoinStage.joining:
    case WifiAutoJoinStage.connected:
    case WifiAutoJoinStage.leaving:
    case WifiAutoJoinStage.restoring:
      return null;
  }
}

WifiExportResultTone _wifiResultNetworkTone(WifiExportResultSummary s) =>
    s.networkStage == WifiAutoJoinStage.attention
    ? WifiExportResultTone.caution
    : WifiExportResultTone.success;

IconData _wifiResultToneIcon(WifiExportResultTone tone) => switch (tone) {
  WifiExportResultTone.success => Icons.check_circle_rounded,
  WifiExportResultTone.caution => Icons.warning_amber_rounded,
  WifiExportResultTone.error => Icons.error_outline_rounded,
};

Color _wifiResultToneColor(AppThemeColors colors, WifiExportResultTone tone) =>
    switch (tone) {
      WifiExportResultTone.success => colors.mint,
      WifiExportResultTone.caution => colors.amber,
      WifiExportResultTone.error => colors.coral,
    };

String _wifiResultStatusLabel(
  AppLocalizations l,
  WifiExportFileStatus status,
) => switch (status) {
  WifiExportFileStatus.integrityFailed => l.wifiResultStatusIntegrityFailed,
  WifiExportFileStatus.wavConversionFailed =>
    l.wifiResultStatusWavConversionFailed,
  WifiExportFileStatus.ownershipUnconfirmed =>
    l.wifiResultStatusOwnershipUnconfirmed,
  WifiExportFileStatus.missingOrUnusable => l.wifiResultStatusMissingOrUnusable,
};

Color _wifiResultStatusColor(
  AppThemeColors colors,
  WifiExportFileStatus status,
) => switch (status) {
  WifiExportFileStatus.integrityFailed => colors.coral,
  WifiExportFileStatus.missingOrUnusable => colors.coral,
  WifiExportFileStatus.wavConversionFailed => colors.amber,
  WifiExportFileStatus.ownershipUnconfirmed => colors.amber,
};

String _wifiDiagnosticsBlock(AppLocalizations l, WifiExportResultSummary s) {
  final lines = <String>[
    _wifiResultTitle(l, s),
    _wifiResultConclusion(l, s),
    ..._wifiResultReasonLines(l, s),
  ];
  final nextStep = _wifiResultNextStep(l, s);
  if (nextStep != null) lines.add(nextStep);
  final networkLine = _wifiResultNetworkLine(l, s);
  if (networkLine != null) lines.add(networkLine);
  for (final o in s.diagnostics) {
    lines.add('${o.fileName}: ${_wifiResultStatusLabel(l, o.status)}');
  }
  return lines.join('\n');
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
