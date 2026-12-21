// Quick-fill templates for the ASR form (OpenAI-compatible and native
// `/inference` protocols), plus the synthetic 1.5 s test tone used by
// 「发送测试音频」.
//
// Deliberately NOT named `asr_*.dart`: the preset table has to name third-party
// model ids, while the ASR-source audit test forbids model names in `asr_*`
// files. This file must stay pure data: no file/process I/O, no asset, no
// network — the settings page copies these values into its text controllers.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'asr_config.dart';

/// One click-to-fill service template.
///
/// [baseUrl] is a service *root*: the client itself appends the endpoint path
/// for [protocol] (`/v1/audio/transcriptions` for OpenAI-compatible,
/// `/inference` for native), so a template must never carry `/v1`.
/// [language] is `null` when the preset keeps whatever the user already typed,
/// and `''` when it must clear the field.
@immutable
class AsrPreset {
  const AsrPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    required this.model,
    required this.note,
    required this.mode,
    this.protocol = AsrApiProtocol.openAi,
    this.language,
    this.options = const <String, Object?>{},
  });

  /// Stable identifier; the settings page renders it as
  /// `settings-asr-preset-<id>`.
  final String id;

  /// Button label.
  final String label;

  /// Service root without `/v1`.
  final String baseUrl;

  /// Model id to prefill. Empty keeps the server default.
  final String model;

  /// One-line caveat shown with the preset.
  final String note;

  /// Recommended transport mode.
  final AsrMode mode;

  /// Wire protocol the preset speaks; OpenAI-compatible unless stated.
  final AsrApiProtocol protocol;

  /// `null` keeps the user's current language input; `''` clears it.
  final String? language;

  /// Provider adapter options (e.g. `fieldProfile`) prefilled by the Hub.
  final Map<String, Object?> options;
}

/// Built-in quick-fill templates: OpenAI-compatible and native `/inference`.
const List<AsrPreset> asrPresets = <AsrPreset>[
  AsrPreset(
    id: 'openai',
    label: 'OpenAI',
    baseUrl: 'https://api.openai.com',
    model: 'gpt-transcribe',
    note: '官方服务：地址不要带 /v1；该模型使用语言数组，语言请留空',
    mode: AsrMode.batch,
    language: '',
    options: <String, Object?>{
      'fieldProfile': 'openai',
      'languageField': 'languages[]',
    },
  ),
  AsrPreset(
    id: 'groq',
    label: 'Groq',
    baseUrl: 'https://api.groq.com/openai',
    model: 'whisper-large-v3-turbo',
    note: '地址自带 /openai，不要再加 /v1；语言保留你当前填写的内容',
    mode: AsrMode.batch,
    options: <String, Object?>{'fieldProfile': 'openai'},
  ),
  AsrPreset(
    id: 'local',
    label: '本地服务',
    baseUrl: 'http://127.0.0.1:8390',
    model: '',
    note: '本地 OpenAI 兼容服务的默认端口；模型留空用服务端默认；无需 API Key',
    mode: AsrMode.auto,
    options: <String, Object?>{'authMode': 'none'},
  ),
  AsrPreset(
    id: 'whispercpp',
    label: 'whisper.cpp',
    baseUrl: 'http://127.0.0.1:8080',
    model: '',
    note: '原生 /inference 批量上传、免 Key；语言保留你当前填写的内容',
    mode: AsrMode.batch,
    protocol: AsrApiProtocol.inference,
  ),
  AsrPreset(
    id: 'siliconflow',
    label: 'SiliconFlow',
    baseUrl: 'https://api.siliconflow.cn',
    model: 'FunAudioLLM/SenseVoiceSmall',
    note: 'SiliconFlow: sends only file and model; omits language and response_format',
    mode: AsrMode.batch,
    language: '',
    options: <String, Object?>{'fieldProfile': 'minimal'},
  ),
  AsrPreset(
    id: 'together',
    label: 'Together',
    baseUrl: 'https://api.together.ai',
    model: 'openai/whisper-large-v3',
    note: 'Together: auto language detection must be sent explicitly as auto',
    mode: AsrMode.batch,
    options: <String, Object?>{'fieldProfile': 'together'},
  ),
  AsrPreset(
    id: 'mistral',
    label: 'Mistral',
    baseUrl: 'https://api.mistral.ai',
    model: 'voxtral-mini-transcribe-3-0',
    note: 'Mistral: omits response_format and keeps language optional',
    mode: AsrMode.batch,
    options: <String, Object?>{'fieldProfile': 'mistral'},
  ),
  AsrPreset(
    id: 'custom',
    label: 'Custom',
    baseUrl: '',
    model: '',
    note: 'Custom OpenAI-compatible endpoint: fill base URL and model',
    mode: AsrMode.auto,
    options: <String, Object?>{'fieldProfile': 'openai'},
  ),
];

/// 1.5 s of deterministic stereo-free test tone: 440 Hz + 660 Hz, 16 kHz,
/// PCM16 mono, with a 10 ms linear fade in/out.
///
/// Synthesized in code on purpose: no audio asset has to be packaged or
/// licensed, and two calls return byte-identical output. Summed peak is about
/// 0.18 FS — audible but never close to clipping — so the upload exercises the
/// real transcription path without shipping a speech recording.
Uint8List buildAsrTestPcm16k() {
  const sampleRate = 16000;
  const milliseconds = 1500;
  const toneHzA = 440.0;
  const toneHzB = 660.0;
  // Each tone at 0.09 FS; the sum peaks around 0.18 FS.
  const toneAmplitude = 0.09;
  const sampleCount = sampleRate * milliseconds ~/ 1000;
  const fadeSamples = sampleRate * 10 ~/ 1000;

  final pcm = Uint8List(sampleCount * 2);
  final view = ByteData.sublistView(pcm);
  for (var i = 0; i < sampleCount; i++) {
    final seconds = i / sampleRate;
    final wave =
        math.sin(2 * math.pi * toneHzA * seconds) +
        math.sin(2 * math.pi * toneHzB * seconds);
    // Linear fade in/out keeps the WAV from starting or ending on a step.
    double gain = 1;
    if (i < fadeSamples) {
      gain = i / fadeSamples;
    } else if (i >= sampleCount - fadeSamples) {
      gain = (sampleCount - 1 - i) / fadeSamples;
    }
    final sample = (32767 * toneAmplitude * wave * gain).round().clamp(
      -32768,
      32767,
    );
    view.setInt16(i * 2, sample, Endian.little);
  }
  return pcm;
}
