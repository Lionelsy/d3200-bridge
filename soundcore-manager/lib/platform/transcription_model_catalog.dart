// Pure-data catalog of downloadable local transcription models.
//
// Every model is an OSI-licensed GGUF weight file pinned by exact byte size
// and SHA-256. This file must stay data-only: no file, process or network I/O.
// Model names, checksums and licenses live only here; localized UI copy lives
// in the ARB catalogs and refers to these entries by id.
import 'package:flutter/foundation.dart';

/// Transport kind for one download source.
enum TranscriptionModelSourceKind { huggingFace, modelScope, customMirror }

/// One transport source for a model file.
///
/// All sources are only transport channels: the downloaded bytes are always
/// verified against the pinned size and SHA-256 from [TranscriptionModel].
@immutable
class TranscriptionModelSource {
  const TranscriptionModelSource._({
    required this.kind,
    required this.repo,
    required this.path,
    required this.revision,
    required this.baseUrl,
    required this.customUrl,
  });

  /// Official Hugging Face direct URL:
  /// `<baseUrl>/<repo>/resolve/<revision>/<path>`.
  ///
  /// The default [baseUrl] is `https://huggingface.co`; a custom origin is
  /// only useful for tests against a loopback server.
  const TranscriptionModelSource.huggingFace({
    required String repo,
    required String path,
    String baseUrl = 'https://huggingface.co',
  }) : this._(
         kind: TranscriptionModelSourceKind.huggingFace,
         repo: repo,
         path: path,
         revision: 'main',
         baseUrl: baseUrl,
         customUrl: null,
       );

  /// ModelScope URL form:
  /// `<baseUrl>/models/<repo>/resolve/<revision>/<path>`.
  const TranscriptionModelSource.modelScope({
    required String repo,
    required String path,
    String revision = 'master',
    String baseUrl = 'https://modelscope.cn',
  }) : this._(
         kind: TranscriptionModelSourceKind.modelScope,
         repo: repo,
         path: path,
         revision: revision,
         baseUrl: baseUrl,
         customUrl: null,
       );

  /// User-supplied mirror URL. Callers must validate it as a complete
  /// `http`/`https` URL before wiring it into a download.
  const TranscriptionModelSource.custom({required String url})
    : this._(
        kind: TranscriptionModelSourceKind.customMirror,
        repo: '',
        path: '',
        revision: '',
        baseUrl: '',
        customUrl: url,
      );

  final TranscriptionModelSourceKind kind;

  /// Repository path such as `org/repo`; empty for custom mirrors.
  final String repo;

  /// File path inside [repo]; empty for custom mirrors.
  final String path;

  /// Branch/tag revision for repository sources.
  final String revision;

  /// Origin used to build a repository URL.
  final String baseUrl;

  /// Complete URL for a custom mirror, otherwise null.
  final String? customUrl;

  String get _origin {
    var origin = baseUrl;
    while (origin.length > 1 && origin.endsWith('/')) {
      origin = origin.substring(0, origin.length - 1);
    }
    return origin;
  }

  /// Complete download URL for this source.
  String get url {
    switch (kind) {
      case TranscriptionModelSourceKind.huggingFace:
        return '$_origin/$repo/resolve/$revision/$path';
      case TranscriptionModelSourceKind.modelScope:
        return '$_origin/models/$repo/resolve/$revision/$path';
      case TranscriptionModelSourceKind.customMirror:
        return customUrl ?? '';
    }
  }

  /// Parsed download URI.
  Uri get uri => Uri.parse(url);
}

/// One catalog model.
@immutable
class TranscriptionModel {
  const TranscriptionModel({
    required this.id,
    required this.displayName,
    required this.family,
    required this.quant,
    required this.fileName,
    required this.bytes,
    required this.sha256,
    required this.license,
    required this.languages,
    required this.minRamMb,
    required this.tier,
    required this.recommended,
    required this.sources,
  });

  /// Stable catalog id used in profile options and on disk.
  final String id;

  /// Product-facing model name (data, not localized copy).
  final String displayName;

  /// Model family identifier, e.g. `whisper` or `qwen3-asr`.
  final String family;

  /// Quantization label, e.g. `Q4_K_M`.
  final String quant;

  /// Exact GGUF file name on disk.
  final String fileName;

  /// Exact pinned file size in bytes.
  final int bytes;

  /// Exact pinned lowercase hex SHA-256 of the file.
  final String sha256;

  /// Weight license identifier (SPDX expression).
  final String license;

  /// Short human-readable language coverage note (data, not localized copy).
  final String languages;

  /// Conservative minimum free memory estimate in MiB.
  final int minRamMb;

  /// Catalog tier label, e.g. `lightweight` or `flagship`.
  final String tier;

  /// Whether this entry is the default recommended model.
  final bool recommended;

  /// Ordered transport sources for this model file.
  final List<TranscriptionModelSource> sources;

  /// Download URLs in source order.
  List<String> get sourceUrls => <String>[
    for (final source in sources) source.url,
  ];
}

/// The four curated, OSI-licensed local transcription models.
abstract final class TranscriptionModelCatalog {
  /// Version recorded in each `manifest.json` as `catalogVersion`.
  static const String catalogVersion = '1';

  /// Default model id for the built-in local engine profile.
  static const String defaultModelId = 'qwen3-asr-0.6b-q4km';

  /// All catalog entries in display order.
  static const List<TranscriptionModel> models = <TranscriptionModel>[
    TranscriptionModel(
      id: 'whisper-base-q8_0',
      displayName: 'Whisper base',
      family: 'whisper',
      quant: 'Q8_0',
      fileName: 'whisper-base-Q8_0.gguf',
      bytes: 84962880,
      sha256:
          '81c069428bc8a24551a8169cf31cf09bcfd9d4cf50389ae281323c9aa9648c81',
      license: 'Apache-2.0',
      languages: '99 languages',
      minRamMb: 512,
      tier: 'lightweight',
      recommended: false,
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'handy-computer/whisper-base-gguf',
          path: 'whisper-base-Q8_0.gguf',
        ),
      ],
    ),
    TranscriptionModel(
      id: 'qwen3-asr-0.6b-q4km',
      displayName: 'Qwen3-ASR-0.6B',
      family: 'qwen3-asr',
      quant: 'Q4_K_M',
      fileName: 'Qwen3-ASR-0.6B-Q4_K_M.gguf',
      bytes: 589560480,
      sha256:
          '5b58f32a58ffa2c8783e0b0963485623e286e6272d953dfc9e28bc3447dee0c0',
      license: 'Apache-2.0',
      languages: '30 languages + 22 Chinese dialects',
      minRamMb: 1024,
      tier: 'default',
      recommended: true,
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'handy-computer/Qwen3-ASR-0.6B-gguf',
          path: 'Qwen3-ASR-0.6B-Q4_K_M.gguf',
        ),
      ],
    ),
    TranscriptionModel(
      id: 'qwen3-asr-1.7b-q4km',
      displayName: 'Qwen3-ASR-1.7B',
      family: 'qwen3-asr',
      quant: 'Q4_K_M',
      fileName: 'Qwen3-ASR-1.7B-Q4_K_M.gguf',
      bytes: 1319830496,
      sha256:
          'b7afe3674f653fa84f712ed2440353c6e7cf7f93697fef76b05a26538b24844e',
      license: 'Apache-2.0',
      languages: '30 languages + 22 Chinese dialects',
      minRamMb: 3072,
      tier: 'flagship',
      recommended: false,
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'handy-computer/Qwen3-ASR-1.7B-gguf',
          path: 'Qwen3-ASR-1.7B-Q4_K_M.gguf',
        ),
      ],
    ),
    TranscriptionModel(
      id: 'whisper-large-v3-turbo-q5km',
      displayName: 'Whisper large-v3-turbo',
      family: 'whisper',
      quant: 'Q5_K_M',
      fileName: 'whisper-large-v3-turbo-Q5_K_M.gguf',
      bytes: 619628096,
      sha256:
          '06fc9923c09fb3ae878ea12c34d1be3ed18fad039ab14b4b045c7b6c40af56b2',
      license: 'MIT',
      languages: '99 languages',
      minRamMb: 2048,
      tier: 'multilingual',
      recommended: false,
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'handy-computer/whisper-large-v3-turbo-gguf',
          path: 'whisper-large-v3-turbo-Q5_K_M.gguf',
        ),
      ],
    ),
  ];

  /// Looks up a model by id, or returns null when the id is unknown.
  static TranscriptionModel? byId(String id) {
    for (final model in models) {
      if (model.id == id) return model;
    }
    return null;
  }
}
