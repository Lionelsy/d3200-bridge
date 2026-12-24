import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../protocol/firmware_compat.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import 'widgets.dart';

/// Feishu-style post-connect success + tips carousel.
///
/// 1. 连接成功 (battery) → 继续
/// 2. 开始录音 → 下一步
/// 3. 佩戴麦克风 → 下一步
/// 4. 下载录音 → 我知道了
class ConnectOnboarding extends StatefulWidget {
  const ConnectOnboarding({super.key, required this.onDone, this.onClose});

  final VoidCallback onDone;
  final VoidCallback? onClose;

  @override
  State<ConnectOnboarding> createState() => _ConnectOnboardingState();
}

class _ConnectOnboardingState extends State<ConnectOnboarding> {
  /// 0 = success; 1..2 = tips; 3 = auto-sync finale.
  int _step = 0;

  static List<_TipPage> _tipPages(AppLocalizations l) => <_TipPage>[
    _TipPage(
      title: l.menuStartRecording,
      body: l.onboardTipRecordBody,
      image: 'assets/product/guide_record.webp',
      highlight: _TipHighlight.recordButton,
    ),
    _TipPage(
      title: l.onboardTipWearTitle,
      body: l.onboardTipWearBody,
      image: 'assets/product/guide_wear.webp',
      highlight: _TipHighlight.none,
    ),
  ];

  void _next() {
    if (_step < 1 + _tipPages(AppL10n.current).length) {
      setState(() => _step++);
    } else {
      widget.onDone();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 280),
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      child: KeyedSubtree(key: ValueKey(_step), child: _buildStep(context)),
    );
  }

  Widget _buildStep(BuildContext context) {
    final l = context.l10n;
    final tipPages = _tipPages(l);
    if (_step == 0) {
      return _SuccessStep(
        onContinue: _next,
        onClose: widget.onClose ?? widget.onDone,
      );
    }
    final tipIndex = _step - 1;
    if (tipIndex < tipPages.length) {
      final page = tipPages[tipIndex];
      return _TipStep(
        page: page,
        pageIndex: tipIndex,
        pageCount: tipPages.length + 1, // tips + finale
        primaryLabel: l.onboardNext,
        onPrimary: _next,
        onClose: widget.onClose ?? widget.onDone,
      );
    }
    // Finale: auto-sync (local equivalent of Feishu 智能纪要).
    return _TipStep(
      page: _TipPage(
        title: l.onboardTipSyncTitle,
        body: l.onboardTipSyncBody,
        image: 'assets/product/guide_sync.webp',
        highlight: _TipHighlight.none,
      ),
      pageIndex: tipPages.length,
      pageCount: tipPages.length + 1,
      primaryLabel: l.onboardGotIt,
      onPrimary: widget.onDone,
      onClose: widget.onClose ?? widget.onDone,
      primaryFilled: true,
    );
  }
}

/// Accent fill for the finale CTA. Size, radius and type come from the global
/// button theme (32 pt / [AppRadius.controlBorder] / [AppType.button]).
ButtonStyle _filledActionStyle(AppThemeColors colors) =>
    FilledButton.styleFrom(
      backgroundColor: colors.accent,
      foregroundColor: colors.onAccent,
      shape: const RoundedRectangleBorder(
        borderRadius: AppRadius.controlBorder,
      ),
      textStyle: AppType.button,
    );

enum _TipHighlight { none, recordButton }

class _TipPage {
  const _TipPage({
    required this.title,
    required this.body,
    required this.image,
    this.highlight = _TipHighlight.none,
  });

  final String title;
  final String body;
  final String image;
  final _TipHighlight highlight;
}

/// 连接成功 (or a truthful 断开 state) — dual battery snapshot.
class _SuccessStep extends StatelessWidget {
  const _SuccessStep({required this.onContinue, required this.onClose});

  final VoidCallback onContinue;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = context.watch<RecorderController>();
    final connected = c.connected;
    final device = c.activeDevice ?? c.lastKnownDevice;
    final info = c.infoForDevice(device?.id);
    // Battery values only describe a live link. `lastKnownInfo` survives a
    // drop, but presenting it as a current reading would be stale data.
    final mic = connected ? info?.battery : null;
    final box = connected ? info?.boxBattery : null;
    // Charging belongs to the live snapshot as well: a dropped link must not
    // keep claiming 充电中.
    final micCharging = connected && (info?.charging ?? false);
    final boxCharging = connected && (info?.boxCharging ?? false);
    final error = c.errorMessage;
    // Truthful-live rule: a dropped link reports only the drop, never a
    // firmware hint for a device it no longer talks to. An error that already
    // carries the same firmware advice keeps that one sentence.
    final fwShort =
        connected &&
            !FirmwareCompat.errorCarriesFailureAdvice(
              error,
              c.currentFirmwareVersion,
              l10n: l,
            )
        ? c.firmwareShortNotice
        : null;
    final readingBattery = connected && info == null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 28),
      child: Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              tooltip: l.onboardCloseGuide,
              onPressed: onClose,
              icon: const Icon(Icons.close_rounded),
            ),
          ),
          Text(
            connected ? l.onboardConnectSuccess : l.onboardConnectLost,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              color: context.appColors.textPrimary,
            ),
          ),
          if (!connected) ...[
            const SizedBox(height: 10),
            Text(
              l.onboardConnectLostBody,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                color: context.appColors.textSecondary,
              ),
            ),
          ],
          if (error != null) ...[
            const SizedBox(height: 10),
            InlineBanner(
              message: error,
              maxLines: 2,
              onDismiss: () => c.clearError(error),
              onDetails: () => _showErrorDetails(context, error),
            ),
          ],
          if (fwShort != null) ...[
            const SizedBox(height: 10),
            InlineBanner(
              key: const ValueKey('onboarding-firmware-notice'),
              message: fwShort,
              maxLines: 2,
              color: context.appColors.amber,
              icon: Icons.info_outline_rounded,
              liveRegion: false,
            ),
          ],
          const SizedBox(height: 20),
          Expanded(
            // At the minimum window and 2x text the header banners leave too
            // little height for the battery cards. Scroll the middle instead
            // of overflowing while the header and bottom action stay pinned;
            // when it fits, the min-height box keeps the cards filling the
            // available height as before.
            child: LayoutBuilder(
              builder: (context, constraints) {
                return SingleChildScrollView(
                  key: const ValueKey('onboarding-success-scroll'),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: IntrinsicHeight(
                      child: Column(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Expanded(
                                  child: _BatteryProductCard(
                                    image:
                                        'assets/product/guide_connect_device.webp',
                                    percent: mic,
                                    charging: micCharging,
                                    label: l.deviceMicLabel,
                                    pack: BatteryPack.mic,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: _BatteryProductCard(
                                    image:
                                        'assets/product/guide_connect_case.webp',
                                    percent: box,
                                    charging: boxCharging,
                                    label: l.deviceBoxLabel,
                                    pack: BatteryPack.box,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (readingBattery) ...[
                            const SizedBox(height: 8),
                            Text(
                              l.deviceBatteryReading,
                              style: TextStyle(
                                fontSize: 12,
                                color: context.appColors.textMuted,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          // Every step uses the same bottom action slot: global 32 pt control
          // height, 6 pt radius and a right-aligned button. Only the finale is
          // filled; earlier steps stay as a quiet text action.
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              // A dropped link has no tips to continue into: the body tells
              // the user to close and rescan, so the primary action must close
              // the sheet instead of opening the recording-tips carousel.
              onPressed: connected ? onContinue : onClose,
              child: Text(connected ? l.libraryContinue : l.commonClose),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shows the whole failure reason when the success-step banner clamps it.
Future<void> _showErrorDetails(BuildContext context, String error) {
  final l = context.l10n;
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      title: Text(l.onboardConnectFailedDetails),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight:
              MediaQuery.sizeOf(dialogContext).height *
              AppLayout.dialogContentMaxHeightFactor,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('onboarding-error-details-scroll'),
          child: SelectableText(
            error,
            key: const ValueKey('onboarding-error-details'),
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('onboarding-error-details-close'),
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(l.commonClose),
        ),
      ],
    ),
  );
}

/// Which product's battery a card describes; drives the fallback icon
/// independently of the localized label.
enum BatteryPack { mic, box }

class _BatteryProductCard extends StatelessWidget {
  const _BatteryProductCard({
    required this.image,
    required this.percent,
    required this.label,
    required this.pack,
    this.charging = false,
  });

  final String image;

  /// Null means the device has not reported this battery; the card shows
  /// 「—」 instead of a fabricated 0 %. Zero still renders as `0%`.
  final int? percent;
  final String label;
  final BatteryPack pack;
  final bool charging;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = percent;
    final p = value == null ? 0.0 : value.clamp(0, 100) / 100.0;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        // Flexible keeps the artwork from overflowing a short sheet / large
        // text scale; the fixed copy below always stays visible.
        Flexible(
          child: Image.asset(
            image,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => Icon(
              pack == BatteryPack.box
                  ? Icons.battery_charging_full_rounded
                  : Icons.mic_external_on_rounded,
              size: 72,
              color: context.appColors.textMuted,
            ),
          ),
        ),
        const SizedBox(height: 16),
        // The two cards share a 130 pt column at 320 / 2.0x; scale the
        // percent + bolt row down instead of overflowing the card.
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (charging) ...[
                Icon(
                  Icons.bolt_rounded,
                  color: context.appColors.amber,
                  size: 14,
                  semanticLabel: l.commonCharging,
                ),
                const SizedBox(width: AppSpacing.xxs),
              ],
              Text(
                value == null ? '—' : '${value.clamp(0, 100)}%',
                // Percent copy stays primary; only the bar carries the
                // threshold colour (spec: 电量文字不染警示色).
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: context.appColors.textPrimary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: p,
            minHeight: 6,
            backgroundColor: context.appColors.border,
            // Same 50 / 20 thresholds as BatteryRing/BatteryGauge.
            color: batteryColorFor(value, context.appColors),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, color: context.appColors.textMuted),
        ),
      ],
    );
  }
}

class _TipStep extends StatelessWidget {
  const _TipStep({
    required this.page,
    required this.pageIndex,
    required this.pageCount,
    required this.primaryLabel,
    required this.onPrimary,
    required this.onClose,
    this.primaryFilled = false,
  });

  final _TipPage page;
  final int pageIndex;
  final int pageCount;
  final String primaryLabel;
  final VoidCallback onPrimary;
  final VoidCallback onClose;
  final bool primaryFilled;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 28),
      child: Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              tooltip: context.l10n.onboardCloseGuide,
              onPressed: onClose,
              icon: const Icon(Icons.close_rounded),
            ),
          ),
          Expanded(
            // At the 720x560 minimum window with 2x text the fixed 200 pt
            // illustration plus its copy no longer fit above the pinned page
            // dots/action. Scrolling keeps every paragraph reachable instead
            // of overflowing the sheet; when it fits, the min-height box keeps
            // the group vertically centred as before.
            child: LayoutBuilder(
              builder: (context, constraints) {
                return SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(
                          height: 200,
                          child: Center(
                            child: SizedBox(
                              width: 200,
                              height: 200,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Image.asset(
                                    page.image,
                                    height: 180,
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, _, _) => Image.asset(
                                      'assets/product/guide_connect_device.webp',
                                      height: 160,
                                      errorBuilder: (_, _, _) => Icon(
                                        Icons.headphones_rounded,
                                        size: 96,
                                        color: context.appColors.textMuted,
                                      ),
                                    ),
                                  ),
                                  if (page.highlight ==
                                      _TipHighlight.recordButton)
                                    const Positioned.fill(
                                      child: Align(
                                        alignment: Alignment(0.53, 0.18),
                                        child: _PulseDot(),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 28),
                        Text(
                          page.title,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: context.appColors.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          page.body,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 14,
                            height: 1.5,
                            color: context.appColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          // Page dots (tips + finale).
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(pageCount, (i) {
              final on = i == pageIndex;
              return Container(
                margin: const EdgeInsets.symmetric(horizontal: 3),
                width: on ? 14 : 6,
                height: 6,
                decoration: BoxDecoration(
                  color: on ? context.appColors.accent : context.appColors.border,
                  borderRadius: BorderRadius.circular(3),
                ),
              );
            }),
          ),
          const SizedBox(height: AppSpacing.md),
          Align(
            alignment: Alignment.centerRight,
            child: primaryFilled
                ? FilledButton(
                    onPressed: onPrimary,
                    style: _filledActionStyle(context.appColors),
                    child: Text(primaryLabel),
                  )
                : TextButton(onPressed: onPrimary, child: Text(primaryLabel)),
          ),
        ],
      ),
    );
  }
}

class _PulseDot extends StatefulWidget {
  const _PulseDot();

  @override
  State<_PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<_PulseDot>
    with SingleTickerProviderStateMixin {
  /// Ring diameter of the record-button hint. Only the deleted centre-highlight
  /// page used to pass a larger size, so the value is fixed here.
  static const double _baseSize = 22;

  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduce Motion: keep the hint as a static marker. A repeating controller
    // would keep scheduling frames even though nothing visibly moves.
    if (MediaQuery.disableAnimationsOf(context)) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_c.value);
        final s = _baseSize + 10 * t;
        return Container(
          width: s,
          height: s,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: context.appColors.accent.withValues(alpha: 0.25 + 0.25 * t),
            border: Border.all(
              color: context.appColors.accent.withValues(alpha: 0.7),
              width: 2.5,
            ),
          ),
          child: Center(
            child: Container(
              width: _baseSize * 0.45,
              height: _baseSize * 0.45,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: context.appColors.accent,
              ),
            ),
          ),
        );
      },
    );
  }
}
