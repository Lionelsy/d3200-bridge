// R11: the shared take-state derivation every page consumes.
//
// The controller owns the facts; this helper is the single place that decides
// which copy a row/bar/detail shows. Keeping it locked down here is what stops
// the activity bar, the detail page and the file rows from drifting apart.

import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/ui/recording_presentation.dart';
import 'package:flutter_test/flutter_test.dart';

RecordingViewData _view({
  bool live = false,
  bool paused = false,
  bool finalizing = false,
  bool audioLocked = false,
  String? path,
}) => RecordingViewData(
  reference: const RecordingReference(fileId: 1783917051, path: '/tmp/a.wav'),
  title: '录音',
  text: '',
  path: path,
  live: live,
  paused: paused,
  finalizing: finalizing,
  audioLocked: audioLocked,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RecordingViewData.takeState', () {
    test('priority is live > paused > finalizing > none', () {
      expect(_view(live: true).takeState, RecordingTakeState.live);
      expect(
        _view(live: true, paused: true, finalizing: true).takeState,
        RecordingTakeState.live,
        reason: 'a live take wins even if another flag was left behind',
      );
      expect(
        _view(paused: true, finalizing: true).takeState,
        RecordingTakeState.paused,
      );
      expect(_view(finalizing: true).takeState, RecordingTakeState.finalizing);
      expect(_view().takeState, RecordingTakeState.none);
    });
  });

  group('recordingTakeState', () {
    test('a null view only renders the controller-owned unknown', () {
      expect(recordingTakeState(null), RecordingTakeState.none);
      expect(
        recordingTakeState(null, unknown: true),
        RecordingTakeState.unknown,
      );
    });

    test('unknown outranks finalizing but never hides live/paused', () {
      expect(
        recordingTakeState(_view(), unknown: true),
        RecordingTakeState.unknown,
      );
      expect(
        recordingTakeState(_view(finalizing: true), unknown: true),
        RecordingTakeState.unknown,
      );
      expect(
        recordingTakeState(_view(live: true), unknown: true),
        RecordingTakeState.live,
      );
      expect(
        recordingTakeState(_view(paused: true), unknown: true),
        RecordingTakeState.paused,
      );
      expect(
        recordingTakeState(_view(audioLocked: true), unknown: false),
        RecordingTakeState.none,
        reason: 'a legacy audio lock is not a take state of its own',
      );
    });
  });

  group('labels', () {
    test('every state has one short label', () {
      expect(recordingTakeLabel(RecordingTakeState.live), '录音中');
      expect(recordingTakeLabel(RecordingTakeState.paused), '已暂停');
      expect(recordingTakeLabel(RecordingTakeState.unknown), '录音状态待确认');
      expect(recordingTakeLabel(RecordingTakeState.finalizing), '正在保存');
      expect(recordingTakeLabel(RecordingTakeState.none), '');
    });

    test('detail header falls back to the transcript title', () {
      expect(recordingDetailHeaderLabel(RecordingTakeState.none), '文字稿');
      for (final state in RecordingTakeState.values) {
        if (state == RecordingTakeState.none) continue;
        expect(recordingDetailHeaderLabel(state), recordingTakeLabel(state));
      }
    });

    test('bottom controls keep the noun while saving', () {
      expect(recordingControlsLabel(RecordingTakeState.finalizing), '正在保存录音');
      expect(recordingControlsLabel(RecordingTakeState.live), '录音中');
      expect(recordingControlsLabel(RecordingTakeState.paused), '已暂停');
      expect(recordingControlsLabel(RecordingTakeState.unknown), '录音状态待确认');
      expect(recordingControlsLabel(RecordingTakeState.none), '');
    });

    test('activity bar labels stay tappable in every state', () {
      expect(activeRecordingBarLabel(RecordingTakeState.live), '录音中 · 打开');
      expect(activeRecordingBarLabel(RecordingTakeState.paused), '录音已暂停 · 打开');
      expect(
        activeRecordingBarLabel(RecordingTakeState.unknown),
        '录音状态待确认 · 打开',
      );
      expect(
        activeRecordingBarLabel(RecordingTakeState.finalizing),
        '正在保存 · 打开',
      );
      expect(activeRecordingBarLabel(RecordingTakeState.none), '打开录音');
    });
  });

  group('shouldShowActiveRecordingBar', () {
    test('hidden without a view and shown for every actionable take', () {
      expect(shouldShowActiveRecordingBar(null), isFalse);
      expect(shouldShowActiveRecordingBar(_view()), isFalse);
      for (final view in [
        _view(live: true),
        _view(paused: true),
        _view(finalizing: true),
      ]) {
        expect(shouldShowActiveRecordingBar(view), isTrue);
      }
    });

    test('a legacy audioLocked view keeps the bar', () {
      expect(
        shouldShowActiveRecordingBar(_view(audioLocked: true)),
        isTrue,
        reason: 'the saving state must not disappear with the old live flag',
      );
    });

    test('an unknown device take shows the bar without a view', () {
      expect(shouldShowActiveRecordingBar(_view(), unknown: true), isTrue);
      expect(shouldShowActiveRecordingBar(null, unknown: true), isFalse);
    });
  });

  group('recordingRowStatus', () {
    test('live/paused/finalizing/unknown win over the transcript hint', () {
      expect(recordingRowStatus(_view(live: true), hasTranscript: true), '录音中');
      expect(
        recordingRowStatus(_view(paused: true), hasTranscript: true),
        '已暂停',
      );
      expect(
        recordingRowStatus(_view(finalizing: true), hasTranscript: true),
        '正在保存',
      );
      expect(
        recordingRowStatus(_view(), hasTranscript: true, unknown: true),
        '录音状态待确认',
      );
    });

    test('an encrypted raw row warns before the transcript hint', () {
      expect(
        recordingRowStatus(_view(), hasTranscript: true, encryptedRaw: true),
        '加密未解密，不可播放',
      );
      expect(
        recordingRowStatus(_view(), hasTranscript: false, encryptedRaw: true),
        '加密未解密，不可播放',
        reason: 'the warning must not depend on there being a transcript',
      );
      // A take that is still running stays dominant: a live/paused/finalizing/
      // unknown row must not look like a finished encrypted artifact.
      expect(
        recordingRowStatus(
          _view(live: true),
          hasTranscript: true,
          encryptedRaw: true,
        ),
        '录音中',
      );
      expect(
        recordingRowStatus(
          _view(paused: true),
          hasTranscript: true,
          encryptedRaw: true,
        ),
        '已暂停',
      );
      expect(
        recordingRowStatus(
          _view(finalizing: true),
          hasTranscript: true,
          encryptedRaw: true,
        ),
        '正在保存',
      );
      expect(
        recordingRowStatus(
          _view(),
          hasTranscript: true,
          unknown: true,
          encryptedRaw: true,
        ),
        '录音状态待确认',
      );
    });

    test('a transcript-only row reads 有文字稿 and silence stays null', () {
      expect(recordingRowStatus(_view(), hasTranscript: true), '有文字稿');
      expect(recordingRowStatus(_view(), hasTranscript: false), isNull);
      expect(recordingRowStatus(null, hasTranscript: false), isNull);
      expect(
        recordingRowStatus(_view(audioLocked: true), hasTranscript: false),
        isNull,
        reason: 'audioLocked is handled by the row fallback, not the helper',
      );
    });
  });

  group('showsDeviceDownload', () {
    test('only an idle local-path-less view is downloadable', () {
      expect(showsDeviceDownload(_view()), isTrue);
      expect(showsDeviceDownload(_view(path: '/tmp/a.wav')), isFalse);
      for (final view in [
        _view(live: true),
        _view(paused: true),
        _view(finalizing: true),
        _view(audioLocked: true),
      ]) {
        expect(showsDeviceDownload(view), isFalse);
      }
      expect(
        showsDeviceDownload(_view(), unknown: true),
        isFalse,
        reason: 'the device still owns the unknown take',
      );
    });
  });

  group('emptyRecordingHint', () {
    test('live and paused only promise the transcript', () {
      expect(emptyRecordingHint(_view(live: true)), '本段录音还没有文字稿');
      expect(emptyRecordingHint(_view(paused: true)), '本段录音还没有文字稿');
    });

    test('finalizing and unknown explain the wait', () {
      expect(emptyRecordingHint(_view(finalizing: true)), '录音保存后即可播放');
      expect(emptyRecordingHint(_view(), unknown: true), '录音状态确认后即可播放');
    });

    test('the download sentence appears only with a rendered download', () {
      expect(emptyRecordingHint(_view()), '下载录音后即可播放');
      expect(
        emptyRecordingHint(_view(), hasDeviceDownload: false),
        '这段录音没有文字稿',
      );
      expect(
        emptyRecordingHint(_view(audioLocked: true)),
        '这段录音没有文字稿',
        reason: 'no download button is rendered under an audio lock',
      );
      expect(emptyRecordingHint(_view(path: '/tmp/a.wav')), '这段录音没有文字稿');
    });
  });

  group('deviceDeleteStatusLabel (A6)', () {
    String label(
      DeviceDeleteStage stage,
      DeviceDeleteReason reason, {
      required bool localCopyConfirmed,
    }) => deviceDeleteStatusLabel(
      DeviceDeleteStatus(
        stage: stage,
        reason: reason,
        localCopyConfirmed: localCopyConfirmed,
      ),
    );

    test('the three detail states use one copy each', () {
      expect(
        label(
          DeviceDeleteStage.pending,
          DeviceDeleteReason.manifestPending,
          localCopyConfirmed: true,
        ),
        '本地实时副本已收全 · 设备文件待删除',
      );
      expect(
        label(
          DeviceDeleteStage.deleted,
          DeviceDeleteReason.confirmed,
          localCopyConfirmed: true,
        ),
        '本地副本已确认 · 设备文件已删除',
      );
      expect(
        label(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
        ),
        '本地副本未确认 · 设备录音已保留',
      );
    });

    test('the confirmed prefix comes only from the policy verdict', () {
      expect(
        label(
          DeviceDeleteStage.pending,
          DeviceDeleteReason.manifestPending,
          localCopyConfirmed: false,
        ),
        '设备文件待删除',
        reason: 'an unproven local copy must not claim 已确认',
      );
      expect(
        label(
          DeviceDeleteStage.deleted,
          DeviceDeleteReason.confirmed,
          localCopyConfirmed: false,
        ),
        '设备文件已删除',
      );
      expect(
        label(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
        ),
        startsWith('本地副本未确认'),
      );
      expect(
        label(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.manifestMismatch,
          localCopyConfirmed: true,
        ),
        startsWith('本地副本已确认'),
        reason: 'a manifest mismatch is not an incomplete local copy',
      );
    });

    test('an unproven delete never reads as deleted or kept', () {
      final copy = label(
        DeviceDeleteStage.unknown,
        DeviceDeleteReason.awaitingConfirmation,
        localCopyConfirmed: true,
      );
      expect(copy, '删除状态未知 · 设备录音可能仍在');
      expect(copy, isNot(contains('已删除')));
      expect(copy, isNot(contains('已保留')));
    });

    test('every stage/reason pair is non-empty and path-free', () {
      for (final stage in DeviceDeleteStage.values) {
        for (final reason in DeviceDeleteReason.values) {
          for (final local in const [true, false]) {
            final copy = label(stage, reason, localCopyConfirmed: local);
            expect(
              copy.trim(),
              isNotEmpty,
              reason: '$stage/$reason/$local must have copy',
            );
            for (final forbidden in const [
              '/',
              r'\',
              '.opus',
              '.wav',
              'Library',
              'AnkerRecorder',
              'home',
              'fileId',
              'deviceId',
              ':',
            ]) {
              expect(
                copy,
                isNot(contains(forbidden)),
                reason:
                    '$stage/$reason/$local must not leak $forbidden '
                    '(the status model has no paths or ids)',
              );
            }
          }
        }
      }
    });
  });
}
