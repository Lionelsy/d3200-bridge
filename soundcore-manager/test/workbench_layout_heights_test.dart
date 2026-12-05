import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:flutter_test/flutter_test.dart';

/// Phase 1 only pins the layout constants; the real row/hero widgets arrive in
/// phase 2. Keeping these numbers in one place prevents the list pane and the
/// popover from drifting independently.
void main() {
  test('library row heights', () {
    expect(AppLayout.localRowHeight, 72);
    expect(AppLayout.deviceRowHeight, 56);
  });

  test('hero heights', () {
    expect(AppLayout.liveHeroHeight, 88);
    expect(AppLayout.b2HeroHeight, 208);
  });

  test('popover sections fit the 520 pt ceiling', () {
    final sections =
        AppLayout.popoverHeaderHeight +
        AppLayout.popoverDeviceRowHeight +
        AppLayout.popoverStateHeight +
        AppLayout.popoverTransportHeight +
        AppLayout.popoverSoundFieldHeight +
        AppLayout.popoverConnectionCollapsedHeight +
        AppLayout.popoverFooterHeight +
        AppLayout.popoverPadding * 2;

    expect(sections, AppLayout.popoverCollapsedHeight);
    expect(sections, 300);
    expect(sections, lessThanOrEqualTo(AppLayout.popoverMaxHeight));
    expect(AppLayout.popoverMaxHeight, 520);
    expect(AppLayout.popoverMinHeight, 320);
    expect(AppLayout.popoverWidth, 360);

    // Expanding the candidate list (8 x 28 + 32) stays a scroll region past
    // the ceiling instead of growing the popover.
    expect(AppLayout.popoverConnectionExpandedExtra, 8 * 28 + 32);
    expect(
      sections + AppLayout.popoverConnectionExpandedExtra,
      greaterThan(AppLayout.popoverMaxHeight),
    );
  });

  test('shell and content measurements', () {
    expect(AppLayout.sidebarWidth, 200);
    expect(AppLayout.railWidth, 64);
    expect(AppLayout.listWidth, 320);
    expect(AppLayout.detailMinWidth, 480);
    expect(AppLayout.contentMaxWidth, 720);
    expect(AppLayout.bottomNavHeight, 56);
  });

  test('shared control measurements used by Home and Device', () {
    // Two control heights: primary 44, row-trailing/secondary 32.
    expect(AppLayout.controlLg, 44);
    expect(AppLayout.controlMd, 32);
    expect(AppLayout.controlMd, lessThan(AppLayout.controlLg));
    // The selection toolbar keeps its 48 pt hit area (spec §8.2's 40 is
    // treated as legacy).
    expect(AppLayout.selectionBarHeight, 48);
    // The compact switch is a 40 x 24 slot; the Material 52 x 32 track is
    // scaled inside it rather than laid out at its full size.
    expect(AppLayout.switchSlotWidth, 40);
    expect(AppLayout.switchSlotHeight, 24);
    // Alert dialogs stay inside the 720 pt content column.
    expect(AppLayout.dialogMaxWidth, 440);
    // The >=1.3x battery readout is a 48 pt bar, 3 pt thick.
    expect(AppLayout.gaugeWidth, 48);
    expect(AppLayout.gaugeThickness, 3);
    // The library header's state dot is a 6 pt mark inside this hit target.
    expect(AppLayout.statusDotBox, 20);
  });
}
