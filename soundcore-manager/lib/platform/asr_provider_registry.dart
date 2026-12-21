import 'asr_profile.dart';
import 'asr_provider_adapter.dart';
import 'asr_service/adapters/dashscope_paraformer_adapter.dart';
import 'asr_service/adapters/dashscope_qwen_adapter.dart';
import 'asr_service/adapters/deepgram_nova_adapter.dart';
import 'asr_service/adapters/doubao_adapter.dart';
import 'asr_service/adapters/elevenlabs_scribe_adapter.dart';
import 'asr_service/adapters/inference_adapter.dart';
import 'asr_service/adapters/openai_adapter.dart';
import 'asr_service/adapters/together_realtime_adapter.dart';
import 'asr_service/adapters/xfyun_iat_adapter.dart';
import 'asr_service/adapters/xfyun_lfasr_adapter.dart';
import 'asr_service/adapters/xfyun_rtasr_adapter.dart';

/// Registry of built-in provider adapters keyed by persistent provider id.
///
/// Adapters are stateless singletons; later provider tiers register here
/// without touching the service/UI layers.
class AsrProviderRegistry {
  AsrProviderRegistry._();

  static final Map<String, AsrProviderAdapter> _adapters =
      <String, AsrProviderAdapter>{
        AsrProviderIds.openAi: const AsrOpenAiAdapter(),
        AsrProviderIds.inference: const AsrInferenceAdapter(),
        AsrProviderIds.doubaoStream: const AsrDoubaoAdapter(),
        AsrProviderIds.xfyunIat: const AsrXfyunIatAdapter(),
        AsrProviderIds.xfyunLfasr: const AsrXfyunLfasrAdapter(),
        AsrProviderIds.xfyunRtasr: const AsrXfyunRtasrAdapter(),
        AsrProviderIds.dashscopeParaformer:
            const AsrDashscopeParaformerAdapter(),
        AsrProviderIds.dashscopeQwenAsr: const AsrDashscopeQwenAsrAdapter(),
        AsrProviderIds.deepgramNova: const AsrDeepgramNovaAdapter(),
        AsrProviderIds.elevenLabsScribe: const AsrElevenLabsScribeAdapter(),
        AsrProviderIds.togetherRealtime: const AsrTogetherRealtimeAdapter(),
      };

  static List<AsrProviderAdapter> get all =>
      List<AsrProviderAdapter>.unmodifiable(_adapters.values);

  static AsrProviderAdapter? byId(String id) => _adapters[id];

  static AsrProviderAdapter? adapterFor(String id) => _adapters[id];

  static AsrProviderAdapter requireAdapter(String id) {
    final adapter = _adapters[id];
    if (adapter == null) {
      throw AsrProviderException(
        AsrProviderError(
          kind: AsrProviderErrorKind.invalidRequest,
          providerCode: id,
          userMessageKey: AsrErrorKeys.providerNotConfigured,
        ),
      );
    }
    return adapter;
  }

  /// Test seam for custom/fake adapters; production never needs this.
  static void register(AsrProviderAdapter adapter) {
    _adapters[adapter.id] = adapter;
  }

  /// Restores the built-in adapter baseline (used by tests).
  static void resetBuiltIns() {
    _adapters
      ..clear()
      ..[AsrProviderIds.openAi] = const AsrOpenAiAdapter()
      ..[AsrProviderIds.inference] = const AsrInferenceAdapter()
      ..[AsrProviderIds.doubaoStream] = const AsrDoubaoAdapter()
      ..[AsrProviderIds.xfyunIat] = const AsrXfyunIatAdapter()
      ..[AsrProviderIds.xfyunLfasr] = const AsrXfyunLfasrAdapter()
      ..[AsrProviderIds.xfyunRtasr] = const AsrXfyunRtasrAdapter()
      ..[AsrProviderIds.dashscopeParaformer] =
          const AsrDashscopeParaformerAdapter()
      ..[AsrProviderIds.dashscopeQwenAsr] = const AsrDashscopeQwenAsrAdapter()
      ..[AsrProviderIds.deepgramNova] = const AsrDeepgramNovaAdapter()
      ..[AsrProviderIds.elevenLabsScribe] = const AsrElevenLabsScribeAdapter()
      ..[AsrProviderIds.togetherRealtime] = const AsrTogetherRealtimeAdapter();
  }
}
