// Pure-data provider catalog for profile presets.
//
// Deliberately NOT named `asr_*.dart`: model ids from third-party providers
// live here (and in transcription_presets.dart) while the ASR source audit
// forbids model names inside `asr_*` / `lib/platform/asr_service/` files.
// Keep this file data-only: no file/process I/O and no network access.
import 'package:flutter/foundation.dart';

import 'asr_config.dart';

/// One provider preset shown in the Hub's "Add service" picker and used to
/// prefill a new profile editor.
@immutable
class AsrProviderCatalogEntry {
  const AsrProviderCatalogEntry({
    required this.id,
    required this.providerId,
    required this.label,
    this.baseUrl = '',
    this.model = '',
    this.note = '',
    this.mode = AsrMode.auto,
    this.protocol = AsrApiProtocol.openAi,
    this.language,
    this.options = const <String, Object?>{},
    this.privacyUrl,
  });

  /// Stable preset id (`settings-asr-preset-<id>`).
  final String id;

  /// Registered adapter id (`openAi`, `doubaoStream`, `xfyunIat`, ...).
  final String providerId;

  /// ASCII fallback label; the Hub localizes by provider/preset key.
  final String label;

  /// Service root without `/v1`; empty means provider default endpoint.
  final String baseUrl;

  /// Model id to prefill; empty lets the provider default apply.
  final String model;

  /// One-line ASCII note (never rendered as localized user copy).
  final String note;

  /// Recommended transport mode.
  final AsrMode mode;

  /// Legacy wire protocol; meaningful for OpenAI-compatible / inference only.
  final AsrApiProtocol protocol;

  /// `null` keeps existing language; `''` clears it.
  final String? language;

  /// Adapter options prefilled in the profile editor (e.g. `fieldProfile`).
  final Map<String, Object?> options;

  /// Provider privacy policy link (checked before public release).
  final String? privacyUrl;
}

/// Complete preset catalog: OpenAI-compatible providers, local services and
/// the Tier-1 cloud providers (Volcengine Doubao, iFlytek IAT / LFASR).
const List<AsrProviderCatalogEntry> transcriptionProviderCatalog =
    <AsrProviderCatalogEntry>[
      AsrProviderCatalogEntry(
        id: 'openai',
        providerId: 'openAi',
        label: 'OpenAI',
        baseUrl: 'https://api.openai.com',
        model: 'gpt-transcribe',
        note: 'Official OpenAI endpoint; gpt-transcribe takes languages[] and json only.',
        mode: AsrMode.batch,
        language: '',
        options: <String, Object?>{
          'fieldProfile': 'openai',
          'languageField': 'languages[]',
        },
        privacyUrl: 'https://openai.com/policies/privacy-policy',
      ),
      AsrProviderCatalogEntry(
        id: 'groq',
        providerId: 'openAi',
        label: 'Groq',
        baseUrl: 'https://api.groq.com/openai',
        model: 'whisper-large-v3-turbo',
        note: 'Groq OpenAI-compatible root already includes /openai.',
        mode: AsrMode.batch,
        options: <String, Object?>{'fieldProfile': 'openai'},
        privacyUrl: 'https://groq.com/privacy-policy',
      ),
      AsrProviderCatalogEntry(
        id: 'siliconflow',
        providerId: 'openAi',
        label: 'SiliconFlow',
        baseUrl: 'https://api.siliconflow.cn',
        model: 'FunAudioLLM/SenseVoiceSmall',
        note: 'Sends only file and model; language and response_format are omitted.',
        mode: AsrMode.batch,
        language: '',
        options: <String, Object?>{'fieldProfile': 'minimal'},
        privacyUrl: 'https://siliconflow.cn/privacy-policy',
      ),
      AsrProviderCatalogEntry(
        id: 'together',
        providerId: 'openAi',
        label: 'Together',
        baseUrl: 'https://api.together.ai',
        model: 'openai/whisper-large-v3',
        note: 'Auto language detection must be sent explicitly as auto.',
        mode: AsrMode.batch,
        options: <String, Object?>{'fieldProfile': 'together'},
        privacyUrl: 'https://www.together.ai/privacy',
      ),
      AsrProviderCatalogEntry(
        id: 'mistral',
        providerId: 'openAi',
        label: 'Mistral',
        baseUrl: 'https://api.mistral.ai',
        model: 'voxtral-mini-transcribe-3-0',
        note: 'Mistral omits response_format.',
        mode: AsrMode.batch,
        options: <String, Object?>{'fieldProfile': 'mistral'},
        privacyUrl: 'https://mistral.ai/terms#privacy-policy',
      ),
      AsrProviderCatalogEntry(
        id: 'custom',
        providerId: 'openAi',
        label: 'Custom',
        note: 'Custom OpenAI-compatible endpoint; fill base URL and model.',
        mode: AsrMode.auto,
        options: <String, Object?>{'fieldProfile': 'openai'},
      ),
      AsrProviderCatalogEntry(
        id: 'local',
        providerId: 'openAi',
        label: 'Local service',
        baseUrl: 'http://127.0.0.1:8390',
        note: 'Local OpenAI-compatible service on the default port.',
        mode: AsrMode.auto,
        options: <String, Object?>{'authMode': 'none'},
      ),
      AsrProviderCatalogEntry(
        id: 'whispercpp',
        providerId: 'inference',
        label: 'whisper.cpp',
        baseUrl: 'http://127.0.0.1:8080',
        note: 'Native /inference batch endpoint; no key required.',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.inference,
      ),
      AsrProviderCatalogEntry(
        id: 'doubao',
        providerId: 'doubaoStream',
        label: 'Volcengine Doubao',
        note: 'Binary streaming WebSocket; resource id defaults to volc.seedasr.sauc.duration.',
        mode: AsrMode.stream,
        options: <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
        privacyUrl: 'https://www.volcengine.com/docs/6561/1354868',
      ),
      AsrProviderCatalogEntry(
        id: 'xfyunIat',
        providerId: 'xfyunIat',
        label: 'iFlytek Dictation',
        note: 'WebSocket dictation with 60 s session rotation; needs App ID, key and secret.',
        mode: AsrMode.stream,
        privacyUrl: 'https://www.xfyun.cn/doc/policy/privacy.html',
      ),
      AsrProviderCatalogEntry(
        id: 'xfyunLfasr',
        providerId: 'xfyunLfasr',
        label: 'iFlytek File Transcription',
        note: 'Long-file upload and polling; auto uses IAT for files up to 55 s.',
        mode: AsrMode.batch,
        options: <String, Object?>{'fileMode': 'auto'},
        privacyUrl: 'https://www.xfyun.cn/doc/policy/privacy.html',
      ),
      AsrProviderCatalogEntry(
        id: 'xfyunRtasr',
        providerId: 'xfyunRtasr',
        label: 'iFlytek Realtime',
        note: 'Raw PCM WebSocket with URL signing; no single-session duration cap.',
        mode: AsrMode.stream,
        privacyUrl: 'https://www.xfyun.cn/doc/policy/privacy.html',
      ),
      AsrProviderCatalogEntry(
        id: 'dashscopeParaformer',
        providerId: 'dashscopeParaformer',
        label: 'Alibaba DashScope Realtime',
        baseUrl: '',
        model: 'paraformer-realtime-v2',
        note: 'Workspace-specific WebSocket URL is required; fill the workspace Base URL.',
        mode: AsrMode.stream,
        privacyUrl: 'https://www.aliyun.com/privacy',
      ),
      AsrProviderCatalogEntry(
        id: 'dashscopeQwenAsr',
        providerId: 'dashscopeQwenAsr',
        label: 'Alibaba DashScope Batch',
        baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
        model: 'qwen3-asr-flash',
        note: 'OpenAI-compatible chat completions with base64 audio; chunks stay under five minutes.',
        mode: AsrMode.batch,
        privacyUrl: 'https://www.aliyun.com/privacy',
      ),
      AsrProviderCatalogEntry(
        id: 'deepgramNova',
        providerId: 'deepgramNova',
        label: 'Deepgram',
        model: 'nova-3',
        language: 'zh-CN',
        note: 'WebSocket streaming with raw PCM; no mainland China endpoint.',
        mode: AsrMode.stream,
        privacyUrl: 'https://deepgram.com/privacy',
      ),
      AsrProviderCatalogEntry(
        id: 'elevenLabsScribe',
        providerId: 'elevenLabsScribe',
        label: 'ElevenLabs',
        baseUrl: 'https://api.elevenlabs.io',
        model: 'scribe_v3',
        note: 'Multipart batch upload with required model id; large file support.',
        mode: AsrMode.batch,
        privacyUrl: 'https://elevenlabs.io/privacy-policy',
      ),
      AsrProviderCatalogEntry(
        id: 'togetherRealtime',
        providerId: 'togetherRealtime',
        label: 'Together Realtime',
        note: 'OpenAI Realtime-compatible events; fill the model available to your account.',
        mode: AsrMode.stream,
        privacyUrl: 'https://www.together.ai/privacy',
      ),
    ];

/// Alias with the shorter catalog name used by UI/tests.
const List<AsrProviderCatalogEntry> asrProviderPresets =
    transcriptionProviderCatalog;

/// Lookup by preset id, or null when unknown.
AsrProviderCatalogEntry? findAsrProviderPreset(String id) {
  for (final entry in transcriptionProviderCatalog) {
    if (entry.id == id) return entry;
  }
  return null;
}
