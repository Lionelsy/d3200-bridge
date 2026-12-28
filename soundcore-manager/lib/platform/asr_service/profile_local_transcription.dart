part of '../asr_service.dart';

/// Profile-backed local file transcription for the cloud adapters.
///
/// The controller decodes the local file once into 16 kHz PCM and invokes this
/// runner. Each provider keeps its own file strategy:
/// * Doubao streams ≤10 minute silence-split fast-push segments; failure maps
///   to an actionable realtime-only hint and reports any completed prefix;
/// * iFlytek IAT splits long files into ≤55 s segments (silence preferring);
/// * iFlytek LFASR routes through `fileMode=auto`, including its 10105/11200
///   fallback to segmented IAT with a user-visible notice.
extension _AsrServiceProfileLocalTranscription on AsrService {
  Future<String> _runProfileLocalTranscription(
    AsrProfile profile,
    AsrProviderAdapter adapter,
    AsrSecretBundle bundle,
    Uint8List pcm16k,
    AsrLocalPcmCallbacks callbacks,
  ) {
    final abort = AsrRequestAbort();
    if (AsrLocalEngineProfile.matches(profile)) {
      return _localEngineService.trackRequest(
        () => _runProfileLocalTranscriptionBody(
          profile,
          adapter,
          bundle,
          pcm16k,
          callbacks,
          abort: abort,
        ),
        onPreempt: abort.abort,
      );
    }
    return _runProfileLocalTranscriptionBody(
      profile,
      adapter,
      bundle,
      pcm16k,
      callbacks,
      abort: abort,
    );
  }

  Future<String> _runProfileLocalTranscriptionBody(
    AsrProfile profile,
    AsrProviderAdapter adapter,
    AsrSecretBundle bundle,
    Uint8List pcm16k,
    AsrLocalPcmCallbacks callbacks, {
    required AsrRequestAbort abort,
  }) async {
    final l = AppL10n.current;
    final emittedNotices = <String>{};
    void emitNoticeOnce(String key) {
      if (key.isNotEmpty && emittedNotices.add(key)) {
        callbacks.onNotice(key);
      }
    }
    final localEngineToken = AsrLocalEngineProfile.tokenOf(profile);
    final redactionSecrets = <String>[
      ...bundle.values,
      ?localEngineToken,
    ];
    _rememberSecrets(redactionSecrets);
    final timeout = Duration(milliseconds: profile.timeoutMs);
    final cancelPoll = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (abort.isAborted) return;
      try {
        if (callbacks.isCancelled()) abort.abort();
      } catch (_) {
        abort.abort();
      }
    });

    void throwIfCancelled() {
      if (callbacks.isCancelled() || abort.isAborted) {
        throw const AsrRequestCancelledException();
      }
    }

    Future<void> verify() async {
      throwIfCancelled();
      await callbacks.verifyUnchanged();
      throwIfCancelled();
    }

    Never failWithKey(String key, {String? extra}) {
      final base = _renderAsrErrorKey(key);
      final message = base.isEmpty ? l.settingsAsrErrorUnknown : base;
      throw AsrLocalProfileException(
        extra == null || extra.isEmpty ? message : '$message\n$extra',
      );
    }

    Never failWithMessage(String message, {String? extra}) {
      final safe = redactAsrSecretText(message, secrets: redactionSecrets);
      throw AsrLocalProfileException(
        extra == null || extra.isEmpty ? safe : '$safe\n$extra',
      );
    }

    String withCompletedPrefix(String extra, String completed) {
      if (completed.trim().isEmpty) return extra;
      return '$extra\n${completed.trim()}';
    }

    double progress(int done, int total) =>
        total <= 0 ? 1 : (done / total).clamp(0.0, 1.0).toDouble();

    try {
      if (pcm16k.isEmpty) {
        await verify();
        return '';
      }

      switch (profile.provider) {
        case AsrProviderIds.doubaoStream:
          final AsrDoubaoAdapter doubao = adapter is AsrDoubaoAdapter
              ? adapter
              : const AsrDoubaoAdapter();
          var completedText = '';
          callbacks.onProgress(0);
          try {
            // Splitting happens exactly once inside the adapter; this runner
            // consumes the same PCM buffer without a second copy.
            final text = await doubao.transcribePcm16k(
              profile,
              bundle,
              pcm16k,
              timeout: timeout,
              abort: abort,
              onProgress: (done, total) {
                if (callbacks.isCancelled()) {
                  abort.abort();
                  return;
                }
                callbacks.onProgress(progress(done, total));
              },
              onSegmentText: (text) => completedText = text,
            );
            await verify();
            return text;
          } on AsrRequestCancelledException {
            rethrow;
          } on AsrProviderException catch (error) {
            failWithKey(
              error.error.userMessageKey,
              extra: withCompletedPrefix(
                l.settingsAsrErrorFileRealtimeOnly,
                completedText,
              ),
            );
          } on AsrTransportException catch (error) {
            failWithMessage(
              error.message,
              extra: withCompletedPrefix(
                l.settingsAsrErrorFileRealtimeOnly,
                completedText,
              ),
            );
          }

        case AsrProviderIds.xfyunIat:
          final AsrXfyunIatAdapter iat = adapter is AsrXfyunIatAdapter
              ? adapter
              : const AsrXfyunIatAdapter();
          final segments = splitPcm16kForIat(pcm16k);
          var text = '';
          var completed = 0;
          callbacks.onProgress(0);
          for (final segment in segments) {
            await verify();
            try {
              final part = await iat.transcribePcm16k(
                profile,
                bundle,
                segment,
                timeout: timeout,
                abort: abort,
              );
              text = joinAsrText(text, part);
            } on AsrRequestCancelledException {
              rethrow;
            } on AsrProviderException catch (error) {
              failWithKey(
                error.error.userMessageKey,
                extra: withCompletedPrefix('', text),
              );
            } on AsrTransportException catch (error) {
              failWithMessage(error.message, extra: withCompletedPrefix('', text));
            }
            completed += segment.length;
            callbacks.onProgress(progress(completed, pcm16k.length));
          }
          await verify();
          return text;

        case AsrProviderIds.xfyunLfasr:
          final AsrXfyunLfasrAdapter lfasr = adapter is AsrXfyunLfasrAdapter
              ? adapter
              : const AsrXfyunLfasrAdapter();
          await verify();
          final noticed = <String>{};
          void emitNotice(String key) {
            if (key.isNotEmpty && noticed.add(key)) {
              callbacks.onNotice(key);
            }
          }

          final wav = buildWav16k(pcm16k);
          final AsrXfyunFileResult result;
          try {
            result = await lfasr.transcribeFile(
              profile,
              bundle,
              wav,
              client: _httpClient,
              onNotice: emitNotice,
              abort: abort,
              retryPolicy: _retryPolicy,
            );
          } on AsrRequestCancelledException {
            rethrow;
          } on AsrProviderException catch (error) {
            failWithKey(error.error.userMessageKey);
          } on AsrTransportException catch (error) {
            failWithMessage(error.message);
          }
          final noticeKey = result.noticeKey;
          if (noticeKey != null) emitNotice(noticeKey);
          callbacks.onProgress(1);
          await verify();
          return result.text;

        default:
          if (AsrLocalEngineProfile.matches(profile) &&
              adapter.capabilities.supportsBatch) {
            await verify();
            await HotwordStore.ensureLoaded();
            throwIfCancelled();
            final maxWholeFileBytes = _localEngineWholeFileMaxBytes;
            const minLocalChunkSeconds = 30;
            const maxLocalChunkSeconds = 60;
            Duration requestTimeout(int pcmBytes) {
              final base = Duration(milliseconds: profile.timeoutMs);
              final audioSeconds = (pcmBytes ~/ 2) ~/ 16000;
              return base +
                  Duration(seconds: audioSeconds < 30 ? 30 : audioSeconds);
            }

            Future<({String text, List<TranscriptSegment> segments})>
            uploadChunk(Uint8List chunk, {int offsetMs = 0}) async {
              final request = adapter.buildBatch(
                profile,
                bundle,
                wav16k: buildWav16k(chunk),
                priority: AsrRequestPriority.offline,
              );
              final response = await _httpClient.sendWithRetry(
                request,
                policy: _retryPolicy,
                timeout: requestTimeout(chunk.length),
                abort: abort,
                shouldStop: () => callbacks.isCancelled() || abort.isAborted,
                onRetry: (error, nextAttempt, delay) {
                  _log(
                    '[ASR] 本地引擎批量第 $nextAttempt 次尝试'
                    '（${error.kind.name}'
                    '${error.statusCode == null ? '' : ' ${error.statusCode}'}，'
                    '等待 ${delay.inMilliseconds}ms）',
                  );
                },
              );
              final reply = _parseAsrReply(adapter, response);
              if (reply.truncated) {
                emitNoticeOnce('settingsAsrLocalTruncatedNotice');
              }
              final replyNotice = reply.notice;
              if (replyNotice != null) emitNoticeOnce(replyNotice);
              final shifted = <TranscriptSegment>[];
              for (final segment in reply.segments) {
                final start = segment.startMs + offsetMs;
                final end = segment.endMs + offsetMs;
                if (start < 0 || end < start) continue;
                shifted.add(
                  TranscriptSegment(
                    startMs: start,
                    endMs: end,
                    text: segment.text,
                  ),
                );
              }
              return (text: reply.text, segments: shifted);
            }

            final wholeFileBytes = 44 + pcm16k.length;
            callbacks.onProgress(0);
            if (wholeFileBytes <= maxWholeFileBytes) {
              try {
                final result = await uploadChunk(pcm16k);
                if (result.segments.isNotEmpty) {
                  callbacks.onSegments?.call(result.segments);
                }
                callbacks.onProgress(1);
                await verify();
                return result.text;
              } on AsrRequestCancelledException {
                rethrow;
              } on AsrProviderException catch (error) {
                throwIfCancelled();
                _log(
                  '[ASR] local engine whole-file failed '
                  'kind=${error.error.kind.name} '
                  'code=${sanitizeAsrProviderCode(error.error.providerCode) ?? "-"}',
                );
                failWithKey(error.error.userMessageKey);
              } on AsrTransportException catch (error) {
                throwIfCancelled();
                _log(
                  '[ASR] local engine whole-file failed: '
                  '${redactAsrSecretText(error.message, secrets: redactionSecrets)}',
                );
                failWithMessage(error.message);
              }
            }
            final chunkSeconds = profile.chunkSeconds < minLocalChunkSeconds
                ? minLocalChunkSeconds
                : profile.chunkSeconds > maxLocalChunkSeconds
                ? maxLocalChunkSeconds
                : profile.chunkSeconds;
            final chunkBytes = chunkSeconds * 32000;
            var offset = 0;
            return await _runLocalEngineChunks(
              profile: profile,
              adapter: adapter,
              bundle: bundle,
              callbacks: callbacks,
              abort: abort,
              totalBytes: pcm16k.length,
              nextChunk: () async {
                if (offset >= pcm16k.length) return null;
                final end = offset + chunkBytes < pcm16k.length
                    ? offset + chunkBytes
                    : pcm16k.length;
                final chunk = Uint8List.sublistView(pcm16k, offset, end);
                offset = end;
                return chunk;
              },
              verify: verify,
              throwIfCancelled: throwIfCancelled,
              failWithKey: failWithKey,
              failWithMessage: failWithMessage,
              progress: progress,
              requestTimeout: requestTimeout,
              redactionSecrets: redactionSecrets,
              log: _log,
              emitNotice: emitNoticeOnce,
            );
          }
          if (adapter.capabilities.supportsStream &&
              adapter.capabilities.fileViaStream) {
            await verify();
            final completer = Completer<String>();
            final ready = Completer<void>();
            var settled = false;
            void succeed(String text) {
              if (settled || completer.isCompleted) return;
              settled = true;
              completer.complete(text);
            }

            void fail(AsrProviderError error) {
              if (settled || completer.isCompleted) return;
              settled = true;
              completer.completeError(AsrProviderException(error));
            }

            AsrStreamSession? session;
            StreamSubscription<AsrStreamEvent>? sub;
            try {
              callbacks.onProgress(0);
              session = adapter.openStream(
                profile,
                bundle,
                AsrStreamOutput(
                  onReady: () {
                    if (!ready.isCompleted) ready.complete();
                  },
                  onFinal: succeed,
                  onError: fail,
                ),
              );
              sub = session.events.listen(
                (event) {
                  if (event.type == AsrStreamEventType.ready) {
                    if (!ready.isCompleted) ready.complete();
                  } else if (event.type == AsrStreamEventType.finalText) {
                    succeed(event.text ?? '');
                  } else if (event.type == AsrStreamEventType.error &&
                      event.error != null) {
                    fail(event.error!);
                  }
                },
              );
              unawaited(completer.future.then((_) {}, onError: (_) {}));
              await Future.any<void>(<Future<void>>[
                ready.future,
                completer.future.then<void>((_) {}, onError: (_) {}),
                abort.whenAborted.then<void>((_) {
                  throw const AsrRequestCancelledException();
                }),
              ]).timeout(timeout);
              if (!settled && !completer.isCompleted) {
                const chunk = 3200;
                for (var offset = 0; offset < pcm16k.length; offset += chunk) {
                  await verify();
                  final end = offset + chunk < pcm16k.length
                      ? offset + chunk
                      : pcm16k.length;
                  session.sendPcm16(
                    Uint8List.sublistView(pcm16k, offset, end),
                  );
                  callbacks.onProgress(progress(end, pcm16k.length));
                  await Future<void>.delayed(Duration.zero);
                }
                await verify();
                await Future.any<void>(<Future<void>>[
                  session.close(),
                  abort.whenAborted.then<void>((_) {
                    throw const AsrRequestCancelledException();
                  }),
                ]).timeout(timeout);
              }
              final text = await Future.any<String>(<Future<String>>[
                completer.future,
                abort.whenAborted.then<String>((_) {
                  throw const AsrRequestCancelledException();
                }),
              ]).timeout(timeout);
              await verify();
              return text;
            } on AsrRequestCancelledException {
              rethrow;
            } on TimeoutException {
              failWithKey(AsrErrorKeys.timeout);
            } on AsrProviderException catch (error) {
              failWithKey(error.error.userMessageKey);
            } on AsrTransportException catch (error) {
              failWithMessage(error.message);
            } finally {
              await sub?.cancel();
              final active = session;
              if (active != null) {
                try {
                  if (abort.isAborted &&
                      active is AsrCancellableStreamSession) {
                    await active.cancel().timeout(const Duration(seconds: 1));
                  } else {
                    await active.close().timeout(const Duration(seconds: 1));
                  }
                } catch (_) {
                  // Best effort: the session may already be closed or failed.
                }
              }
            }
          }
          if (adapter.capabilities.supportsBatch) {
            await verify();
            final chunkBytes =
                profile.chunkSeconds.clamp(1, 60) * 32000;
            var text = '';
            var completed = 0;
            final collectedSegments = <TranscriptSegment>[];
            callbacks.onProgress(0);
            for (var offset = 0; offset < pcm16k.length; offset += chunkBytes) {
              final end = offset + chunkBytes < pcm16k.length
                  ? offset + chunkBytes
                  : pcm16k.length;
              final chunk = Uint8List.sublistView(pcm16k, offset, end);
              await verify();
              try {
                final request = adapter.buildBatch(
                  profile,
                  bundle,
                  wav16k: buildWav16k(chunk),
                  priority: AsrRequestPriority.offline,
                );
                final response = await _httpClient.sendWithRetry(
                  request,
                  policy: _retryPolicy,
                  timeout: timeout,
                  abort: abort,
                  shouldStop: () => callbacks.isCancelled(),
                  onRetry: (error, nextAttempt, delay) {
                    _log(
                      '[ASR] 本地批量分块第 $nextAttempt 次尝试（${error.kind.name}'
                      '${error.statusCode == null ? '' : ' ${error.statusCode}'}，'
                      '等待 ${delay.inMilliseconds}ms）',
                    );
                  },
                );
                final reply = _parseAsrReply(adapter, response);
                if (reply.truncated) {
                  emitNoticeOnce('settingsAsrLocalTruncatedNotice');
                }
                final replyNotice = reply.notice;
                if (replyNotice != null) emitNoticeOnce(replyNotice);
                final offsetMs = (offset * 1000) ~/ 32000;
                for (final segment in reply.segments) {
                  final start = segment.startMs + offsetMs;
                  final end = segment.endMs + offsetMs;
                  if (start < 0 || end < start) continue;
                  collectedSegments.add(
                    TranscriptSegment(
                      startMs: start,
                      endMs: end,
                      text: segment.text,
                    ),
                  );
                }
                text = joinAsrText(text, reply.text);
              } on AsrRequestCancelledException {
                rethrow;
              } on AsrProviderException catch (error) {
                failWithKey(
                  error.error.userMessageKey,
                  extra: withCompletedPrefix('', text),
                );
              } on AsrTransportException catch (error) {
                failWithMessage(
                  error.message,
                  extra: withCompletedPrefix('', text),
                );
              }
              completed += chunk.length;
              callbacks.onProgress(progress(completed, pcm16k.length));
            }
            if (collectedSegments.isNotEmpty) {
              callbacks.onSegments?.call(collectedSegments);
            }
            await verify();
            return text;
          }
          // Streaming-only providers without paced realtime playback cannot
          // safely transcribe a whole local file; fail closed explicitly.
          failWithKey(AsrErrorKeys.localFileNotSupported);
      }
    } finally {
      cancelPoll.cancel();
    }
  }

  Future<String> _runProfileLocalTranscriptionBounded(
    AsrProfile profile,
    AsrProviderAdapter adapter,
    AsrSecretBundle bundle,
    LocalPcm16File file,
    AsrLocalPcmCallbacks callbacks,
  ) {
    final abort = AsrRequestAbort();
    if (AsrLocalEngineProfile.matches(profile)) {
      return _localEngineService.trackRequest(
        () => _runProfileLocalTranscriptionBoundedBody(
          profile,
          adapter,
          bundle,
          file,
          callbacks,
          abort: abort,
        ),
        onPreempt: abort.abort,
      );
    }
    return _runProfileLocalTranscriptionBoundedBody(
      profile,
      adapter,
      bundle,
      file,
      callbacks,
      abort: abort,
    );
  }

  Future<String> _runProfileLocalTranscriptionBoundedBody(
    AsrProfile profile,
    AsrProviderAdapter adapter,
    AsrSecretBundle bundle,
    LocalPcm16File file,
    AsrLocalPcmCallbacks callbacks, {
    required AsrRequestAbort abort,
  }) async {
    final l = AppL10n.current;
    final emittedNotices = <String>{};
    void emitNoticeOnce(String key) {
      if (key.isNotEmpty && emittedNotices.add(key)) {
        callbacks.onNotice(key);
      }
    }
    final localEngineToken = AsrLocalEngineProfile.tokenOf(profile);
    final redactionSecrets = <String>[...bundle.values, ?localEngineToken];
    _rememberSecrets(redactionSecrets);
    final timeout = Duration(milliseconds: profile.timeoutMs);
    final cancelPoll = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (abort.isAborted) return;
      try {
        if (callbacks.isCancelled()) abort.abort();
      } catch (_) {
        abort.abort();
      }
    });

    void throwIfCancelled() {
      if (callbacks.isCancelled() || abort.isAborted) {
        throw const AsrRequestCancelledException();
      }
    }

    Future<void> verify() async {
      throwIfCancelled();
      await callbacks.verifyUnchanged();
      throwIfCancelled();
    }

    Never failWithKey(String key, {String? extra}) {
      final base = _renderAsrErrorKey(key);
      final message = base.isEmpty ? l.settingsAsrErrorUnknown : base;
      throw AsrLocalProfileException(
        extra == null || extra.isEmpty ? message : '$message\n$extra',
      );
    }

    Never failWithMessage(String message, {String? extra}) {
      final safe = redactAsrSecretText(message, secrets: redactionSecrets);
      throw AsrLocalProfileException(
        extra == null || extra.isEmpty ? safe : '$safe\n$extra',
      );
    }

    String withCompletedPrefix(String extra, String completed) {
      if (completed.trim().isEmpty) return extra;
      return '$extra\n${completed.trim()}';
    }

    double progress(int done, int total) =>
        total <= 0 ? 1 : (done / total).clamp(0.0, 1.0).toDouble();

    Duration requestTimeout(int pcmBytes) {
      final base = Duration(milliseconds: profile.timeoutMs);
      final audioSeconds = (pcmBytes ~/ 2) ~/ 16000;
      return base + Duration(seconds: audioSeconds < 30 ? 30 : audioSeconds);
    }

    try {
      await verify();
      final total = await file.pcm16BytesWithCancellation(
        () => callbacks.isCancelled() || abort.isAborted,
      );
      throwIfCancelled();
      if (total <= 0) {
        await verify();
        return '';
      }

      switch (profile.provider) {
        case AsrProviderIds.doubaoStream:
          final AsrDoubaoAdapter doubao = adapter is AsrDoubaoAdapter
              ? adapter
              : const AsrDoubaoAdapter();
          final source = await file.open();
          var completedText = '';
          var completed = 0;
          callbacks.onProgress(0);
          try {
            final segmenter = Pcm16BoundedSegmenter(
              source,
              maxSeconds: 600,
              lookbackSeconds: 5,
              frameBytes: 1280,
              silenceThresholdRms: 350,
            );
            while (true) {
              throwIfCancelled();
              final segment = await segmenter.nextSegment();
              if (segment == null || segment.isEmpty) break;
              await verify();
              try {
                final part = await doubao.transcribeSegmentPcm16k(
                  profile,
                  bundle,
                  segment,
                  timeout: timeout,
                  abort: abort,
                );
                completedText += part;
              } on AsrRequestCancelledException {
                rethrow;
              } on AsrProviderException catch (error) {
                failWithKey(
                  error.error.userMessageKey,
                  extra: withCompletedPrefix(
                    l.settingsAsrErrorFileRealtimeOnly,
                    completedText,
                  ),
                );
              } on AsrTransportException catch (error) {
                failWithMessage(
                  error.message,
                  extra: withCompletedPrefix(
                    l.settingsAsrErrorFileRealtimeOnly,
                    completedText,
                  ),
                );
              }
              completed += segment.length;
              callbacks.onProgress(progress(completed, total));
            }
            await verify();
            return completedText;
          } finally {
            await source.close();
          }

        case AsrProviderIds.xfyunIat:
          final AsrXfyunIatAdapter iat = adapter is AsrXfyunIatAdapter
              ? adapter
              : const AsrXfyunIatAdapter();
          final source = await file.open();
          var text = '';
          var completed = 0;
          callbacks.onProgress(0);
          try {
            final segmenter = Pcm16BoundedSegmenter(
              source,
              maxSeconds: 55,
              lookbackSeconds: 3,
              frameBytes: 1280,
              silenceThresholdRms: 350,
            );
            while (true) {
              throwIfCancelled();
              final segment = await segmenter.nextSegment();
              if (segment == null || segment.isEmpty) break;
              await verify();
              try {
                final part = await iat.transcribePcm16k(
                  profile,
                  bundle,
                  segment,
                  timeout: timeout,
                  abort: abort,
                );
                text = joinAsrText(text, part);
              } on AsrRequestCancelledException {
                rethrow;
              } on AsrProviderException catch (error) {
                failWithKey(
                  error.error.userMessageKey,
                  extra: withCompletedPrefix('', text),
                );
              } on AsrTransportException catch (error) {
                failWithMessage(
                  error.message,
                  extra: withCompletedPrefix('', text),
                );
              }
              completed += segment.length;
              callbacks.onProgress(progress(completed, total));
            }
            await verify();
            return text;
          } finally {
            await source.close();
          }

        case AsrProviderIds.xfyunLfasr:
          final AsrXfyunLfasrAdapter lfasr = adapter is AsrXfyunLfasrAdapter
              ? adapter
              : const AsrXfyunLfasrAdapter();
          await verify();
          final noticed = <String>{};
          void emitNotice(String key) {
            if (key.isNotEmpty && noticed.add(key)) {
              callbacks.onNotice(key);
            }
          }

          callbacks.onProgress(0);
          final AsrXfyunFileResult result;
          try {
            result = await lfasr.transcribeFileStream(
              profile,
              bundle,
              file,
              client: _httpClient,
              onNotice: emitNotice,
              abort: abort,
              retryPolicy: _retryPolicy,
            );
          } on AsrRequestCancelledException {
            rethrow;
          } on AsrProviderException catch (error) {
            failWithKey(error.error.userMessageKey);
          } on AsrTransportException catch (error) {
            failWithMessage(error.message);
          }
          final noticeKey = result.noticeKey;
          if (noticeKey != null) emitNotice(noticeKey);
          callbacks.onProgress(1);
          await verify();
          return result.text;

        default:
          if (AsrLocalEngineProfile.matches(profile) &&
              adapter.capabilities.supportsBatch) {
            await verify();
            await HotwordStore.ensureLoaded();
            throwIfCancelled();
            final inference = adapter is AsrInferenceAdapter
                ? adapter
                : const AsrInferenceAdapter();
            final maxWholeFileBytes = _localEngineWholeFileMaxBytes;
            const minLocalChunkSeconds = 30;
            const maxLocalChunkSeconds = 60;
            final wholeFileBytes = 44 + total;
            callbacks.onProgress(0);
            if (wholeFileBytes <= maxWholeFileBytes) {
              try {
                final request = inference.buildStreamingBatch(
                  profile,
                  bundle,
                  file: file,
                  wavDataBytes: total,
                  priority: AsrRequestPriority.offline,
                );
                final response = await _httpClient.sendWithRetry(
                  request,
                  policy: _retryPolicy,
                  timeout: requestTimeout(total),
                  abort: abort,
                  shouldStop: () =>
                      callbacks.isCancelled() || abort.isAborted,
                  onRetry: (error, nextAttempt, delay) {
                    _log(
                      '[ASR] local engine stream retry $nextAttempt '
                      'kind=${error.kind.name} '
                      'status=${error.statusCode ?? "-"} '
                      'waitMs=${delay.inMilliseconds}',
                    );
                  },
                );
                final reply = _parseAsrReply(inference, response);
                if (reply.truncated) {
                  emitNoticeOnce('settingsAsrLocalTruncatedNotice');
                }
                final replyNotice = reply.notice;
                if (replyNotice != null) emitNoticeOnce(replyNotice);
                final segments = <TranscriptSegment>[];
                for (final segment in reply.segments) {
                  final start = segment.startMs;
                  final end = segment.endMs;
                  if (start < 0 || end < start) continue;
                  segments.add(
                    TranscriptSegment(
                      startMs: start,
                      endMs: end,
                      text: segment.text,
                    ),
                  );
                }
                if (segments.isNotEmpty) {
                  callbacks.onSegments?.call(segments);
                }
                callbacks.onProgress(1);
                await verify();
                return reply.text;
              } on AsrRequestCancelledException {
                rethrow;
              } on AsrProviderException catch (error) {
                throwIfCancelled();
                _log(
                  '[ASR] local engine stream failed '
                  'kind=${error.error.kind.name} '
                  'code=${sanitizeAsrProviderCode(error.error.providerCode) ?? "-"}',
                );
                failWithKey(error.error.userMessageKey);
              } on AsrTransportException catch (error) {
                throwIfCancelled();
                _log(
                  '[ASR] local engine stream failed: '
                  '${redactAsrSecretText(error.message, secrets: redactionSecrets)}',
                );
                failWithMessage(error.message);
              }
            }
            final chunkSeconds = profile.chunkSeconds < minLocalChunkSeconds
                ? minLocalChunkSeconds
                : profile.chunkSeconds > maxLocalChunkSeconds
                ? maxLocalChunkSeconds
                : profile.chunkSeconds;
            final chunkBytes = chunkSeconds * 32000;
            final source = await file.open();
            try {
              final chunker = Pcm16FixedChunker(
                source,
                chunkBytes: chunkBytes,
              );
              return await _runLocalEngineChunks(
                profile: profile,
                adapter: adapter,
                bundle: bundle,
                callbacks: callbacks,
                abort: abort,
                totalBytes: total,
                nextChunk: chunker.nextChunk,
                verify: verify,
                throwIfCancelled: throwIfCancelled,
                failWithKey: failWithKey,
                failWithMessage: failWithMessage,
                progress: progress,
                requestTimeout: requestTimeout,
                redactionSecrets: redactionSecrets,
                log: _log,
                emitNotice: emitNoticeOnce,
              );
            } finally {
              await source.close();
            }
          }
          if (adapter.capabilities.supportsStream &&
              adapter.capabilities.fileViaStream) {
            await verify();
            final completer = Completer<String>();
            final ready = Completer<void>();
            var settled = false;
            void succeed(String text) {
              if (settled || completer.isCompleted) return;
              settled = true;
              completer.complete(text);
            }

            void fail(AsrProviderError error) {
              if (settled || completer.isCompleted) return;
              settled = true;
              completer.completeError(AsrProviderException(error));
            }

            AsrStreamSession? session;
            StreamSubscription<AsrStreamEvent>? sub;
            final source = await file.open();
            try {
              callbacks.onProgress(0);
              session = adapter.openStream(
                profile,
                bundle,
                AsrStreamOutput(
                  onReady: () {
                    if (!ready.isCompleted) ready.complete();
                  },
                  onFinal: succeed,
                  onError: fail,
                ),
              );
              sub = session.events.listen(
                (event) {
                  if (event.type == AsrStreamEventType.ready) {
                    if (!ready.isCompleted) ready.complete();
                  } else if (event.type == AsrStreamEventType.finalText) {
                    succeed(event.text ?? '');
                  } else if (event.type == AsrStreamEventType.error &&
                      event.error != null) {
                    fail(event.error!);
                  }
                },
              );
              unawaited(completer.future.then((_) {}, onError: (_) {}));
              await Future.any<void>(<Future<void>>[
                ready.future,
                completer.future.then<void>((_) {}, onError: (_) {}),
                abort.whenAborted.then<void>((_) {
                  throw const AsrRequestCancelledException();
                }),
              ]).timeout(timeout);
              if (!settled && !completer.isCompleted) {
                final chunker = Pcm16FixedChunker(source, chunkBytes: 3200);
                var completed = 0;
                while (true) {
                  await verify();
                  final chunk = await chunker.nextChunk();
                  if (chunk == null || chunk.isEmpty) break;
                  session.sendPcm16(chunk);
                  completed += chunk.length;
                  callbacks.onProgress(progress(completed, total));
                  await Future<void>.delayed(Duration.zero);
                }
                await verify();
                await Future.any<void>(<Future<void>>[
                  session.close(),
                  abort.whenAborted.then<void>((_) {
                    throw const AsrRequestCancelledException();
                  }),
                ]).timeout(timeout);
              }
              final text = await Future.any<String>(<Future<String>>[
                completer.future,
                abort.whenAborted.then<String>((_) {
                  throw const AsrRequestCancelledException();
                }),
              ]).timeout(timeout);
              await verify();
              return text;
            } on AsrRequestCancelledException {
              rethrow;
            } on TimeoutException {
              failWithKey(AsrErrorKeys.timeout);
            } on AsrProviderException catch (error) {
              failWithKey(error.error.userMessageKey);
            } on AsrTransportException catch (error) {
              failWithMessage(error.message);
            } finally {
              await source.close();
              await sub?.cancel();
              final active = session;
              if (active != null) {
                try {
                  if (abort.isAborted &&
                      active is AsrCancellableStreamSession) {
                    await active.cancel().timeout(const Duration(seconds: 1));
                  } else {
                    await active.close().timeout(const Duration(seconds: 1));
                  }
                } catch (_) {
                  // Best effort: the session may already be closed or failed.
                }
              }
            }
          }
          if (adapter.capabilities.supportsBatch) {
            await verify();
            final chunkBytes = profile.chunkSeconds.clamp(1, 60) * 32000;
            final source = await file.open();
            try {
              final chunker = Pcm16FixedChunker(
                source,
                chunkBytes: chunkBytes,
              );
              var text = '';
              var completed = 0;
              final collectedSegments = <TranscriptSegment>[];
              callbacks.onProgress(0);
              while (true) {
                throwIfCancelled();
                final chunk = await chunker.nextChunk();
                if (chunk == null || chunk.isEmpty) break;
                await verify();
                try {
                  final request = adapter.buildBatch(
                    profile,
                    bundle,
                    wav16k: buildWav16k(chunk),
                    priority: AsrRequestPriority.offline,
                  );
                  final response = await _httpClient.sendWithRetry(
                    request,
                    policy: _retryPolicy,
                    timeout: timeout,
                    abort: abort,
                    shouldStop: () => callbacks.isCancelled(),
                    onRetry: (error, nextAttempt, delay) {
                      _log(
                        '[ASR] local batch chunk retry $nextAttempt '
                        'kind=${error.kind.name} '
                        'status=${error.statusCode ?? "-"} '
                        'waitMs=${delay.inMilliseconds}',
                      );
                    },
                  );
                  final reply = _parseAsrReply(adapter, response);
                  if (reply.truncated) {
                    emitNoticeOnce('settingsAsrLocalTruncatedNotice');
                  }
                  final replyNotice = reply.notice;
                  if (replyNotice != null) emitNoticeOnce(replyNotice);
                  final offsetMs = (completed * 1000) ~/ 32000;
                  for (final segment in reply.segments) {
                    final start = segment.startMs + offsetMs;
                    final end = segment.endMs + offsetMs;
                    if (start < 0 || end < start) continue;
                    collectedSegments.add(
                      TranscriptSegment(
                        startMs: start,
                        endMs: end,
                        text: segment.text,
                      ),
                    );
                  }
                  text = joinAsrText(text, reply.text);
                } on AsrRequestCancelledException {
                  rethrow;
                } on AsrProviderException catch (error) {
                  failWithKey(
                    error.error.userMessageKey,
                    extra: withCompletedPrefix('', text),
                  );
                } on AsrTransportException catch (error) {
                  failWithMessage(
                    error.message,
                    extra: withCompletedPrefix('', text),
                  );
                }
                completed += chunk.length;
                callbacks.onProgress(progress(completed, total));
              }
              if (collectedSegments.isNotEmpty) {
                callbacks.onSegments?.call(collectedSegments);
              }
              await verify();
              return text;
            } finally {
              await source.close();
            }
          }
          // Streaming-only providers without paced realtime playback cannot
          // safely transcribe a whole local file; fail closed explicitly.
          failWithKey(AsrErrorKeys.localFileNotSupported);
      }
    } finally {
      cancelPoll.cancel();
    }
  }

  Future<String> _runLocalEngineChunks({
    required AsrProfile profile,
    required AsrProviderAdapter adapter,
    required AsrSecretBundle bundle,
    required AsrLocalPcmCallbacks callbacks,
    required AsrRequestAbort abort,
    required int totalBytes,
    required Future<Uint8List?> Function() nextChunk,
    required Future<void> Function() verify,
    required void Function() throwIfCancelled,
    required Never Function(String key, {String? extra}) failWithKey,
    required Never Function(String message, {String? extra}) failWithMessage,
    required double Function(int done, int total) progress,
    required Duration Function(int pcmBytes) requestTimeout,
    required List<String> redactionSecrets,
    required void Function(String message) log,
    required void Function(String key) emitNotice,
  }) async {
    final inference = adapter is AsrInferenceAdapter
        ? adapter
        : const AsrInferenceAdapter();
    final fields = inference.buildBatchFields(
      profile,
      priority: AsrRequestPriority.offline,
    );
    final l = AppL10n.current;
    final failedMarker = l.settingsAsrLocalPartialFailedSegment;
    const partialNoticeKey = 'settingsAsrLocalPartialNotice';
    var text = '';
    var totalChunks = 0;
    var hasRealText = false;
    var failedSegments = 0;
    String? lastFailureKey;
    String? lastFailureMessage;
    var completed = 0;
    var offset = 0;
    var segmentsComplete = true;
    final collectedSegments = <TranscriptSegment>[];
    while (true) {
      final chunk = await nextChunk();
      if (chunk == null || chunk.isEmpty) break;
      totalChunks++;
      await verify();
      try {
        final payload = await buildWavMultipartBounded(chunk, fields);
        final request = inference.buildBatchFromMultipart(
          profile,
          bundle,
          boundary: payload.boundary,
          bodyBytes: payload.bodyBytes,
          priority: AsrRequestPriority.offline,
        );
        final response = await _httpClient.sendWithRetry(
          request,
          policy: _retryPolicy,
          timeout: requestTimeout(chunk.length),
          abort: abort,
          shouldStop: () => callbacks.isCancelled() || abort.isAborted,
          onRetry: (error, nextAttempt, delay) {
            log(
              '[ASR] local engine chunk retry $nextAttempt '
              'kind=${error.kind.name} '
              'status=${error.statusCode ?? "-"} '
              'waitMs=${delay.inMilliseconds}',
            );
          },
        );
        final reply = _parseAsrReply(inference, response);
        if (reply.truncated) {
          emitNotice('settingsAsrLocalTruncatedNotice');
        }
        final replyNotice = reply.notice;
        if (replyNotice != null) emitNotice(replyNotice);
        final part = reply.text;
        final rawSegments = reply.segments;
        final offsetMs = (offset * 1000) ~/ 32000;
        final shifted = <TranscriptSegment>[];
        for (final segment in rawSegments) {
          final start = segment.startMs + offsetMs;
          final end = segment.endMs + offsetMs;
          if (start < 0 || end < start) continue;
          shifted.add(
            TranscriptSegment(startMs: start, endMs: end, text: segment.text),
          );
        }
        if (part.trim().isNotEmpty) hasRealText = true;
        text = joinAsrText(text, part);
        if (shifted.isNotEmpty) {
          collectedSegments.addAll(shifted);
        } else if (part.trim().isNotEmpty) {
          segmentsComplete = false;
        }
      } on AsrRequestCancelledException {
        rethrow;
      } on AsrProviderException catch (error) {
        throwIfCancelled();
        failedSegments++;
        lastFailureKey = error.error.userMessageKey;
        lastFailureMessage = null;
        segmentsComplete = false;
        text = joinAsrText(text, failedMarker);
        log(
          '[ASR] local engine chunk failed; marked and continuing '
          'kind=${error.error.kind.name} '
          'code=${sanitizeAsrProviderCode(error.error.providerCode) ?? "-"}',
        );
      } on AsrTransportException catch (error) {
        throwIfCancelled();
        failedSegments++;
        lastFailureMessage = error.message;
        lastFailureKey = null;
        segmentsComplete = false;
        text = joinAsrText(text, failedMarker);
        log(
          '[ASR] local engine chunk failed; marked and continuing: '
          '${redactAsrSecretText(error.message, secrets: redactionSecrets)}',
        );
      }
      offset += chunk.length;
      completed += chunk.length;
      callbacks.onProgress(progress(completed, totalBytes));
    }
    await verify();
    if (failedSegments > 0 &&
        (failedSegments == totalChunks || !hasRealText)) {
      if (lastFailureKey != null) {
        failWithKey(lastFailureKey);
      }
      if (lastFailureMessage != null) {
        failWithMessage(lastFailureMessage);
      }
      failWithKey(AsrErrorKeys.unknown);
    }
    if (failedSegments > 0) emitNotice(partialNoticeKey);
    if (segmentsComplete && collectedSegments.isNotEmpty) {
      callbacks.onSegments?.call(collectedSegments);
    }
    return text;
  }
}
