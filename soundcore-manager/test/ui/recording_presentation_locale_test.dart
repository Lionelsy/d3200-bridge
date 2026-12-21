// Localized contract for every pure presentation helper in
// `recording_presentation.dart`: all take states and every device-delete
// stage/reason/local-copy combination in Chinese and English.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/ui/recording_presentation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

RecordingViewData _view({
  bool live = false,
  bool paused = false,
  bool finalizing = false,
  bool audioLocked = false,
  String? path,
}) => RecordingViewData(
  reference: const RecordingReference(fileId: 1783917051, path: '/tmp/a.wav'),
  title: 'Recording',
  text: '',
  path: path,
  live: live,
  paused: paused,
  finalizing: finalizing,
  audioLocked: audioLocked,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  group('take labels zh/en', () {
    Map<RecordingTakeState, String> takeLabels(AppLocalizations l) => {
      RecordingTakeState.live: l.statusRecording,
      RecordingTakeState.paused: l.commonPaused,
      RecordingTakeState.unknown: l.menuStateTakeUnknown,
      RecordingTakeState.finalizing: l.commonSaving,
      RecordingTakeState.none: '',
    };

    test('recordingTakeLabel matches the catalog for every state', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        final expected = takeLabels(l);
        for (final state in RecordingTakeState.values) {
          expect(
            recordingTakeLabel(state, l10n: l),
            expected[state],
            reason: '${locale.languageCode}:$state',
          );
        }
      }
      expect(recordingTakeLabel(RecordingTakeState.live, l10n: en), isNot(
        recordingTakeLabel(RecordingTakeState.live, l10n: zh),
      ));
    });

    test('recordingDetailHeaderLabel falls back to the transcript title', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        expect(
          recordingDetailHeaderLabel(RecordingTakeState.none, l10n: l),
          l.recordingTranscriptTitle,
          reason: locale.languageCode,
        );
        for (final state in RecordingTakeState.values) {
          if (state == RecordingTakeState.none) continue;
          expect(
            recordingDetailHeaderLabel(state, l10n: l),
            takeLabels(l)[state],
            reason: '${locale.languageCode}:$state',
          );
        }
      }
    });

    test('recordingControlsLabel keeps the saving noun', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        final expected = <RecordingTakeState, String>{
          RecordingTakeState.live: l.statusRecording,
          RecordingTakeState.paused: l.commonPaused,
          RecordingTakeState.unknown: l.menuStateTakeUnknown,
          RecordingTakeState.finalizing: l.recordingSavingTake,
          RecordingTakeState.none: '',
        };
        for (final state in RecordingTakeState.values) {
          expect(
            recordingControlsLabel(state, l10n: l),
            expected[state],
            reason: '${locale.languageCode}:$state',
          );
        }
      }
    });

    test('activeRecordingBarLabel stays tappable in every state', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        final expected = <RecordingTakeState, String>{
          RecordingTakeState.live: l.recordingBarLiveOpen,
          RecordingTakeState.paused: l.recordingBarPausedOpen,
          RecordingTakeState.unknown: l.recordingBarUnknownOpen,
          RecordingTakeState.finalizing: l.recordingBarSavingOpen,
          RecordingTakeState.none: l.recordingBarOpen,
        };
        for (final state in RecordingTakeState.values) {
          expect(
            activeRecordingBarLabel(state, l10n: l),
            expected[state],
            reason: '${locale.languageCode}:$state',
          );
        }
      }
    });
  });

  group('recordingRowStatus zh/en', () {
    test('take states dominate transcript and encrypted hints', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        expect(
          recordingRowStatus(
            _view(live: true),
            hasTranscript: true,
            encryptedRaw: true,
            l10n: l,
          ),
          l.statusRecording,
          reason: locale.languageCode,
        );
        expect(
          recordingRowStatus(
            _view(paused: true),
            hasTranscript: true,
            l10n: l,
          ),
          l.commonPaused,
        );
        expect(
          recordingRowStatus(
            _view(finalizing: true),
            hasTranscript: true,
            l10n: l,
          ),
          l.commonSaving,
        );
        expect(
          recordingRowStatus(
            _view(),
            hasTranscript: true,
            unknown: true,
            l10n: l,
          ),
          l.menuStateTakeUnknown,
        );
      }
    });

    test('encrypted raw and transcript hints follow the locale', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        expect(
          recordingRowStatus(
            _view(),
            hasTranscript: true,
            encryptedRaw: true,
            l10n: l,
          ),
          l.recordingRowNotDecrypted,
          reason: locale.languageCode,
        );
        expect(
          recordingRowStatus(
            _view(),
            hasTranscript: true,
            l10n: l,
          ),
          l.recordingRowHasTranscript,
        );
        expect(
          recordingRowStatus(
            _view(),
            hasTranscript: false,
            l10n: l,
          ),
          isNull,
        );
        expect(
          recordingRowStatus(
            null,
            hasTranscript: false,
            l10n: l,
          ),
          isNull,
        );
      }
    });
  });

  group('emptyRecordingHint zh/en', () {
    test('every state and download combination follows the locale', () {
      for (final (l, locale) in [(zh, const Locale('zh')), (en, const Locale('en'))]) {
        expect(
          emptyRecordingHint(_view(live: true), l10n: l),
          l.recordingEmptyHintLive,
          reason: locale.languageCode,
        );
        expect(
          emptyRecordingHint(_view(paused: true), l10n: l),
          l.recordingEmptyHintLive,
        );
        expect(
          emptyRecordingHint(_view(finalizing: true), l10n: l),
          l.recordingEmptyHintFinalizing,
        );
        expect(
          emptyRecordingHint(_view(), unknown: true, l10n: l),
          l.recordingEmptyHintUnknown,
        );
        expect(
          emptyRecordingHint(_view(), l10n: l),
          l.recordingEmptyHintDownload,
        );
        expect(
          emptyRecordingHint(_view(), hasDeviceDownload: false, l10n: l),
          l.recordingEmptyHintNone,
        );
        expect(
          emptyRecordingHint(_view(audioLocked: true), l10n: l),
          l.recordingEmptyHintNone,
        );
        expect(
          emptyRecordingHint(_view(path: '/tmp/a.wav'), l10n: l),
          l.recordingEmptyHintNone,
        );
      }
    });
  });

  group('deviceDeleteStatusLabel zh/en', () {
    String expectedLabel(
      DeviceDeleteStatus status,
      AppLocalizations l,
    ) => switch (status.stage) {
      DeviceDeleteStage.pending => status.localCopyConfirmed
          ? l.recordingDeviceDeletePendingConfirmed
          : l.recordingDeviceDeletePending,
      DeviceDeleteStage.deleted => status.localCopyConfirmed
          ? l.recordingDeviceDeleteDeletedConfirmed
          : l.recordingDeviceDeleteDeleted,
      DeviceDeleteStage.unknown => l.recordingDeviceDeleteUnknown,
      DeviceDeleteStage.kept => switch (status.reason) {
        DeviceDeleteReason.localIncomplete =>
          l.recordingDeviceDeleteKeptLocalIncomplete,
        DeviceDeleteReason.manifestMismatch =>
          l.recordingDeviceDeleteKeptManifestMismatch,
        DeviceDeleteReason.manifestStale =>
          l.recordingDeviceDeleteKeptManifestStale,
        DeviceDeleteReason.pausedTake => l.recordingDeviceDeleteKeptPausedTake,
        DeviceDeleteReason.interruptedTake =>
          l.recordingDeviceDeleteKeptInterruptedTake,
        DeviceDeleteReason.deviceKeyTake =>
          l.recordingDeviceDeleteKeptDeviceKeyTake,
        DeviceDeleteReason.autoDeleteDisabled =>
          l.recordingDeviceDeleteKeptAutoDeleteDisabled,
        DeviceDeleteReason.ackRejected =>
          l.recordingDeviceDeleteKeptAckRejected,
        DeviceDeleteReason.stillPresent =>
          l.recordingDeviceDeleteKeptStillPresent,
        DeviceDeleteReason.supersededByNewTake =>
          l.recordingDeviceDeleteKeptSupersededByNewTake,
        DeviceDeleteReason.fileIdReused =>
          l.recordingDeviceDeleteKeptFileIdReused,
        _ => status.localCopyConfirmed
            ? l.recordingDeviceDeleteKeptLocalConfirmed
            : l.recordingDeviceDeleteKept,
      },
    };

    test('every stage, reason and local-copy verdict maps to zh and en copy', () {
      var checked = 0;
      for (final stage in DeviceDeleteStage.values) {
        for (final reason in DeviceDeleteReason.values) {
          for (final confirmed in [false, true]) {
            final status = DeviceDeleteStatus(
              stage: stage,
              reason: reason,
              localCopyConfirmed: confirmed,
            );
            final zhText = deviceDeleteStatusLabel(status, l10n: zh);
            final enText = deviceDeleteStatusLabel(status, l10n: en);
            expect(
              zhText,
              expectedLabel(status, zh),
              reason: 'zh:$stage/$reason/$confirmed',
            );
            expect(
              enText,
              expectedLabel(status, en),
              reason: 'en:$stage/$reason/$confirmed',
            );
            expect(zhText, isNotEmpty);
            expect(enText, isNotEmpty);
            expect(
              enText,
              isNot(zhText),
              reason: 'English copy must be translated: $stage/$reason/$confirmed',
            );
            checked++;
          }
        }
      }
      expect(checked, greaterThanOrEqualTo(40));
    });

    test('pending/deleted/unknown honor localCopyConfirmed as mapped', () {
      const pending = DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.manifestPending,
        localCopyConfirmed: true,
      );
      const pendingUnconfirmed = DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.manifestPending,
        localCopyConfirmed: false,
      );
      expect(deviceDeleteStatusLabel(pending, l10n: en), en.recordingDeviceDeletePendingConfirmed);
      expect(deviceDeleteStatusLabel(pendingUnconfirmed, l10n: en), en.recordingDeviceDeletePending);

      const deleted = DeviceDeleteStatus(
        stage: DeviceDeleteStage.deleted,
        reason: DeviceDeleteReason.confirmed,
        localCopyConfirmed: true,
      );
      const deletedUnconfirmed = DeviceDeleteStatus(
        stage: DeviceDeleteStage.deleted,
        reason: DeviceDeleteReason.confirmed,
        localCopyConfirmed: false,
      );
      expect(deviceDeleteStatusLabel(deleted, l10n: zh), zh.recordingDeviceDeleteDeletedConfirmed);
      expect(
        deviceDeleteStatusLabel(deletedUnconfirmed, l10n: zh),
        zh.recordingDeviceDeleteDeleted,
      );

      for (final confirmed in [false, true]) {
        final unknown = DeviceDeleteStatus(
          stage: DeviceDeleteStage.unknown,
          reason: DeviceDeleteReason.awaitingConfirmation,
          localCopyConfirmed: confirmed,
        );
        expect(
          deviceDeleteStatusLabel(unknown, l10n: zh),
          zh.recordingDeviceDeleteUnknown,
          reason: 'confirmed=$confirmed',
        );
        expect(
          deviceDeleteStatusLabel(unknown, l10n: en),
          en.recordingDeviceDeleteUnknown,
        );
      }
    });

    test('the default locale parameter follows AppL10n.current', () {
      const status = DeviceDeleteStatus(
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.localIncomplete,
        localCopyConfirmed: false,
      );
      expect(deviceDeleteStatusLabel(status), zh.recordingDeviceDeleteKeptLocalIncomplete);
      AppL10n.apply(const Locale('en'));
      expect(deviceDeleteStatusLabel(status), en.recordingDeviceDeleteKeptLocalIncomplete);
    });
  });

  test('showsDeviceDownload stays locale independent', () {
    expect(showsDeviceDownload(_view()), isTrue);
    expect(showsDeviceDownload(_view(live: true)), isFalse);
    expect(showsDeviceDownload(_view(), unknown: true), isFalse);
  });
}
