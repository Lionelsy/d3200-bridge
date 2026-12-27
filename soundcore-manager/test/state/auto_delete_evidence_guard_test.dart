// Gate (v1.8.0 W1): every automatic `1A/10` rests on one verified device
// manifest and is re-verified at the wire.
//
// Two independent timing problems could make the App delete a device file it
// has no complete copy of:
//
//  F01  The post-take flush read the manifest from the UI inventory (`files`,
//       which a generation-less `1A/0E` page can rewrite at any time). A page
//       that *claims* the local length is not evidence: it carries no request
//       time, recorder or link, and the device may still hold a longer file.
//       Only a complete, non-suspect inventory generation that started after
//       the candidate's `done`, on the current recorder and link, is evidence.
//       Missing evidence holds the candidate and asks for a fresh inventory;
//       a confirmation that lists different bytes revokes the intent.
//  F02  Between the Opus probe and the wire the local `.opus` is only awaited
//       for (ACK quiet window, then the serial arbiter queue), and the guard
//       evaluated at the wire only compared the candidate object — while the
//       pre-start drain's guard exempted a real take as well. The verified
//       file is fingerprinted right after the probe; the setting, the link,
//       the recorder, the take state, the manifest and that fingerprint are
//       re-checked in the arbiter's synchronous guard.
//
// Everything here is offline and deterministic. A fake BLE link holds the
// device-side truth (`deviceFiles`) and answers inventory requests from it;
// the only way a `1A/10` can stay *queued* is a held inventory write, which
// keeps the real `WireArbiter` busy. No device, socket, real port or private
// path is involved: exports and settings live under a per-file temp root.
//
// Every rejection case asserts the delete write count directly.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

/// Bytes of one Opus frame, as the device reports them.
const int _frameBytes = 160;

/// List units the device reports per frame (20 units = one 160 B frame).
const int _units = OfflineFileEntry.listUnitsPerFrame;

/// Ways the Mac-local `.opus` can stop being the file that was verified.
final List<({String name, void Function(File file) apply})>
_localCopyMutations = [
  (name: 'is deleted', apply: (file) => file.deleteSync()),
  (
    name: 'is moved away',
    apply: (file) => file.renameSync('${file.path}.moved'),
  ),
  (
    name: 'is truncated',
    apply: (file) =>
        file.writeAsBytesSync(List<int>.filled(_frameBytes, 0x11), flush: true),
  ),
  (
    name: 'is replaced by different content of the same length',
    apply: (file) => file.writeAsBytesSync(
      List<int>.filled(3 * _frameBytes, 0x22),
      flush: true,
    ),
  ),
];

/// Explicit per-file root for exports and settings fallbacks.
late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('w1_delete_guard_');
    settingsDir = await Directory.systemTemp.createTemp(
      'w1_delete_guard_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  tearDown(() {
    for (final id in _usedFileIds) {
      for (final suffix in const ['.opus', '.opus.moved', '.wav']) {
        try {
          final file = File(p.join(_testRoot.exportsDir.path, '$id$suffix'));
          if (file.existsSync()) file.deleteSync();
        } catch (_) {}
      }
    }
    _usedFileIds.clear();
  });

  // ── F01: the UI inventory is not delete evidence ───────────────────────

  group('F01 · the UI inventory is not delete evidence', () {
    test(
      'a generation-less 1A/0E page claiming the local size never authorizes '
      '1A/10 while the device holds a longer file',
      () async {
        final ble = _GuardBle();
        final c = _controller(
          ble,
          flushDelay: const Duration(milliseconds: 300),
        );
        final id = _newFileId();
        await _seedCandidate(c, ble, id, manifestKnown: false);

        // The device finalised 4 frames; the Mac-local mirror holds 3. A
        // stale single page (no request generation) claims the local length.
        ble.deviceFiles[id] = 4 * _units;
        ble.emitLegacyListPage({id: 3 * _units});
        await _until(
          () => c.files.any((entry) => entry.fileId == id),
          reason: 'the generation-less page is displayed',
        );
        expect(
          _listedBytes(c, id),
          3 * _frameBytes,
          reason: 'the UI row claims a byte-exact manifest',
        );

        final listsBefore = ble.listRequestCount;
        await _expectResolvedWithoutWrite(c, ble, id);
        await _expectKept(c, id, reason: 'the device file is kept');

        expect(
          ble.listRequestCount,
          greaterThan(listsBefore),
          reason:
              'the flush asked the device for a fresh inventory instead '
              'of trusting the page',
        );
        expect(
          ble.deviceFiles.containsKey(id),
          isTrue,
          reason: 'the 4-frame original stays on the device',
        );
      },
    );

    test(
      '… with a persisted take journal: a finalized identity does not turn a '
      'generation-less page into evidence',
      () async {
        final store = await _newStore();
        final ble = _GuardBle();
        final c = _controller(
          ble,
          store: store,
          flushDelay: const Duration(milliseconds: 300),
        );
        final id = _newFileId();
        final token = await _beginStreamTake(c, ble, id);
        ble.deviceFiles[id] = 3 * _units;
        await _finishStreamTake(c, ble);
        await store.flush();
        expect(store.identityForToken(token)?.phase, TakePhase.finalized);
        await _until(
          () => c.pendingDeviceDeleteCount == 1,
          reason: 'the take produced a pending delete candidate',
        );
        await _awaitInventoryQuiet(c, ble);

        // The device really finalised 4 frames. A stale single page claims
        // the local length of 3.
        ble.deviceFiles[id] = 4 * _units;
        ble.emitLegacyListPage({id: 3 * _units});
        await _until(
          () => _listedBytes(c, id) == 3 * _frameBytes,
          reason: 'the generation-less page is displayed',
        );

        final listsBefore = ble.listRequestCount;
        await _expectResolvedWithoutWrite(c, ble, id);
        await _expectKept(c, id, reason: 'the device file is kept');

        expect(ble.listRequestCount, greaterThan(listsBefore));
        expect(ble.deviceFiles.containsKey(id), isTrue);
        expect(store.identityForToken(token)?.phase, TakePhase.finalized);
      },
    );

    test('an inventory collected before `done` is stale: the flush holds, asks '
        'for a fresh one and deletes only once it agrees', () async {
      final ble = _GuardBle();
      final c = _controller(ble, flushDelay: const Duration(milliseconds: 400));
      final id = _newFileId();
      // The status-0 inventory is requested when the device confirms the
      // stop, i.e. before `done`. Its page names the live transport, so the
      // generation itself is complete and trustworthy — it only predates
      // the candidate — and it lists the byte-exact row.
      await _seedCandidate(
        c,
        ble,
        id,
        manifestKnown: true,
        nameLiveTransport: true,
      );
      expect(_listedBytes(c, id), 3 * _frameBytes);
      expect(
        c.debugLastFreshInventory,
        isNotNull,
        reason: 'the pre-`done` inventory is a trustworthy generation',
      );

      // The device finalised a longer file after that page was taken, and
      // no further inventory completes.
      ble.deviceFiles[id] = 4 * _units;
      ble.listAnswersRemaining = 0;
      final listsBefore = ble.listRequestCount;
      await _until(
        () => ble.listRequestCount > listsBefore,
        reason: 'a held candidate asks the device for a fresh inventory',
      );
      await Future<void>.delayed(const Duration(milliseconds: 900));

      expect(
        ble.deleteCount(id),
        0,
        reason: 'the pre-`done` row is not evidence of the current file',
      );
      expect(c.pendingDeviceDeleteIds, [
        id,
      ], reason: 'missing evidence holds; it never drops or deletes');
      expect(
        _listedBytes(c, id),
        3 * _frameBytes,
        reason: 'the UI row is still displayed untouched',
      );

      // The device answers again, byte-exact: only that generation may
      // authorise the delete.
      ble.deviceFiles[id] = 3 * _units;
      ble.listAnswersRemaining = 99;
      await _awaitInventoryQuiet(c, ble);
      await c.retryPendingDeviceDeletes();
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 5),
        reason: 'a fresh inventory that agrees lets exactly one delete run',
      );
      expect(ble.deleteCount(id), 1);
    });

    test(
      'a partial inventory that lists a byte-exact row never authorizes 1A/10',
      () async {
        final ble = _GuardBle();
        final c = _controller(
          ble,
          flushDelay: const Duration(milliseconds: 400),
          listPageTimeout: const Duration(milliseconds: 120),
        );
        final id = _newFileId();
        await _seedCandidate(c, ble, id, manifestKnown: true);
        // Eleven more files make the inventory two pages.
        _addFillerFiles(ble, 11);
        ble.partialLists = true;

        // A publishing refresh publishes its first page (the byte-exact row
        // included) and then never completes.
        c.refreshDeviceFiles().ignore();
        await _until(
          () => _listedBytes(c, id) == 3 * _frameBytes,
          reason: 'the partial page is merged into the UI inventory',
        );
        final listsAfterRefresh = ble.listRequestCount;
        await Future<void>.delayed(const Duration(milliseconds: 1500));

        expect(
          ble.deleteCount(id),
          0,
          reason: 'rows of an incomplete generation are not a manifest',
        );
        expect(c.pendingDeviceDeleteIds, [id]);
        expect(
          c.debugLastFreshInventory,
          isNull,
          reason: 'no complete generation ever became delete evidence',
        );
        expect(
          ble.listRequestCount,
          greaterThan(listsAfterRefresh),
          reason: 'the flush keeps asking for a complete inventory',
        );
      },
    );

    test('a page-fit-rejected (suspect) inventory that lists a byte-exact row '
        'never authorizes 1A/10', () async {
      final ble = _GuardBle()
        ..listPageDelay = const Duration(milliseconds: 200);
      final c = _controller(ble, flushDelay: const Duration(milliseconds: 400));
      c.activeDevice = _device('A');
      final id = _newFileId();
      await _seedCandidate(c, ble, id, manifestKnown: true);

      // The page is requested for recorder A but lands after the current
      // recorder changed: its rows are kept for display, the generation is
      // marked suspect and never becomes delete evidence.
      c.refreshDeviceFiles().ignore();
      c.activeDevice = _device('B');
      await _until(() => c.deviceFilesLoading, reason: 'the refresh started');
      await _until(
        () => !c.deviceFilesLoading,
        reason: 'its page landed while another recorder was current',
      );
      c.activeDevice = _device('A');
      expect(
        _listedBytes(c, id),
        3 * _frameBytes,
        reason: 'the suspect page is merged into the UI inventory',
      );
      expect(
        c.debugLastFreshInventory,
        isNull,
        reason: 'a page that changed recorder mid-flight is not evidence',
      );

      ble.listAnswersRemaining = 0;
      await Future<void>.delayed(const Duration(milliseconds: 900));

      expect(
        ble.deleteCount(id),
        0,
        reason: 'a suspect generation is not a manifest',
      );
      expect(c.pendingDeviceDeleteIds, [id]);
      expect(c.debugLastFreshInventory, isNull);
    });

    test(
      'evidence from a previous link never authorizes 1A/10 after a reconnect',
      () async {
        final ble = _GuardBle();
        final c = _controller(ble, flushDelay: const Duration(seconds: 1));
        final id = _newFileId();
        await _seedCandidate(c, ble, id, manifestKnown: false);

        // A trustworthy post-`done` inventory on this link.
        ble.deviceFiles[id] = 3 * _units;
        await c.listFiles();
        await _until(
          () => c.debugLastFreshInventory != null,
          reason: 'the post-`done` inventory completed',
        );
        final evidenceBefore = c.debugLastFreshInventory!.startedAtElapsed;

        // The link drops and comes back before the flush ran: a new
        // connection epoch, and no inventory completes on the new link.
        ble.emitConnection(false);
        await _until(() => !c.connected, reason: 'disconnected');
        ble.listAnswersRemaining = 0;
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'reconnected');
        // A stale UI row still claims the byte-exact manifest.
        c.files = [_entry(id, frames: 3)];
        await c.retryPendingDeviceDeletes();
        await Future<void>.delayed(const Duration(milliseconds: 1200));

        expect(
          ble.deleteCount(id),
          0,
          reason: 'evidence from the previous link says nothing about this one',
        );
        expect(c.pendingDeviceDeleteIds, [id]);

        // The same link answers: the file is proven again and deleted once.
        ble.listAnswersRemaining = 99;
        await _awaitInventoryQuiet(c, ble);
        await c.retryPendingDeviceDeletes();
        await _until(
          () => c.pendingDeviceDeleteCount == 0,
          timeout: const Duration(seconds: 5),
          reason: 'an inventory on the new link authorises the delete',
        );
        expect(ble.deleteCount(id), 1);
        expect(
          c.debugLastFreshInventory!.startedAtElapsed,
          greaterThan(evidenceBefore),
          reason: 'the authorising generation is newer than the old link',
        );
      },
    );

    test('an inventory answered for another recorder never authorizes 1A/10 on '
        'this one', () async {
      final ble = _GuardBle();
      final c = _controller(ble, flushDelay: const Duration(seconds: 1));
      c.activeDevice = _device('A');
      final id = _newFileId();
      await _seedCandidate(c, ble, id, manifestKnown: false);

      // The post-`done` inventory is issued while recorder B is current.
      ble.deviceFiles[id] = 3 * _units;
      c.activeDevice = _device('B');
      await c.listFiles();
      await _until(
        () => c.debugLastFreshInventory != null,
        reason: 'the inventory completed',
      );
      c.activeDevice = _device('A');
      expect(_listedBytes(c, id), 3 * _frameBytes);

      ble.listAnswersRemaining = 0;
      await c.retryPendingDeviceDeletes();
      await Future<void>.delayed(const Duration(milliseconds: 1200));

      expect(
        ble.deleteCount(id),
        0,
        reason:
            'file ids are per recorder: another recorder\'s page is not '
            'a manifest for this candidate',
      );
      expect(c.pendingDeviceDeleteIds, [id]);

      ble.listAnswersRemaining = 9;
      await _awaitInventoryQuiet(c, ble);
      await c.retryPendingDeviceDeletes();
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 5),
        reason: 'this recorder\'s own inventory authorises the delete',
      );
      expect(ble.deleteCount(id), 1);
    });

    test('a recheck on a new link does not trust a stale UI row', () async {
      final store = await _newStore();
      final ble = _GuardBle();
      var verdict = OpusSampleVerdict.undecodable;
      final c = _controller(ble, store: store, opusProbe: (_) async => verdict);
      final id = _newFileId();
      final token = await _beginStreamTake(c, ble, id);
      ble.deviceFiles[id] = 3 * _units;
      await _finishStreamTake(c, ble);
      // The first pass has the verified manifest, but the probe fails.
      await _until(
        () =>
            c.deviceDeleteStatusForFileId(id)?.reason ==
            DeviceDeleteReason.localIncomplete,
        timeout: const Duration(seconds: 4),
        reason: 'kept for the failed probe',
      );
      await store.flush();
      expect(store.identityForToken(token)?.phase, TakePhase.finalized);

      // A new link whose inventory never completes, and a stale UI row.
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'disconnected');
      ble.listAnswersRemaining = 0;
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'reconnected');
      c.files = [_entry(id, frames: 3)];
      verdict = OpusSampleVerdict.ok;

      final result = await c.recheckAndDeleteDeviceCopy(id);

      expect(
        result.outcome,
        DeviceDeleteRecheckOutcome.unavailable,
        reason: 'without evidence from this link there is nothing to recheck',
      );
      expect(ble.deleteCount(id), 0);
      expect(ble.deviceFiles.containsKey(id), isTrue);
    });
  });

  group('F01 · a written delete is settled by the confirmation manifest', () {
    test('a confirmation that lists different bytes revokes the intent instead '
        'of retrying the write', () async {
      final ble = _GuardBle()..removeFileOnDelete = false;
      final gate = _holdConfirmation(ble);
      final c = _controller(ble);
      final id = _newFileId();
      await _seedCandidate(c, ble, id, manifestKnown: true);
      await _until(
        () => ble.deleteCount(id) == 1,
        reason: 'the verified file is deleted exactly once',
      );

      // While the confirmation inventory is in flight the device is no
      // longer holding the verified file: it kept its original and now
      // reports 4 frames.
      await _releaseConfirmationWith(ble, gate, id, frames: 4);
      await _expectKept(c, id, reason: 'the contradicted intent is revoked');
      // A retry would follow within one retry step (20 ms here).
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(
        ble.deleteCount(id),
        1,
        reason:
            'the first write answered a verified manifest; a contradicted '
            'confirmation must never be answered with a second write',
      );
      expect(
        c.deviceDeleteStatusForFileId(id)?.reason,
        DeviceDeleteReason.manifestMismatch,
      );
      expect(
        ble.deviceFiles.containsKey(id),
        isTrue,
        reason: 'the device original is never targeted again',
      );
    });

    test('… also when the pre-start drain wrote the delete', () async {
      final ble = _GuardBle()..removeFileOnDelete = false;
      final gate = _holdConfirmation(ble);
      final c = _controller(ble, preStartWait: const Duration(seconds: 3));
      final id = _newFileId();
      await _seedCandidate(c, ble, id, manifestKnown: false);
      await _burnHoldLadder();
      ble.deviceFiles[id] = 3 * _units;
      ble.writes.clear();

      final start = c.startRecord();
      await _until(
        () => ble.deleteCount(id) == 1,
        reason: 'the drain deleted the verified file exactly once',
      );
      await _releaseConfirmationWith(ble, gate, id, frames: 4);
      expect(await start, isTrue, reason: 'the new take still starts');
      await _expectKept(c, id, reason: 'the contradicted intent is revoked');

      expect(
        c.deviceDeleteStatusForFileId(id)?.reason,
        DeviceDeleteReason.manifestMismatch,
        reason:
            'the file listed after the write is not the verified one: the '
            'intent is revoked, never retried',
      );
      expect(c.pendingDeviceDeleteIds, isEmpty);
      expect(
        ble.deleteCount(id),
        1,
        reason: 'a contradicted confirmation must never be re-written',
      );
      expect(ble.deviceFiles.containsKey(id), isTrue);
    });

    test(
      'a confirmation that still lists the verified bytes stays a plain retry',
      () async {
        // Control for the rule above: only a *changed* file revokes the
        // intent. The very same file staying after the write is retried.
        final ble = _GuardBle()..removeFileOnDelete = false;
        final gate = _holdConfirmation(ble);
        final c = _controller(ble);
        final id = _newFileId();
        await _seedCandidate(c, ble, id, manifestKnown: true);
        await _until(
          () => ble.deleteCount(id) == 1,
          reason: 'the verified file is deleted once',
        );
        await _releaseConfirmationWith(ble, gate, id, frames: 3);
        await _until(
          () => ble.deleteCount(id) >= 2,
          timeout: const Duration(seconds: 3),
          reason: 'an unchanged file is written again on the retry',
        );

        // The two-step retry ladder is spent on the same, unchanged file.
        await _until(
          () => c.pendingWireWrites == 0,
          reason: 'the wire queue drained',
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          ble.deleteCount(id),
          greaterThanOrEqualTo(2),
          reason: 'the unchanged file was written again',
        );
        expect(
          c.deviceDeleteStatusForFileId(id)?.reason,
          DeviceDeleteReason.stillPresent,
        );
        expect(ble.deviceFiles.containsKey(id), isTrue);
      },
    );
  });

  group('F01 · positive controls', () {
    test(
      'a complete post-`done` inventory on the same recorder and link still '
      'authorises exactly one auto-delete, and a manual delete is unaffected',
      () async {
        final ble = _GuardBle();
        final c = _controller(ble);
        final id = _newFileId();
        final manual = _newFileId();
        await _seedCandidate(c, ble, id, manifestKnown: false);
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(
          ble.deleteCount(id),
          0,
          reason: 'without evidence the candidate is only held',
        );
        expect(c.pendingDeviceDeleteIds, [id]);

        // A complete inventory collected after `done`, on this recorder and
        // link, lists the byte-exact file.
        ble.deviceFiles
          ..[id] = 3 * _units
          ..[manual] = 5 * _units;
        await c.refreshDeviceFiles();
        await _until(
          () => c.pendingDeviceDeleteCount == 0,
          timeout: const Duration(seconds: 5),
          reason: 'the verified manifest authorises the delete',
        );

        expect(ble.deleteCount(id), 1, reason: 'exactly one auto-delete');
        expect(ble.deviceFiles.containsKey(id), isFalse);
        final status = c.deviceDeleteStatusForFileId(id)!;
        expect(status.stage, DeviceDeleteStage.deleted);
        expect(status.reason, DeviceDeleteReason.confirmed);
        expect(status.localCopyConfirmed, isTrue);

        // A manual delete never depended on auto-delete evidence.
        final outcome = await c.deleteDeviceFileConfirmed(manual);
        expect(outcome.deleted, isTrue);
        expect(ble.deleteCount(manual), 1);
        expect(ble.deleteFrames, hasLength(2));
      },
    );

    test('the pre-start drain deletes before 01 when a complete post-`done` '
        'inventory on the same recorder and link agrees', () async {
      final ble = _GuardBle();
      final c = _controller(ble);
      final id = _newFileId();
      await _seedCandidate(c, ble, id, manifestKnown: false);
      await _burnHoldLadder();
      ble.deviceFiles[id] = 3 * _units;
      ble.writes.clear();

      expect(await c.startRecord(), isTrue);

      expect(ble.deleteTargets, [id]);
      final deleteIndex = ble.writes.indexWhere(_isDelete);
      final startIndex = ble.writes.indexWhere(
        (frame) => _sameFrame(frame, DeviceCommands.startRecord()),
      );
      expect(deleteIndex, greaterThanOrEqualTo(0));
      expect(
        startIndex,
        greaterThan(deleteIndex),
        reason: 'the drain still writes its 1A/10 before 0x18/82 01',
      );
    });
  });

  // ── F02: the local copy is re-verified at the wire ─────────────────────

  group('F02 · the local copy is re-verified at the wire', () {
    test(
      'a local copy deleted while the probe was running never reaches the wire',
      () async {
        final ble = _GuardBle();
        final started = Completer<String>();
        final gate = Completer<void>();
        _releaseOnTeardown(gate);
        final c = _controller(
          ble,
          opusProbe: (path) async {
            if (!started.isCompleted) started.complete(path);
            await gate.future;
            return OpusSampleVerdict.ok;
          },
        );
        final id = _newFileId();
        await _seedCandidate(c, ble, id, manifestKnown: true);
        final path = await started.future.timeout(const Duration(seconds: 3));

        // The copy vanishes after the probe read it, before it answers `ok`.
        File(path).deleteSync();
        gate.complete();

        await _expectResolvedWithoutWrite(c, ble, id);
        await _expectKept(c, id, reason: 'with the device file kept');
        expect(
          c.deviceDeleteStatusForFileId(id)?.reason,
          DeviceDeleteReason.localIncomplete,
        );
        expect(ble.deviceFiles.containsKey(id), isTrue);
      },
    );

    for (final mutation in _localCopyMutations) {
      for (final drain in [false, true]) {
        final path = drain ? 'pre-start drain' : 'post-take flush';

        test('a local copy ${mutation.name} while 1A/10 is queued in the real '
            'WireArbiter never reaches the wire ($path)', () async {
          final ble = _GuardBle();
          final c = _controller(ble, flushDelay: _parkedFlushDelay(drain));
          final id = _newFileId();
          final parked = await _parkDelete(c, ble, id, drain: drain);

          mutation.apply(File(_testRoot.exportPath(id)));
          _release(parked);

          await _settled(c, parked, drain);
          await _expectResolvedWithoutWrite(
            c,
            ble,
            id,
            reason:
                'the file at the path is no longer the one that was '
                'verified',
          );
          await _expectKept(c, id, reason: 'with the device file kept');
          expect(
            c.deviceDeleteStatusForFileId(id)?.reason,
            DeviceDeleteReason.localIncomplete,
          );
          expect(ble.deviceFiles.containsKey(id), isTrue);
        });
      }
    }

    test('a local copy replaced during the ACK quiet window never reaches the wire', () async {
      final ble = _GuardBle();
      final take = await _seedBehindQuietWindow(ble);
      final c = take.controller;

      File(
        take.path,
      ).writeAsBytesSync(List<int>.filled(3 * _frameBytes, 0x22), flush: true);

      await _expectResolvedWithoutWrite(c, ble, take.id);
      await _expectKept(c, take.id, reason: 'with the device file kept');
      expect(
        c.deviceDeleteStatusForFileId(take.id)?.reason,
        DeviceDeleteReason.localIncomplete,
      );
      expect(ble.deviceFiles.containsKey(take.id), isTrue);
    });

    test(
      'a manifest that changes between the decision and the wire revokes the '
      'queued write',
      () async {
        final ble = _GuardBle();
        final take = await _seedBehindQuietWindow(ble);
        final c = take.controller;

        // A newer trustworthy inventory shows the device file is no longer
        // the verified one.
        ble.deviceFiles[take.id] = 4 * _units;
        await c.refreshDeviceFiles();

        await _expectResolvedWithoutWrite(c, ble, take.id);
        await _expectKept(c, take.id, reason: 'the intent is revoked');
        expect(
          c.deviceDeleteStatusForFileId(take.id)?.reason,
          DeviceDeleteReason.manifestMismatch,
        );
        expect(ble.deviceFiles.containsKey(take.id), isTrue);
      },
    );
  });

  group('F02 · setting, link and take state are re-verified at the wire', () {
    for (final drain in [false, true]) {
      final path = drain ? 'pre-start drain' : 'post-take flush';

      test('switching auto-delete off while 1A/10 is queued cancels the write '
          '($path)', () async {
        final ble = _GuardBle();
        final c = _controller(ble, flushDelay: _parkedFlushDelay(drain));
        final id = _newFileId();
        final parked = await _parkDelete(c, ble, id, drain: drain);

        c.setAutoDeleteDeviceRecordings(false);
        _release(parked);

        await _settled(c, parked, drain);
        expect(
          ble.deleteCount(id),
          0,
          reason: 'an opt-out cancels deletions that were queued, not sent',
        );
        expect(ble.deviceFiles.containsKey(id), isTrue);
      });

      test('a link drop and return while 1A/10 is queued cancels the write '
          '($path)', () async {
        final ble = _GuardBle();
        final c = _controller(ble, flushDelay: _parkedFlushDelay(drain));
        final id = _newFileId();
        final parked = await _parkDelete(c, ble, id, drain: drain);

        // No inventory completes on the returning link.
        ble.listAnswersRemaining = 0;
        ble.emitConnection(false);
        await _until(() => !c.connected, reason: 'disconnected');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'reconnected');
        _release(parked);

        await _settled(c, parked, drain);
        expect(
          ble.deleteCount(id),
          0,
          reason: 'a delete queued on a link must not leave on its successor',
        );
        expect(ble.deviceFiles.containsKey(id), isTrue);
      });

      test('a device take that starts while 1A/10 is queued cancels the write '
          '($path)', () async {
        final ble = _GuardBle();
        final c = _controller(ble, flushDelay: _parkedFlushDelay(drain));
        final id = _newFileId();
        final parked = await _parkDelete(c, ble, id, drain: drain);

        // The user presses the device key: the device starts a take of its
        // own, possibly into the same file.
        ble.emitStatus(1);
        await _until(() => c.recording, reason: 'the device is recording');
        _release(parked);

        await _settled(c, parked, drain);
        expect(
          ble.deleteCount(id),
          0,
          reason: 'a live device take is never exempt, not even for the drain',
        );
        expect(ble.deviceFiles.containsKey(id), isTrue);
      });
    }

    test('a device take that is paused when the queued write reaches the wire '
        'cancels it (post-take flush)', () async {
      final ble = _GuardBle();
      final take = await _seedBehindQuietWindow(
        ble,
        pauseClaimSettle: const Duration(milliseconds: 100),
      );
      final c = take.controller;

      // A device-key take on another file starts and is paused: the device
      // still holds an open take.
      final other = _newFileId();
      ble.emitRecordStatus(other);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == other,
        reason: 'the device take is live',
      );
      ble.emitSlice(0);
      await _until(
        () => c.realtimeState.bytesReceived >= _frameBytes,
        reason: 'the device take delivered audio',
      );
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        reason: 'the device take is paused, not finished',
      );

      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(
        ble.deleteCount(take.id),
        0,
        reason: 'a paused device take may still grow a file',
      );
      expect(ble.deviceFiles.containsKey(take.id), isTrue);
    });
  });
}

// ── assertions / choreography ─────────────────────────────────────────────

/// Waits until the candidate for [id] is no longer pending, then asserts that
/// this happened without a single delete write.
Future<void> _expectResolvedWithoutWrite(
  RecorderController c,
  _GuardBle ble,
  int id, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  await _until(
    () => c.pendingDeviceDeleteCount == 0,
    timeout: timeout,
    reason: 'the intent for $id is resolved',
  );
  expect(ble.deleteCount(id), 0, reason: reason ?? 'no 1A/10 may be written');
}

/// Asserts the latest recorded decision for [id] keeps the device file.
Future<void> _expectKept(
  RecorderController c,
  int id, {
  required String reason,
}) async {
  await _until(
    () => c.deviceDeleteStatusForFileId(id)?.stage == DeviceDeleteStage.kept,
    timeout: const Duration(seconds: 3),
    reason: reason,
  );
}

// ── take seeding / helpers ────────────────────────────────────────────────

final List<int> _usedFileIds = [];
int _fileIdCounter = 0;

/// Fixed local clock. Every successfully written `0x18/82 01` mints
/// `_now().millisecondsSinceEpoch` (or the previous token + 1), so the take
/// token a synthetic live state must carry is derivable from the fake's
/// successful start count.
final DateTime _fixedNow = DateTime.now();

int _takeTokenFor(_GuardBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

/// A fileId well after "now" so the take-ownership timestamp gate passes.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 7000 + _fileIdCounter++;
  _usedFileIds.add(id);
  return id;
}

/// Extra device files, each 3 frames.
void _addFillerFiles(_GuardBle ble, int count) {
  for (var i = 0; i < count; i++) {
    ble.deviceFiles[_newFileId()] = 3 * _units;
  }
}

/// Completes [gate] at teardown so no await is left open.
void _releaseOnTeardown(Completer<void> gate) => addTearDown(() {
  if (!gate.isCompleted) gate.complete();
});

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

OfflineFileEntry _entry(int fileId, {required int frames}) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: frames * _units);

int? _listedBytes(RecorderController c, int fileId) {
  for (final entry in c.files) {
    if (entry.fileId == fileId) return entry.payloadBytes;
  }
  return null;
}

Future<TakeIdentityStore> _newStore() async {
  final dir = await Directory.systemTemp.createTemp(
    'w1_delete_guard_identity_',
  );
  final store = TakeIdentityStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  await store.load();
  addTearDown(() async {
    await store.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

RecorderController _controller(
  _GuardBle ble, {
  Duration flushDelay = const Duration(milliseconds: 20),
  Duration ackQuietWindow = const Duration(milliseconds: 10),
  Duration preStartWait = const Duration(milliseconds: 800),
  Duration listPageTimeout = const Duration(milliseconds: 300),
  Duration listRunTimeout = const Duration(milliseconds: 300),
  TakeIdentityStore? store,
  Future<OpusSampleVerdict> Function(String path)? opusProbe,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    takeIdentityStore: store,
    opusSampleProbe: opusProbe ?? _probeOk,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: flushDelay,
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 20),
      Duration(milliseconds: 20),
    ],
    deviceDeletePreStartWait: preStartWait,
    deviceDeleteAckQuietWindow: ackQuietWindow,
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: listPageTimeout,
    fileListRunTimeout: listRunTimeout,
    audioProfileSink: (_) async {},
    clock: () => _fixedNow,
  );
  // No device answers ECDH in these tests, and there is no real link.
  controller.encryptReady = true;
  controller.connected = true;
  // Keep the background auto-transfer away from the fake inventory; a
  // finalize-tail claim still runs its own claim-only pass.
  controller.autoRealtime = false;
  if (store != null) {
    controller.phase = AppPhase.ready;
    controller.activeDevice = _device('DEV-A');
  }
  addTearDown(controller.dispose);
  return controller;
}

Future<OpusSampleVerdict> _probeOk(String path) async => OpusSampleVerdict.ok;

/// App start (idle probe) + a 480 B local copy + a live realtime state,
/// published through the controller's documented test seam.
Future<({String path, int takeToken})> _beginCandidate(
  RecorderController c,
  _GuardBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  final takeToken = _takeTokenFor(ble);
  final path = _testRoot.exportPath(fileId);
  File(path).parent.createSync(recursive: true);
  File(path)
      .writeAsBytesSync(List<int>.filled(3 * _frameBytes, 0x11), flush: true);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: 3 * _frameBytes,
      takeToken: takeToken,
    ),
  );
  return (path: path, takeToken: takeToken);
}

/// Waits for the inventory a stop frame requests: issued, then settled. No
/// page of that generation can land after the caller continues.
///
/// With [nameLiveTransport] the page trailer names [fileId] as the current
/// transport, exactly as a device does while the take's file is still open.
/// The generation then fits the take and is trustworthy in every respect but
/// its age.
Future<void> _awaitStopInventory(
  RecorderController c,
  _GuardBle ble, {
  int? fileId,
  bool nameLiveTransport = false,
}) async {
  ble.trailerFileId = nameLiveTransport ? fileId : null;
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  await _awaitInventoryQuiet(c, ble);
  ble.trailerFileId = null;
}

/// Waits until every inventory the controller is going to request has been
/// requested and has settled.
///
/// A stop triggers more than one generation (a live-start inventory may still
/// be on its way, and the status-0 request waits behind it and a quiet
/// window). Counting requests cannot tell them apart, so "quiet" is the
/// condition: nothing loading and no new request for [_inventoryQuiet]. It is
/// far longer than the list quiet window plus a page delay, and far shorter
/// than any delete timer these fixtures rely on.
const Duration _inventoryQuiet = Duration(milliseconds: 150);

Future<void> _awaitInventoryQuiet(RecorderController c, _GuardBle ble) async {
  final start = DateTime.now();
  var seen = ble.listRequestCount;
  var quietSince = start;
  while (true) {
    final now = DateTime.now();
    if (now.difference(start) > const Duration(seconds: 6)) {
      fail('timed out waiting for the device inventory to settle');
    }
    final count = ble.listRequestCount;
    if (count != seen || c.deviceFilesLoading) {
      seen = count;
      quietSince = now;
    } else if (now.difference(quietSince) >= _inventoryQuiet) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// App start → live state → App stop → status 0 → inventory → `done`.
///
/// The candidate only exists when every auto-delete precondition holds. With
/// [manifestKnown] the device already lists the byte-exact file for the
/// status-0 inventory, which is requested at stop and therefore *predates*
/// `done`. [beforeDone] runs once that inventory has settled.
Future<({String path, int takeToken})> _seedCandidate(
  RecorderController c,
  _GuardBle ble,
  int fileId, {
  bool manifestKnown = true,
  bool nameLiveTransport = false,
  void Function()? beforeDone,
}) async {
  final take = await _beginCandidate(c, ble, fileId);
  await c.stopRecord();
  if (manifestKnown) ble.deviceFiles[fileId] = 3 * _units;
  await _awaitStopInventory(
    c,
    ble,
    fileId: fileId,
    nameLiveTransport: nameLiveTransport,
  );
  if (manifestKnown) {
    await _until(
      () => _listedBytes(c, fileId) == 3 * _frameBytes,
      reason: 'the status-0 inventory published the manifest entry',
    );
  } else {
    expect(
      c.files.any((entry) => entry.fileId == fileId),
      isFalse,
      reason: 'the pre-`done` inventory does not list the file',
    );
  }
  beforeDone?.call();
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: take.path,
      bytesReceived: 3 * _frameBytes,
      finalizeReason: 'done',
      takeToken: take.takeToken,
    ),
  );
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'the take produced a pending delete candidate',
  );
  return take;
}

/// A candidate whose delete has been decided and now waits for the ACK quiet
/// window — the wire is free, the write has not been queued yet.
Future<({RecorderController controller, int id, String path})>
_seedBehindQuietWindow(
  _GuardBle ble, {
  Duration pauseClaimSettle = const Duration(seconds: 2),
}) async {
  var probes = 0;
  final c = _controller(
    ble,
    ackQuietWindow: const Duration(milliseconds: 800),
    opusProbe: (_) async {
      probes++;
      return OpusSampleVerdict.ok;
    },
  )..pauseClaimSettle = pauseClaimSettle;
  final id = _newFileId();
  // The device ACKed an earlier delete on this link, so the next `1A/10`
  // must wait out the ACK quiet window first.
  final take = await _seedCandidate(
    c,
    ble,
    id,
    manifestKnown: true,
    beforeDone: () => ble.emitDeleteAck(success: true),
  );
  await _until(
    () => probes == 1,
    reason: 'the decision passed; the write now waits for its quiet window',
  );
  return (controller: c, id: id, path: take.path);
}

/// App start + 1A06 + three synthetic slices through the real
/// `RealtimeBleStream`, so a persisted take journal records the identity.
Future<int> _beginStreamTake(
  RecorderController c,
  _GuardBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime stream for $fileId',
  );
  for (final seq in const [0, 1, 2]) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == 3 * _frameBytes,
    reason: 'three slices were mirrored',
  );
  final file = File(_testRoot.exportPath(fileId));
  await _until(
    () => file.existsSync() && file.lengthSync() == 3 * _frameBytes,
    reason: 'the local copy holds the mirrored bytes',
  );
  return c.realtimeState.takeToken!;
}

/// App stop → status 0 → inventory → 1A0A `done` for [_beginStreamTake].
Future<void> _finishStreamTake(RecorderController c, _GuardBle ble) async {
  await c.stopRecord();
  await _awaitStopInventory(c, ble);
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
}

/// No manifest exists, so the post-take flush spends its whole hold ladder;
/// only the pre-start drain can still discover the file.
Future<void> _burnHoldLadder() =>
    Future<void>.delayed(const Duration(milliseconds: 250));

/// Arms the fake to hold the first inventory page requested after a delete
/// write: the confirmation stays in flight until the gate is released.
Completer<void> _holdConfirmation(_GuardBle ble) {
  final gate = Completer<void>();
  ble.pageGateOnDelete = gate;
  _releaseOnTeardown(gate);
  return gate;
}

/// Waits until the delete's confirmation page is held, makes the device
/// answer it with [frames], and lets it land.
Future<void> _releaseConfirmationWith(
  _GuardBle ble,
  Completer<void> gate,
  int id, {
  required int frames,
}) async {
  await _until(
    () => ble.heldPages >= 1,
    reason: 'the confirmation inventory was requested and is held',
  );
  ble.deviceFiles[id] = frames * _units;
  gate.complete();
}

/// Flush delay for a parked-delete fixture. The post-take flush must not run
/// before the post-`done` inventory that supplies its manifest has been
/// requested (and whose later page keeps the arbiter busy); the drain path
/// instead needs the short ladder to be spent before the start.
Duration _parkedFlushDelay(bool drain) => drain
    ? const Duration(milliseconds: 20)
    : const Duration(milliseconds: 300);

/// Parks the candidate's `1A/10` in the real `WireArbiter`, for either
/// automatic path, and seeds the take when [drain] selects the pre-start one.
///
/// The device inventory is made two pages. The fake delivers every page but
/// keeps the platform write of a later page open, so the arbiter is busy
/// while the delete is queued behind it — the only window in which a *queued*
/// delete can be observed before it reaches the platform write.
Future<({Completer<void> gate, Future<bool>? start})> _parkDelete(
  RecorderController c,
  _GuardBle ble,
  int id, {
  required bool drain,
}) async {
  final gate = Completer<void>();
  _releaseOnTeardown(gate);
  final Future<bool>? start;
  if (drain) {
    await _seedCandidate(
      c,
      ble,
      id,
      manifestKnown: false,
      beforeDone: () => _addFillerFiles(ble, 11),
    );
    // The post-take flush cannot delete without a manifest; the drain's own
    // pre-start inventory is the generation that supplies it.
    await _burnHoldLadder();
    await _awaitInventoryQuiet(c, ble);
    ble.deviceFiles[id] = 3 * _units;
    ble.writes.clear();
    ble.listWriteGate = gate;
    start = c.startRecord();
  } else {
    await _seedCandidate(
      c,
      ble,
      id,
      manifestKnown: true,
      beforeDone: () => _addFillerFiles(ble, 11),
    );
    // A plain post-`done` inventory is the generation that supplies the
    // manifest (the status-0 one predates `done`).
    ble.listWriteGate = gate;
    c.refreshDeviceFiles().ignore();
    start = null;
  }
  await _until(
    () => c.pendingWireWrites >= 2 || ble.deleteCount(id) > 0,
    reason: 'the 1A/10 is queued behind the held inventory write',
  );
  expect(
    ble.deleteCount(id),
    0,
    reason: 'the delete must still be queued, not already written',
  );
  expect(ble.heldListWrites, greaterThanOrEqualTo(1));
  return (gate: gate, start: start);
}

void _release(({Completer<void> gate, Future<bool>? start}) parked) {
  if (!parked.gate.isCompleted) parked.gate.complete();
}

/// Lets the released write (or its cancellation) settle after [parked] was
/// released, and for the drain waits for the start to finish.
Future<void> _settled(
  RecorderController c,
  ({Completer<void> gate, Future<bool>? start}) parked,
  bool drain,
) async {
  if (drain) await parked.start;
  await _until(
    () => c.pendingWireWrites == 0,
    reason: 'the wire queue drained',
  );
  await Future<void>.delayed(const Duration(milliseconds: 200));
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// ── fake BLE with a holdable platform-write seam ─────────────────────────

/// Minimal BleService stand-in whose every write goes through the controller's
/// real `WireArbiter`.
///
/// [deviceFiles] is the device-side truth (fileId → list units). Inventory
/// pages are built from it *when the page is delivered*, so a test can change
/// the device between a request and its answer.
class _GuardBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];

  final Map<int, int> deviceFiles = {};

  bool connectedFlag = true;

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;

  /// File id the inventory trailer names as the current transport.
  int? trailerFileId;

  /// When false the delete write completes but the device never ACKs.
  bool autoAckDelete = true;
  bool rejectDelete = false;

  /// When false the device ACKs the delete but keeps the file.
  bool removeFileOnDelete = true;

  /// Every answered inventory is a full first page and later pages are never
  /// answered, so each generation ends `incomplete`.
  bool partialLists = false;

  int successfulStartWrites = 0;
  int listAnswersRemaining = 99;
  int listRequestCount = 0;
  Duration deleteAckDelay = const Duration(milliseconds: 1);
  Duration listPageDelay = const Duration(milliseconds: 2);

  /// When set, a page is delivered only after the completer completes.
  Completer<void>? listPageGate;

  /// Installed as [listPageGate] the moment a delete write reaches the fake.
  Completer<void>? pageGateOnDelete;

  /// Pages held by [listPageGate] so far.
  int heldPages = 0;

  /// When set, the platform write of every page >= 1 stays open after the page
  /// itself was delivered, which keeps the arbiter busy.
  Completer<void>? listWriteGate;
  int heldListWrites = 0;

  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('link is down');
    writes.add(List<int>.from(frame));

    if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
      // A real device answers a `1A/07` start with its head.
      _emitShortHead(readU32Le(frame, 13));
      return;
    }
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The controller arms the start probe only after this write completes.
        Timer.run(() {
          if (!_closed) emitDeviceInfo(recording);
        });
      }
      return;
    }
    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      successfulStartWrites++;
      return;
    }
    if (_isListRequest(frame)) {
      listRequestCount++;
      final page = _listPage(frame);
      final answer = partialLists ? page == 0 : listAnswersRemaining > 0;
      if (!partialLists && listAnswersRemaining > 0) listAnswersRemaining--;
      if (!answer) return;
      // The page itself is delivered on schedule; only the platform write of
      // a later page may be held open.
      Timer(listPageDelay, () async {
        final gate = listPageGate;
        if (gate != null) {
          heldPages++;
          await gate.future;
        }
        _emitListPage(_pageEntries(page));
      });
      if (page >= 1) {
        final gate = listWriteGate;
        if (gate != null) {
          heldListWrites++;
          try {
            await gate.future;
          } finally {
            heldListWrites--;
          }
        }
      }
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      final pageGate = pageGateOnDelete;
      if (pageGate != null) {
        pageGateOnDelete = null;
        listPageGate = pageGate;
      }
      if (rejectDelete) {
        Timer(deleteAckDelay, () => emitDeleteAck(success: false));
        return;
      }
      if (!autoAckDelete) return;
      if (removeFileOnDelete) deviceFiles.remove(id);
      Timer(deleteAckDelay, () => emitDeleteAck(success: true));
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

  List<int> get deleteTargets => deleteFrames.map(_deleteFileId).toList();

  int deleteCount(int fileId) =>
      deleteFrames.where((frame) => _deleteFileId(frame) == fileId).length;

  /// A list page carries at most 10 entries; later pages carry the rest.
  List<MapEntry<int, int>> _pageEntries(int page) {
    final entries = deviceFiles.entries.toList(growable: false);
    final start = page * 10;
    if (start >= entries.length) return const [];
    final end = start + 10 < entries.length ? start + 10 : entries.length;
    return entries.sublist(start, end);
  }

  void _emit(DecodedPacket packet) {
    if (_closed || _packets.isClosed) return;
    _packets.add(packet);
  }

  DecodedPacket _packet(
    int cmdType,
    int cmdId, {
    List<int> payload = const [],
    Uint8List? raw,
  }) => DecodedPacket(
    raw: raw ?? Uint8List(0),
    statusByte: 1,
    cmdType: cmdType,
    cmdId: cmdId,
    payload: Uint8List.fromList(payload),
  );

  void emitConnection(bool up) {
    connectedFlag = up;
    if (!_connection.isClosed) _connection.add(up);
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0; // recording bit
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

  /// `0x18/0x82` status: `0` stop, `1` start, `2` pause.
  void emitStatus(int status) =>
      _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: [status]));

  /// 1A06: "new file while recording"; the payload is the file id.
  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  /// One 1A08 slice: 9-byte prefix + [seq u32][flags][TOC 0xbc][fill…].
  void emitSlice(int seq) {
    final raw = Uint8List(9 + 4 + 1 + _frameBytes);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw[14] = 0xbc;
    for (var i = 15; i < raw.length; i++) {
      raw[i] = 0x11;
    }
    _emit(_packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw));
  }

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitDeleteAck({required bool success}) => _emit(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: success ? 1 : 0,
      cmdType: RxCmd.transportType,
      cmdId: RxCmd.deleteId,
      payload: Uint8List(0),
    ),
  );

  /// A short (no-key) `1A/07` head: the transport boundary, id at offset 9.
  void _emitShortHead(int fileId) {
    final raw = Uint8List(13);
    raw.setRange(9, 13, u32Le(fileId));
    _emit(_packet(RxCmd.transportType, RxCmd.fileHeadId, raw: raw));
  }

  /// Requested inventory page (`1B/0E`: 12 B entries + transport trailer).
  void _emitListPage(List<MapEntry<int, int>> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    data.setUint32(offset, trailerFileId ?? 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportTypeAlt,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  /// An unsolicited, generation-less `1A/0E` single page (8 B entries).
  void emitLegacyListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 8 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    _emit(
      _packet(
        RxCmd.transportType,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

bool _isListRequest(List<int> frame) =>
    _isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId);

bool _isDelete(List<int> frame) =>
    _isCmd(frame, RxCmd.transportType, RxCmd.deleteId);

int _deleteFileId(List<int> frame) =>
    frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

/// Page number of a `1B/0E` request.
int _listPage(List<int> frame) =>
    frame.length < 11 ? 0 : frame[9] | (frame[10] << 8);

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
