part of '../wifi_export_service.dart';

extension _WifiExportTransport on WifiExportService {
  Future<void> _connectWs(
    WifiEndpoint ep, {
    required bool useSsl,
    required int runEpoch,
    required int sessionToken,
    required Completer<void> signal,
  }) async {
    // Match the Soundcore SDK: retry the configured protocol three times, two
    // seconds apart. Port 443 is WSS; falling back to plain WS only adds long
    // waits and predictable connection resets.
    final schemes = [useSsl ? 'wss' : 'ws'];
    Object? lastErr;
    for (final scheme in schemes) {
      for (var attempt = 1; attempt <= 3; attempt++) {
        // Epoch + session token: a newer session may already have cleared
        // [_cancelled] while this coroutine is still retrying.
        _throwIfSessionEnded(runEpoch, sessionToken);
        final url = '$scheme://${ep.ip}:${ep.port}';
        _log('WS connect $url attempt $attempt/3');
        _emitForSession(
          sessionToken,
          _progress.copyWith(
            phase: ExportPhase.connectingWs,
            message: AppL10n.current.wifiProgressConnectingWsAttempt(
              ep.displayEndpoint,
              attempt,
            ),
            clearAutoJoinStage: true,
            verifyingIntegrity: false,
          ),
        );
        WebSocketChannel? candidate;
        HttpClient? client;
        try {
          client = HttpClient();
          client.badCertificateCallback = (cert, host, port) => true;
          client.connectionTimeout = const Duration(seconds: 12);
          _wsClient = client;
          _linkOwnerToken = sessionToken;
          final socket = WifiExportService.connectSdkWebSocket(url, client);
          candidate = IOWebSocketChannel(socket);
          _ws = candidate;
          await Future.any<void>([
            candidate.ready.timeout(WifiExportService.webSocketReadyTimeout),
            signal.future,
          ]);
          _throwIfSessionEnded(runEpoch, sessionToken);
          _rxBuffer.clear();
          final channel = candidate;
          _wsSub = channel.stream.listen(
            (data) {
              if (!_isLatestSession(sessionToken) ||
                  !identical(_ws, channel)) {
                return;
              }
              _onWsData(data);
            },
            onError: (Object e) =>
                _handleWsLinkLost(channel, runEpoch, e, sessionToken),
            onDone: () =>
                _handleWsLinkLost(channel, runEpoch, null, sessionToken),
            cancelOnError: false,
          );
          _log('WS connected via $url');
          return;
        } catch (e) {
          lastErr = e;
          _log('WS $url attempt $attempt failed: $e');
          try {
            await candidate?.sink.close().timeout(const Duration(seconds: 1));
          } catch (_) {}
          client?.close(force: true);
          if (identical(_wsClient, client)) _wsClient = null;
          if (identical(_ws, candidate)) _ws = null;
          if (_linkOwnerToken == sessionToken &&
              _wsClient == null &&
              _ws == null &&
              _wsSub == null &&
              _udp == null) {
            _linkOwnerToken = null;
          }
          _throwIfSessionEnded(runEpoch, sessionToken);
          if (attempt < 3) {
            await Future.any<void>([
              Future<void>.delayed(WifiExportService.webSocketRetryDelay),
              signal.future,
            ]);
            _throwIfSessionEnded(runEpoch, sessionToken);
          }
        }
      }
    }
    throw StateError('WebSocket connect failed: $lastErr');
  }

  /// Starts the UDP keepalive for the transfer that began at [runEpoch].
  ///
  /// Awaiting the bind keeps a teardown from racing it: once the loop starts,
  /// [_teardownLink] always sees the socket/timer it has to release. A bind
  /// that finishes after a cancel or a newer session closes its socket instead
  /// of publishing a timer nobody will cancel.
  Future<void> _startUdpKeepalive(
    String ip,
    int runEpoch, {
    required int sessionToken,
  }) async {
    RawDatagramSocket? socket;
    try {
      final bound = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket = bound;
      if (_sessionEnded(runEpoch, sessionToken)) {
        bound.close();
        return;
      }
      _udp = bound;
      _linkOwnerToken = sessionToken;
      final addr = InternetAddress(ip);
      final payload = utf8.encode('soundcore-keep-alive-unicast');
      void ping() {
        if (!identical(_udp, bound) ||
            _sessionEnded(runEpoch, sessionToken)) {
          return;
        }
        try {
          bound.send(payload, addr, 32003);
        } catch (e) {
          _log('UDP ping fail: $e');
        }
      }

      ping();
      late final Timer timer;
      timer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (!identical(_udp, bound) ||
            _sessionEnded(runEpoch, sessionToken)) {
          timer.cancel();
          return;
        }
        ping();
      });
      _udpTimer = timer;
    } catch (e) {
      try {
        socket?.close();
      } catch (_) {}
      _log('UDP keepalive unavailable: $e');
    }
  }

  void _onWsData(dynamic data) {
    if (data is String) {
      final t = data.trim();
      if (t.toUpperCase() == 'ACK' ||
          t.toUpperCase() == 'OK' ||
          t.toUpperCase() == 'PONG') {
        return;
      }
      // Some stacks may echo hex text; ignore short control strings.
      if (t.length < 20 && !t.startsWith('09')) {
        _log('WS text: $t');
        return;
      }
      // Hex-encoded binary frame as text
      try {
        final bytes = WifiExportService._hexToBytes(t);
        if (bytes != null) _ingestBytes(bytes);
      } catch (e) {
        _log('WS text parse: $e');
      }
      return;
    }
    if (data is List<int>) {
      _ingestBytes(data);
    } else if (data is Uint8List) {
      _ingestBytes(data);
    }
  }

  void _ingestBytes(List<int> chunk) {
    _rxBuffer.addAll(chunk);
    final packets = ProtocolFrame.processBuffer(_rxBuffer);
    for (final pkt in packets) {
      _handleTransportPacket(pkt);
    }
  }

  void _handleTransportPacket(DecodedPacket pkt) {
    if (pkt.cmdType != RxCmd.transportType &&
        pkt.cmdType != RxCmd.transportTypeAlt) {
      return;
    }

    final requested = _requestedFileId;
    if (requested == null) {
      // No file transfer is in flight. A late head/done/slice from the
      // previous file must not touch this file's decryptor or accounting.
      return;
    }

    if (_mismatchedHeadId != null) return;

    if (pkt.cmdId == RxCmd.fileHeadId) {
      final head = FileHeadInfo.parse(pkt);
      _log('File head: $head');
      if (head.errorCode != -1 && head.fileId != requested) {
        // Another file's head (seen while a recording is active): do not take
        // its key or slices for the requested file.
        _mismatchedHeadId = head.fileId;
        _log('File head id ${head.fileId} does not match $requested');
        if (!(_fileHead?.isCompleted ?? true)) {
          _fileHead!.complete(head);
        }
        return;
      }
      // Grow-only before any waiter observes it: the transfer waits for and
      // validates against the larger of manifest and head, so a smaller head
      // can never shrink (and truncate) the requirement.
      _growExpectedSize(head.fileSize);
      _setupDecryptor(head, pkt.raw);
      if (!(_fileHead?.isCompleted ?? true)) {
        _fileHead!.complete(head);
      }
      return;
    }

    if (pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId) {
      if (!_acceptingSlices) return;
      _writeSlices(pkt.raw);
      return;
    }

    if (pkt.cmdId == RxCmd.fileDoneId) {
      if (_ignoreDoneBeforeData) {
        // The previous file's 1A/0A can arrive after this file's request. It
        // has no file id, so it cannot be routed; dropping it while this file
        // still has zero slices is the only safe interpretation.
        _log(
          'Ignoring 1A0A before data for $_requestedFileId (late previous file)',
        );
        return;
      }
      _log('File done signal');
      if (!(_fileDone?.isCompleted ?? true)) {
        _fileDone!.complete();
      }
    }
  }

  /// The announced size may only grow: the manifest and each head are lower
  /// bounds, and accepting a smaller head would publish a truncated file.
  void _growExpectedSize(int headSize) {
    if (headSize <= 0) return;
    final announced = OfflineFileEntry.payloadBytesForHeadSize(headSize);
    if (announced <= _expectedSize) return;
    _expectedSize = announced;
    _emit(_progress.copyWith(bytesExpected: _expectedSize));
  }

  void _setupDecryptor(FileHeadInfo head, Uint8List raw) {
    _headReceived = true;
    final secret = AudioFileSecretKey.parseFrame(raw);
    if (secret == null) {
      // Anything shorter than 97 B has no key block, so it can only be a
      // plaintext transfer. The 0xbc marker is checked per slice.
      _plaintextMode = true;
      _decryptEnabled = false;
      _log('File head too short for keys — plaintext mode');
      return;
    }
    _plaintextMode = false;
    final id = '${secret.fileId}';
    _activeFileId = id;
    final ok = crypto.initFileDecrypt(
      fileId: id,
      encryptedFileKey: secret.encryptedFileKey,
      sessionNonce: secret.sessionNonce,
      nonce: secret.nonce,
    );
    _decryptEnabled = ok;
    if (!ok) {
      // A keyed head is a promise that the stream is ciphertext. Falling back
      // to raw bytes would save ciphertext under a `.opus` name.
      _rawFallbackChunks++;
      _failTransfer(
        WifiExportStateError(
          WifiExportErrorKind.decryptUnavailable,
          AppL10n.current.wifiErrorDecryptUnavailable(head.fileId),
        ),
      );
    } else {
      _log('Decrypt ready for file $id');
    }
  }

  void _failTransfer(Object error) {
    _fatalError ??= error;
    _log('Transfer aborted: $error');
    final done = _fileDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// The live WebSocket closed or errored while the transfer was still running.
  ///
  /// [_teardownLink] nulls [_ws] before cancelling the subscription, so a
  /// callback that still sees its own channel as the live one is an unexpected
  /// close. A cancel is unwound by its own path and must never be reported as
  /// a link loss.
  void _handleWsLinkLost(
    WebSocketChannel channel,
    int runEpoch,
    Object? cause,
    int sessionToken,
  ) {
    if (!identical(_ws, channel)) return;
    if (_sessionEnded(runEpoch, sessionToken)) return;
    _linkLostError ??= WifiExportFailure(wifiLinkLostMessage, cause);
    _log('WS link lost: ${cause ?? 'closed'}');
    // Wake a head or completion wait. Whether the file is failed or still
    // published is decided by [_throwIfLinkLostIncomplete] and the normal
    // completeness checks: bytes already fully received are kept.
    final done = _fileDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Fail with the recorded link loss unless this file's bytes are complete:
  /// a device close right after the last slice (even before 1A/0A) must still
  /// commit the file through the normal publish path.
  void _throwIfLinkLostIncomplete() {
    final failure = _linkLostError;
    if (failure == null || _bytesComplete) return;
    throw failure;
  }

  void _writeSlices(Uint8List frame) {
    if (!_headReceived) {
      // Without this file's head the mode (plaintext vs ciphertext) is
      // unknowable. Writing anyway is how ciphertext used to become .opus.
      _failTransfer(
        WifiExportStateError(
          WifiExportErrorKind.noFileHead,
          AppL10n.current.wifiErrorNoFileHead,
        ),
      );
      return;
    }
    // Layout after offset 9: repeated [seq u32 LE][flags u8][160 data][pad u8?]
    // Feishu processes 166-byte units while length allows.
    var i = 9;
    final fileId = _activeFileId;
    final expectedFrames = _expectedSize > 0
        ? _expectedSize ~/ OfflineFileEntry.payloadBytesPerFrame
        : 0;
    while (frame.length - i >= 165) {
      if (_fatalError != null || !_acceptingSlices) return;
      final seq = readU32Le(frame, i);
      i += 4;
      // flags
      i += 1;
      final dataEnd = i + 160;
      if (dataEnd > frame.length) break;
      final chunk = Uint8List.fromList(frame.sublist(i, dataEnd));
      i = dataEnd;
      // optional trailing pad byte in 166-unit stride
      if (i < frame.length) {
        i += 1;
      }

      Uint8List out = chunk;
      if (_decryptEnabled && fileId != null) {
        final plain = crypto.decryptChunk(
          fileId: fileId,
          sequence: seq,
          data: chunk,
        );
        if (plain == null) {
          _rawFallbackChunks++;
          _failTransfer(
            WifiExportStateError(
              WifiExportErrorKind.sliceDecryptFailed,
              AppL10n.current.wifiErrorSliceDecryptFailed(fileId),
            ),
          );
          return;
        }
        out = plain;
        _decryptedChunks++;
      } else {
        // Plaintext is only accepted from a short head, and every frame must
        // carry the Opus marker. A keyed head never reaches here (key init
        // failure fails the transfer), so ciphertext cannot masquerade as
        // plain.
        if (!_plaintextMode || chunk.isEmpty || chunk[0] != 0xbc) {
          // "Should decrypt but no decryptor": this is the raw-fallback case
          // that used to be silently written as .opus. Count it and fail.
          _rawFallbackChunks++;
          _failTransfer(
            WifiExportStateError(
              WifiExportErrorKind.dataNotDecrypted,
              AppL10n.current.wifiErrorDataNotDecrypted,
            ),
          );
          return;
        }
      }

      // A seq beyond the announced length is a protocol violation: with an
      // exact byte requirement it could otherwise slip past the total-length
      // check by displacing a missing frame.
      if (expectedFrames > 0 && seq >= expectedFrames) {
        _failTransfer(
          WifiExportStateError(
            WifiExportErrorKind.sliceOutOfRange,
            AppL10n.current.wifiErrorSliceOutOfRange(seq, expectedFrames),
          ),
        );
        return;
      }
      // Duplicate handling happens after decryption/marker validation because
      // only the bytes that would be written matter. Identical retransmits are
      // dropped; a same-seq frame with different content keeps nothing and
      // fails closed instead of silently replacing audio.
      final hash = WifiExportService._frameHash(out);
      final previous = _seenSeqHashes[seq];
      if (previous != null) {
        if (previous == hash) continue;
        _failTransfer(
          WifiExportStateError(
            WifiExportErrorKind.sliceConflict,
            AppL10n.current.wifiErrorSliceConflict(seq),
          ),
        );
        return;
      }
      if (seq != _lastSeq + 1) {
        _failTransfer(
          WifiExportStateError(
            WifiExportErrorKind.sliceSequence,
            AppL10n.current.wifiErrorSliceSequence(_lastSeq + 1, seq),
          ),
        );
        return;
      }
      _seenSeqHashes[seq] = hash;
      _ignoreDoneBeforeData = false;
      // Keep only a bounded retransmit window; an older duplicate no longer
      // has a hash to compare, so the contiguity branch below rejects it
      // rather than accepting bytes we can no longer verify.
      if (seq >= WifiExportService._dedupWindowFrames) {
        _seenSeqHashes.remove(seq - WifiExportService._dedupWindowFrames);
      }
      _lastSeq = seq;

      try {
        _fileSink?.add(out);
      } catch (error) {
        // A sink whose underlying stream already failed can reject `add`
        // synchronously; that is the same disk/write failure as the async
        // one, so fail the transfer instead of letting it escape the packet
        // handler.
        _failTransfer(WifiExportFailure(wifiExportGenericText, error));
        return;
      }
      _sliceBytes += out.length;
      _emit(
        _progress.copyWith(
          bytesReceived: _sliceBytes,
          bytesExpected: _expectedSize > 0
              ? _expectedSize
              : _progress.bytesExpected,
        ),
      );
    }
  }

  Future<String?> _transferOne(
    OfflineFileEntry file,
    Directory outDir,
    int runEpoch, {
    required int sessionToken,
  }) async {
    _throwIfSessionEnded(runEpoch, sessionToken);
    final baseName = '${file.fileId}';
    final path = p.join(outDir.path, '$baseName.opus');
    final partPath = '$path.part';
    final partFile = File(partPath);
    // The final `.opus` is only produced by an atomic rename after the `.part`
    // passed every completeness check. Opening `path` here would truncate an
    // existing complete export before the retry proved itself.
    //
    // The attempt's sink and completer stay in locals: a cancelled attempt can
    // be unwinding while a newer session reassigns the instance fields, and it
    // must only flush/close/clear its own resources.
    //
    // Probe the `.part` synchronously first: `openWrite` starts its open
    // asynchronously and reports a failure only through the sink, so an
    // unopenable path (e.g. a directory squatting on `.part`) would surface as
    // an uncaught zone error. Opening it here fails the attempt where it can
    // still be handled.
    try {
      partFile.openSync(mode: FileMode.writeOnly).closeSync();
    } catch (error) {
      throw WifiExportFailure(wifiExportGenericText, error);
    }
    final attemptSink = partFile.openWrite();
    // The sink can still fail later (disk full, permission lost). `done` is
    // the only future that reports it, and `flush()` may then wait forever on
    // the broken stream — capture the failure and stop waiting for it.
    Object? sinkFailure;
    final sinkFinished = attemptSink.done.then<void>(
      (_) {},
      onError: (Object error) {
        sinkFailure = error;
      },
    );
    final attemptDone = Completer<void>();
    final attemptToken = ++_attemptSeq;
    _activeAttemptToken = attemptToken;
    _fileSink = attemptSink;
    _sliceBytes = 0;
    _expectedSize = file.payloadBytes;
    _requestedFileId = file.fileId;
    _mismatchedHeadId = null;
    _fileHead = Completer<FileHeadInfo>();
    _fileDone = attemptDone;
    _activeFileId = '${file.fileId}';
    _decryptEnabled = crypto.hasFileDecryptor(_activeFileId!);
    _decryptedChunks = 0;
    _rawFallbackChunks = 0;
    _headReceived = false;
    _plaintextMode = false;
    _fatalError = null;
    _acceptingSlices = true;
    _ignoreDoneBeforeData = true;
    _seenSeqHashes.clear();
    _lastSeq = -1;

    try {
      // Match Feishu WiFiWebSocketManager.buildFileHeaderRequestCommand:
      // fixed 18-byte frame hex (no trailing checksum byte; last payload = 0x1B).
      final reqHex = WifiExportService._buildFileHeaderRequestHex(
        fileId: file.fileId,
        transferredSize: 0,
      );
      _ws?.sink.add(reqHex);
      _log('Requested file ${file.fileId}');

      // Wait for header (optional — some firmwares stream immediately). Race
      // it against done/fatal so a stream that never sends a head fails closed
      // as soon as its first unverifiable slice arrives, not 20 s later.
      try {
        final head = await Future.any<FileHeadInfo?>([
          _fileHead!.future,
          attemptDone.future.then<FileHeadInfo?>((_) => null),
        ]).timeout(const Duration(seconds: 20));
        _throwIfMismatchedHead(file.fileId);
        if (head != null) {
          if (head.errorCode != 0 && head.errorCode != 0xFF) {
            // Feishu treats code 1 = not exists, 2 = local error, 3 = already complete
            if (head.errorCode == 1) {
              throw WifiExportStateError(
                WifiExportErrorKind.fileNotFound,
                AppL10n.current.wifiErrorFileNotFound(file.fileId),
              );
            }
            if (head.errorCode == 3) {
              _log('File already complete on device side');
            }
          }
          // Grow-only, exactly like the packet handler: the manifest and the
          // head are both lower bounds, and this path must not shrink it.
          _growExpectedSize(head.fileSize);
        }
      } on TimeoutException {
        _log('No file header in 20s — still waiting for slices/done');
      }
      _throwIfSessionEnded(runEpoch, sessionToken);

      // A close while the head is still outstanding must fail now instead of
      // running out the 20 s head timeout and then the per-file deadline.
      _throwIfLinkLostIncomplete();

      // Wait for completion: either 1A0A or the exact announced byte count.
      // `_expectedSize` is the grow-only max, so this waits for the same value
      // the completion check below uses.
      final deadline = DateTime.now().add(
        Duration(seconds: 30 + (_expectedSize ~/ 8000).clamp(10, 600)),
      );
      while (!_sessionEnded(runEpoch, sessionToken) &&
          DateTime.now().isBefore(deadline)) {
        if (_mismatchedHeadId != null) break;
        if (_fatalError != null) break;
        if (attemptDone.isCompleted) break;
        if (_expectedSize > 0 && _sliceBytes >= _expectedSize) break;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      // Stop accepting slices before validating: queued/late tail frames must
      // not mutate the accounting the checks below are about to verify. Only
      // the attempt that still owns the fields may flip this; an older
      // coroutine unwinding after a newer attempt started must not freeze the
      // new attempt's slice intake.
      if (_ownsAttempt(attemptToken)) _acceptingSlices = false;
      // A cancel that woke the wait (cancel() completes `_fileDone`) is not a
      // device done: never verify or publish the `.part` of a cancelled file.
      _throwIfSessionEnded(runEpoch, sessionToken);
      _throwIfMismatchedHead(file.fileId);
      final fatal = _fatalError;
      if (fatal != null) throw fatal;
      // The link died while this file was still incomplete: fail with the
      // link-loss copy instead of the raw byte-count error, and do it here
      // rather than waiting for the deadline (the wake completed `_fileDone`).
      _throwIfLinkLostIncomplete();

      if (_sliceBytes == 0) {
        throw WifiExportStateError(
          WifiExportErrorKind.noFileData,
          AppL10n.current.wifiErrorNoFileData(
            file.fileId,
            _progress.ssid ?? "",
          ),
        );
      }

      // A done signal is not a byte count. The only local-completeness
      // contract is: exact length against the grow-only max of manifest/head
      // AND every seq in [0, expectedFrames) was accepted in order. A smaller
      // head can no longer shrink the requirement, a gap cannot be hidden by
      // an equal total, and a duplicate cannot pad the count. Acceptance
      // already requires seq == _lastSeq + 1 starting at 0, so [_lastSeq]
      // alone proves contiguous coverage even after old hashes are evicted.
      final requiredBytes = _expectedSize;
      if (requiredBytes <= 0) {
        throw WifiExportStateError(
          WifiExportErrorKind.unknownLength,
          AppL10n.current.wifiErrorUnknownLength(file.fileId),
        );
      }
      final expectedFrames =
          requiredBytes ~/ OfflineFileEntry.payloadBytesPerFrame;
      final contiguous = expectedFrames > 0 && _lastSeq == expectedFrames - 1;
      if (_sliceBytes != requiredBytes || !contiguous) {
        throw WifiExportStateError(
          WifiExportErrorKind.incompleteFile,
          AppL10n.current.wifiErrorIncompleteFile(
            file.fileId,
            _sliceBytes,
            requiredBytes,
            _lastSeq + 1,
            expectedFrames,
          ),
        );
      }

      // Consume the device's 1A/0A while this file's completer is still the
      // active one. If it arrives after the next request, it would be
      // indistinguishable from that file's done (the frame has no file id).
      if (!attemptDone.isCompleted) {
        _deviceDoneGraceWaits++;
        await attemptDone.future.timeout(fileDoneGrace, onTimeout: () {});
        if (!attemptDone.isCompleted) {
          _log(
            'No 1A0A within ${fileDoneGrace.inMilliseconds}ms for ${file.fileId}',
          );
        }
      }
      // The grace wait is where a cancel lands when the bytes are already
      // complete but the device has not sent 1A/0A. Check before flushing so a
      // cancelled attempt does no further I/O on its `.part`.
      _throwIfSessionEnded(runEpoch, sessionToken);
      // Do not wait on a sink that already failed: a broken stream can leave
      // `flush()` pending forever. `sinkFinished` completes on the failure and
      // the check below turns it into a normal export failure.
      await Future.any<void>([attemptSink.flush(), sinkFinished]);
      final writeFailure = sinkFailure;
      if (writeFailure != null) {
        throw WifiExportFailure(wifiExportGenericText, writeFailure);
      }
      await attemptSink.close();
      if (identical(_fileSink, attemptSink)) _fileSink = null;

      // Verify what actually reached disk before publishing it.
      _throwIfSessionEnded(runEpoch, sessionToken);
      final length = await partFile.length();
      if (length != requiredBytes) {
        throw WifiExportStateError(
          WifiExportErrorKind.incompleteFileBytes,
          AppL10n.current.wifiErrorIncompleteFileBytes(
            file.fileId,
            length,
            requiredBytes,
          ),
        );
      }
      // Everything below follows the seed -> written -> publish -> published
      // protocol: a `.part` is fully written and journaled as `written`
      // (bytes + content digest + pre-rename target stat) before the shared
      // publisher may rename it, and only a committed rename counts.
      _throwIfSessionEnded(runEpoch, sessionToken);
      final String digest;
      try {
        digest = await wifiExportContentDigest(partFile);
      } catch (error) {
        throw WifiExportFailure(wifiExportGenericText, error);
      }
      int? targetModifiedUs;
      int? targetChangedUs;
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file) {
        try {
          final stat = FileStat.statSync(path);
          if (stat.type == FileSystemEntityType.file) {
            targetModifiedUs = stat.modified.microsecondsSinceEpoch;
            targetChangedUs = stat.changed.microsecondsSinceEpoch;
          }
        } catch (_) {
          // A stat that raced the target is not a snapshot: the publisher
          // re-evaluates the target at commit time and fails closed there.
        }
      }
      // A journal failure fails closed: the `.part` is removed by the catch
      // below and the publish never runs.
      await _recordWritten(
        attemptToken,
        file.fileId,
        length,
        digest,
        targetModifiedUs: targetModifiedUs,
        targetChangedUs: targetChangedUs,
        sessionToken: sessionToken,
      );
      _throwIfSessionEnded(runEpoch, sessionToken);
      final LocalExportPublishResult published;
      try {
        published = await _effectivePublisher.publish(
          stagedPath: partFile.path,
          targetPath: path,
          expectedBytes: requiredBytes,
          origin: ExportOrigin.wifi,
          deviceId: deviceId,
          stillValid: () =>
              !_sessionEnded(runEpoch, sessionToken) &&
              _ownsAttempt(attemptToken),
        );
      } on LocalExportPublishCancelled {
        throw WifiExportStateError(
          WifiExportErrorKind.cancelled,
          AppL10n.current.wifiErrorExportCancelled,
        );
      } on LocalExportPublishException catch (error) {
        // The publisher already restored the old target on failure; only this
        // attempt's `.part` is left for the catch below to remove.
        throw WifiExportFailure(
          AppL10n.current.wifiErrorPublishFailed,
          error,
        );
      }
      // The target rename is the commit point: a late cancel no longer rolls
      // it back, so the published record is best effort and never throws.
      await _recordPublished(
        attemptToken,
        file.fileId,
        length,
        digest,
        identity: published.record.identity,
        sourceVersion: published.record.sourceVersion,
        targetModifiedUs: targetModifiedUs,
        targetChangedUs: targetChangedUs,
        sessionToken: sessionToken,
      );

      _log(
        'Saved ${_decryptedChunks > 0 ? 'decrypted $_decryptedChunks chunks' : 'plaintext'}'
        '$_sliceBytes B → $path',
      );
      if (_ownsAttempt(attemptToken) && _activeFileId != null) {
        crypto.clearFile(_activeFileId!);
      }
      return path;
    } catch (e) {
      final ownsAttempt = _ownsAttempt(attemptToken);
      if (ownsAttempt) _acceptingSlices = false;
      try {
        // A broken sink may never finish closing; the failure future already
        // completed, so stop waiting for it as soon as it has.
        await Future.any<void>([attemptSink.close(), sinkFinished]);
      } catch (_) {}
      if (identical(_fileSink, attemptSink)) _fileSink = null;
      if (ownsAttempt && _rawFallbackChunks > 0) {
        _log(
          'Refused $_rawFallbackChunks undecryptable chunk(s) for '
          '${file.fileId}',
        );
      }
      // A failed attempt may only remove its own `.part`. An existing `.opus`
      // is a previous complete export (or a foreign file) and is never touched
      // here — a failed retry must leave it byte-identical. The token check
      // also covers a newer attempt for the same fileId: it owns the same
      // path and its `.part` must survive this attempt's unwind.
      if (ownsAttempt) {
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {}
      }
      // Clear only this attempt's decryptor: after a newer session started,
      // the instance fields — including `_activeFileId`, which is only the
      // fileId string — may already belong to it.
      if (ownsAttempt && _activeFileId != null) {
        crypto.clearFile(_activeFileId!);
      }
      rethrow;
    } finally {
      if (_ownsAttempt(attemptToken)) {
        _acceptingSlices = false;
        _requestedFileId = null;
        _activeAttemptToken = null;
      }
    }
  }

  void _throwIfMismatchedHead(int requestedId) {
    final headId = _mismatchedHeadId;
    if (headId == null) return;
    throw WifiExportStateError(
      WifiExportErrorKind.unexpectedFile,
      AppL10n.current.bleErrorUnexpectedFile(headId, requestedId),
    );
  }
}
