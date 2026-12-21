part of '../asr_service.dart';

/// Profile-backed local file transcription for the Track D cloud adapters.
///
/// The controller decodes the local file once into 16 kHz PCM and invokes this
/// runner. Each provider keeps its own file strategy:
/// * Doubao streams ≤10 minute silence-split fast-push segments; failure maps
///   to an actionable realtime-only hint;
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
  ) async {
    final l = AppL10n.current;
    final timeout = Duration(milliseconds: profile.timeoutMs);

    void throwIfCancelled() {
      if (callbacks.isCancelled()) {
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
      final safe = redactAsrSecretText(message, secrets: bundle.values);
      throw AsrLocalProfileException(
        extra == null || extra.isEmpty ? safe : '$safe\n$extra',
      );
    }

    double progress(int done, int total) =>
        total <= 0 ? 1 : (done / total).clamp(0.0, 1.0).toDouble();

    if (pcm16k.isEmpty) {
      await verify();
      return '';
    }

    switch (profile.provider) {
      case AsrProviderIds.doubaoStream:
        final AsrDoubaoAdapter doubao = adapter is AsrDoubaoAdapter
            ? adapter
            : const AsrDoubaoAdapter();
        final segments = AsrDoubaoAdapter.splitFastPushPcm16k(pcm16k);
        var text = '';
        var completed = 0;
        callbacks.onProgress(0);
        for (final segment in segments) {
          await verify();
          try {
            final part = await doubao.transcribePcm16k(
              profile,
              bundle,
              segment,
              timeout: timeout,
            );
            text = joinAsrText(text, part);
          } on AsrProviderException catch (error) {
            failWithKey(
              error.error.userMessageKey,
              extra: l.settingsAsrErrorFileRealtimeOnly,
            );
          } on AsrTransportException catch (error) {
            failWithMessage(
              error.message,
              extra: l.settingsAsrErrorFileRealtimeOnly,
            );
          }
          completed += segment.length;
          callbacks.onProgress(progress(completed, pcm16k.length));
        }
        await verify();
        return text;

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
            );
            text = joinAsrText(text, part);
          } on AsrProviderException catch (error) {
            failWithKey(error.error.userMessageKey);
          } on AsrTransportException catch (error) {
            failWithMessage(error.message);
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
          );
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
        if (adapter.capabilities.supportsBatch) {
          await verify();
          final request = adapter.buildBatch(
            profile,
            bundle,
            wav16k: buildWav16k(pcm16k),
          );
          try {
            final response = await _httpClient.send(
              request,
              timeout: timeout,
            );
            final result = adapter.parseBatchResponse(
              response.statusCode,
              response.headers,
              response.text,
            );
            callbacks.onProgress(1);
            await verify();
            return result;
          } on AsrProviderException catch (error) {
            failWithKey(error.error.userMessageKey);
          } on AsrTransportException catch (error) {
            failWithMessage(error.message);
          }
        }
        failWithKey(AsrErrorKeys.providerNotConfigured);
    }
  }
}
