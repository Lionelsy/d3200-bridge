import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../crypto/device_crypto.dart';
import '../l10n/app_l10n.dart';
import '../platform/app_paths.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import 'ble_error_text.dart';
import 'slice_write_queue.dart';

class BleFilePullCancelled implements Exception {
  const BleFilePullCancelled();
}

/// Submits one transport write that the shared wire arbiter may still cancel
/// before it reaches the BLE link.
///
/// [stillValid] must be re-evaluated by the arbiter immediately before the
/// frame becomes the head of its queue: a `1A/07` that was queued by a pull
/// which has since been cancelled (e.g. a live start sent `1A/11`) is then
/// tombstoned instead of being written. This typedef is structurally identical
/// to the arbiter's own guarded-write signature, so the controller can pass
/// `_writeStreamingGuarded` directly without coupling this file to it.
typedef BlePullGuardedWrite =
    Future<void> Function(List<int> frame, bool Function() stillValid);

/// Pull one offline recording over BLE (0x1A/0x07 head → 0x08 slices → 0x0A done).
///
/// Prefer this for playback of small/medium files; use Wi‑Fi SoftAP for batch.
///
/// The transfer is fail-closed:
///  * nothing is written before this file's `1A/07` head arrives;
///  * a 97-byte head must unwrap a file key — ciphertext is never saved as
///    `.opus`, and a 97-byte head is never treated as plaintext;
///  * plaintext (short head) requires the per-frame `0xbc` marker;
///  * slices are placed at `seq * 160` in a `.part` file which is renamed to
///    `.opus` only when every frame in `[0, expectedFrames)` is present and
///    the final length is exact.
class BleFilePull {
  BleFilePull({
    required this.packets,
    required this.write,
    this.writeGuarded,
    required this.crypto,
  });

  final Stream<DecodedPacket> packets;
  final Future<void> Function(List<int> frame) write;

  /// Preferred way to send the `1A/07` request: the arbiter owns the deadline
  /// and can tombstone a queued request whose pull has been cancelled. When
  /// null, [write] is used with a best-effort pre-write check only.
  final BlePullGuardedWrite? writeGuarded;
  final DeviceCrypto crypto;
  bool _cancelled = false;
  Completer<void>? _cancelCompleter;

  void cancel() {
    _cancelled = true;
    final completer = _cancelCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  void _log(String m) => debugPrint('[BlePull] $m');

  Future<String> pullFile(
    OfflineFileEntry file, {
    // Maximum time without a file packet, not a cap on total transfer time.
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    // Runs immediately before the `1A/07` request is submitted, i.e. when the
    // transport may become live. The controller uses it to arm the
    // "a pull may still own the transport" takeover path instead of arming it
    // for the whole (possibly long) pull.
    void Function()? onTransportStart,
    // Re-checked before the request and, when [writeGuarded] is available, by
    // the arbiter when the frame reaches the head of its queue.
    bool Function()? stillValid,
  }) async {
    _cancelled = false;
    _cancelCompleter = Completer<void>();
    final dir = await _exportDir();
    final path = p.join(dir.path, '${file.fileId}.opus');
    final partPath = '$path.part';
    final part = File(partPath);

    // Every attempt starts from an empty part: a crashed/incomplete earlier
    // attempt must never leak bytes into this transfer.
    final partFile = await part.open(mode: FileMode.write);
    var partClosed = false;
    var keepPart = false;

    Future<void> closePart() async {
      if (partClosed) return;
      partClosed = true;
      try {
        await partFile.close();
      } catch (_) {}
    }

    final fileIdStr = '${file.fileId}';
    const frameBytes = OfflineFileEntry.payloadBytesPerFrame;
    var expectedBytes = file.payloadBytes;
    var expectedFrames = expectedBytes > 0 ? expectedBytes ~/ frameBytes : 0;
    // The list size and a head's declared size (bytes 13..17) are both lower
    // bounds: only ever grow the expectation, never shrink it. A head with no
    // size field (headSize <= 0) leaves the list expectation untouched.
    void applyHeadDeclaredSize(int headSize) {
      if (headSize > 0) {
        final headBytes = OfflineFileEntry.payloadBytesForHeadSize(headSize);
        if (headBytes > expectedBytes) expectedBytes = headBytes;
      }
      expectedFrames = expectedBytes > 0 ? expectedBytes ~/ frameBytes : 0;
    }
    var headReceived = false;
    var decryptOn = false;
    var truncatedSlice = false;
    var droppedSlices = 0;
    var loggedOutOfRange = false;
    Object? fatalError;
    var maxSeq = -1;
    final covered = <int>{};
    var accepting = true;
    SliceWriteQueue? writeQueue;
    final head = Completer<void>();
    final done = Completer<void>();
    final inactivity = Stopwatch()..start();

    void fail(Object error) {
      if (fatalError != null) return;
      fatalError = error;
      // A fatal packet error makes the frames still queued behind the current
      // write pointless; skip them but let the in-flight write finish before
      // the part file is closed.
      writeQueue?.cancel();
      if (!head.isCompleted) head.complete();
    }

    final writes = writeQueue = SliceWriteQueue((error) {
      fail(
        BleError(
          BleFailureKind.writeExportFailed,
          AppL10n.current.bleErrorWriteExportFailed('$error'),
        ),
      );
    });

    bool coverageComplete() =>
        expectedFrames > 0 &&
        covered.length == expectedFrames &&
        covered.every((seq) => seq < expectedFrames);

    void queueSlice(int seq, Uint8List chunk) {
      // Deliberately does not look at [accepting]: that flag gates the packet
      // listener only. A slice accepted before the tail must still be written,
      // otherwise a fully received transfer fails the coverage check.
      writes.add(() async {
        await partFile.setPosition(seq * frameBytes);
        await partFile.writeFrom(chunk);
        covered.add(seq);
        if (seq > maxSeq) maxSeq = seq;
        onProgress?.call(covered.length * frameBytes, expectedBytes);
      });
    }

    final sub = packets.listen((pkt) {
      if (pkt.cmdType != RxCmd.transportType &&
          pkt.cmdType != RxCmd.transportTypeAlt) {
        return;
      }
      if (!accepting) return;

      if (pkt.cmdId == RxCmd.fileHeadId) {
        inactivity.reset();
        final raw = pkt.raw;
        // The file id lives at bytes 9..13 even in a short head. Accepting
        // slices for a requested id based on another file's head is how a
        // foreign take would otherwise be registered under this one.
        if (raw.length >= 17) {
          final headId = readU32Le(raw, 9);
          if (headId != file.fileId) {
            _log('head id=$headId does not match ${file.fileId}');
            fail(_mismatchError(headId, file.fileId));
            return;
          }
        }
        final secret = AudioFileSecretKey.parseFrame(raw);
        if (secret != null) {
          // A 97-byte (keyed) head selects encrypted mode and must yield a
          // usable file key. Falling back to plaintext here would let
          // ciphertext (or raw key material) end up in a `.opus`.
          applyHeadDeclaredSize(secret.fileSize);
          final decrypt = crypto.initFileDecrypt(
            fileId: fileIdStr,
            encryptedFileKey: secret.encryptedFileKey,
            sessionNonce: secret.sessionNonce,
            nonce: secret.nonce,
          );
          if (!decrypt) {
            _log('head id=${secret.fileId} has no usable file key — refusing');
            fail(
              BleError(
                BleFailureKind.decryptUnavailable,
                AppL10n.current.bleErrorDecryptUnavailable(file.fileId),
              ),
            );
            return;
          }
          decryptOn = true;
          headReceived = true;
          _log('head id=${secret.fileId} size=$expectedBytes decrypt=true');
        } else {
          // Anything shorter than 97 B has no key block, so it can only be a
          // plaintext transfer. The 0xbc marker is checked per slice. A head
          // of at least 17 B carries the declared transport size at bytes
          // 13..17; shorter heads have no size field and keep the list size.
          applyHeadDeclaredSize(raw.length >= 17 ? readU32Le(raw, 13) : 0);
          decryptOn = false;
          headReceived = true;
          _log('head plaintext size=$expectedBytes');
        }
        if (!head.isCompleted) head.complete();
        return;
      }

      if (pkt.cmdId == RxCmd.fileSliceId ||
          pkt.cmdId == RxCmd.fileSliceMarkId) {
        inactivity.reset();
        if (!headReceived) {
          // A stale/speculative slice before this file's head cannot be
          // attributed or decrypted (the mode is not known yet).
          droppedSlices++;
          if (droppedSlices == 1) {
            _log("dropping slices until this file's head arrives");
          }
          return;
        }
        if (fatalError != null) return;

        final raw = pkt.raw;
        final isDataSlice = pkt.cmdId == RxCmd.fileSliceId;
        var i = 9;
        var chunks = 0;
        while (raw.length - i >= 165) {
          final seq = readU32Le(raw, i);
          i += 4;
          i += 1; // flags
          final dataEnd = i + frameBytes;
          if (dataEnd > raw.length) break;
          var chunk = Uint8List.fromList(raw.sublist(i, dataEnd));
          i = dataEnd;
          if (i < raw.length) i += 1;
          chunks++;

          if (expectedFrames > 0 && seq >= expectedFrames) {
            if (!loggedOutOfRange) {
              loggedOutOfRange = true;
              _log(
                'ignoring out-of-range slice seq=$seq '
                '($expectedFrames frames)',
              );
            }
            continue;
          }
          if (decryptOn) {
            final plain = crypto.decryptChunk(
              fileId: fileIdStr,
              sequence: seq,
              data: chunk,
            );
            if (plain == null || plain.isEmpty) {
              fail(
                BleError(
                  BleFailureKind.sliceDecryptFailed,
                  AppL10n.current.bleErrorSliceDecryptFailed(
                    seq,
                    file.fileId,
                  ),
                ),
              );
              return;
            }
            chunk = plain;
          } else if (chunk.isEmpty || chunk[0] != 0xbc) {
            fail(
              BleError(
                BleFailureKind.plaintextFrameInvalid,
                AppL10n.current.bleErrorPlaintextFrameInvalid(seq),
              ),
            );
            return;
          }
          queueSlice(seq, chunk);
        }
        if (chunks == 0 && raw.length > 9 && isDataSlice) {
          // A partial data frame must never count as the last frame of the
          // file. Marker packets (0x12) may legitimately carry other shapes.
          truncatedSlice = true;
        }
        return;
      }

      if (pkt.cmdId == RxCmd.fileDoneId) {
        inactivity.reset();
        // A done that arrives before the head belongs to an earlier/stale
        // transfer and must not finalize this one.
        if (headReceived && !done.isCompleted) done.complete();
      }
    });

    try {
      final requestFrame = DeviceCommands.startTransportAudioFile(
        fileId: file.fileId,
        alreadyTransferred: 0,
        realtimeFlag: 0,
      );
      bool stillLive() => !_cancelled && (stillValid?.call() ?? true);
      // A live start may cancel this pull while the request is still being
      // prepared (`_exportDir`/part open above included). Checking here keeps
      // a cancelled pull's 1A/07 off the wire even when the controller's wait
      // for the tracked pull has already timed out.
      if (!stillLive()) throw const BleFilePullCancelled();
      onTransportStart?.call();
      final guarded = writeGuarded;
      try {
        if (guarded != null) {
          await guarded(requestFrame, stillLive);
        } else {
          // Best effort without an arbiter: the window between this check and
          // `write` cannot be closed here, but no awaiting happens in between.
          if (!stillLive()) throw const BleFilePullCancelled();
          await write(requestFrame);
        }
      } catch (error) {
        // A request tombstoned because its pull was cancelled/superseded is a
        // cancellation, not a device failure: the controller maps it to
        // "cancelled" instead of reporting a false "download failed".
        if (!stillLive()) throw const BleFilePullCancelled();
        rethrow;
      }
      _log('requested file ${file.fileId}');
      if (_cancelled) throw const BleFilePullCancelled();

      try {
        await Future.any([
          head.future,
          _cancelCompleter!.future,
        ]).timeout(const Duration(seconds: 15));
      } on TimeoutException {
        throw BleError(
          BleFailureKind.missingFileHead,
          AppL10n.current.bleErrorMissingFileHead(file.fileId),
        );
      }
      if (_cancelled) throw const BleFilePullCancelled();
      if (fatalError != null) throw fatalError!;
      if (!headReceived) {
        throw BleError(
          BleFailureKind.noFileHead,
          AppL10n.current.bleErrorNoFileHead(file.fileId),
        );
      }

      while (true) {
        // Every terminal condition leaves the poll explicitly: cancellation,
        // a fatal packet error, the device's 1A0A done, a dead link and full
        // coverage. The tail below then decides whether to drain or cancel.
        if (_cancelled) break;
        if (fatalError != null) break;
        if (done.isCompleted) break;
        if (coverageComplete()) break;
        // The transport may die without a packet event (BLE drop). The
        // controller's `stillValid` predicate folds in the link state, so
        // evaluate it here too: otherwise this loop would keep a dead pull
        // (and the batch item that awaits it) alive for [timeout].
        if (!stillLive()) break;
        if (inactivity.elapsed >= timeout) break;
        await Future.any([
          Future<void>.delayed(const Duration(milliseconds: 80)),
          _cancelCompleter!.future,
        ]);
      }

      // Stop accepting new slices, then drain what was already accepted. The
      // listener gate and the write queue are separate on purpose: a normal
      // tail must not skip the tail slices that arrived before it. A link
      // that is already gone instead cancels the queued writes so the pull
      // ends promptly.
      accepting = false;
      if (!stillLive()) writes.cancel();
      await writes.drained;

      if (!stillLive()) throw const BleFilePullCancelled();
      if (fatalError != null) throw fatalError!;

      if (truncatedSlice) {
        keepPart = true;
        throw StateError(
          'Incomplete BLE export: last slice shorter than $frameBytes bytes',
        );
      }

      if (expectedFrames <= 0) {
        // With no size from either the list or the head, only an explicit
        // 1A0A done (plus contiguous coverage) can verify the transfer.
        if (!done.isCompleted) {
          keepPart = true;
          throw StateError(
            'Incomplete BLE export: unknown file size and no 1A0A done '
            'for ${file.fileId}',
          );
        }
        if (covered.isEmpty || maxSeq < 0 || covered.length != maxSeq + 1) {
          keepPart = true;
          throw StateError(
            'Incomplete BLE export: ${covered.length} non-contiguous frames '
            'for ${file.fileId}',
          );
        }
        expectedFrames = maxSeq + 1;
        expectedBytes = expectedFrames * frameBytes;
      }

      if (!coverageComplete()) {
        keepPart = true;
        throw StateError(
          'Incomplete BLE export: ${covered.length}/$expectedFrames frames, '
          '${covered.length * frameBytes}/$expectedBytes bytes',
        );
      }

      final length = await partFile.length();
      if (length != expectedBytes) {
        keepPart = true;
        throw StateError('Incomplete BLE export: $length/$expectedBytes bytes');
      }

      await partFile.flush();
      await closePart();
      // POSIX rename replaces an older (possibly truncated) export atomically;
      // a failed pull above never touches the previous final file.
      await part.rename(path);
      _log('saved $path ($expectedBytes bytes, decrypt=$decryptOn)');
      return path;
    } catch (_) {
      accepting = false;
      // Do not let queued writes race the part-file close; skipping them and
      // waiting for the in-flight one keeps the cleanup deterministic.
      writes.cancel();
      await writes.drained;
      await closePart();
      if (!keepPart) {
        try {
          await part.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      accepting = false;
      writes.cancel();
      await writes.drained;
      await sub.cancel();
      await closePart();
      crypto.clearFile(fileIdStr);
      _cancelCompleter = null;
    }
  }

  static StateError _mismatchError(int headId, int requestedId) => BleError(
    BleFailureKind.unexpectedFile,
    AppL10n.current.bleErrorUnexpectedFile(headId, requestedId),
  );

  Future<Directory> _exportDir() => AppPaths.ensureExportsDirectory();
}
