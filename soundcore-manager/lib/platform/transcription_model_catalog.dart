// Pure-data catalog of downloadable local transcription models.
//
// Every model is an OSI-licensed MLX model directory pinned to a full commit
// revision, with every runtime file pinned by exact byte size and SHA-256.
// This file must stay data-only: no file, process or network I/O.
// Model names, checksums and licenses live only here; localized UI copy lives
// in the ARB catalogs and refers to these entries by id.
import 'package:flutter/foundation.dart';

/// Transport kind for one download source.
enum TranscriptionModelSourceKind { huggingFace, modelScope, customMirror }

/// User-selectable download source preference for local models.
///
/// [wireName] is the stable ASCII value persisted in `AsrProfile.options`.
enum TranscriptionModelDownloadSource {
  auto('auto'),
  modelScope('modelscope'),
  huggingFace('huggingface'),
  customMirror('mirror');

  const TranscriptionModelDownloadSource(this.wireName);

  final String wireName;

  static TranscriptionModelDownloadSource parse(Object? raw) {
    if (raw is String) {
      final normalized = raw.trim().toLowerCase();
      for (final value in values) {
        if (value.wireName == normalized) return value;
      }
    }
    return TranscriptionModelDownloadSource.auto;
  }
}

/// One transport source for a model directory.
///
/// All sources are only transport channels: the downloaded bytes are always
/// verified against the pinned size and SHA-256 from [TranscriptionModelFile].
/// Repository sources always resolve a file path under the pinned [revision];
/// a custom mirror is a root URL joined with the relative file path.
@immutable
class TranscriptionModelSource {
  const TranscriptionModelSource._({
    required this.kind,
    required this.repo,
    required this.revision,
    required this.path,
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
    required String revision,
    String path = '',
    String baseUrl = 'https://huggingface.co',
  }) : this._(
         kind: TranscriptionModelSourceKind.huggingFace,
         repo: repo,
         revision: revision,
         path: path,
         baseUrl: baseUrl,
         customUrl: null,
       );

  /// ModelScope URL form:
  /// `<baseUrl>/models/<repo>/resolve/<revision>/<path>`.
  const TranscriptionModelSource.modelScope({
    required String repo,
    required String revision,
    String path = '',
    String baseUrl = 'https://modelscope.cn',
  }) : this._(
         kind: TranscriptionModelSourceKind.modelScope,
         repo: repo,
         revision: revision,
         path: path,
         baseUrl: baseUrl,
         customUrl: null,
       );

  /// User-supplied mirror root URL. Callers must validate it as a complete
  /// `http`/`https` URL before wiring it into a download; each file path is
  /// appended to the root.
  const TranscriptionModelSource.custom({
    required String url,
    String path = '',
  }) : this._(
         kind: TranscriptionModelSourceKind.customMirror,
         repo: '',
         revision: '',
         path: path,
         baseUrl: '',
         customUrl: url,
       );

  final TranscriptionModelSourceKind kind;

  /// Repository path such as `org/repo`; empty for custom mirrors.
  final String repo;

  /// Pinned commit revision for repository sources; empty for custom mirrors.
  final String revision;

  /// Optional relative file path for single-file URL construction.
  ///
  /// Multi-file models use [urlFor] with each [TranscriptionModelFile.path].
  final String path;

  /// Origin used to build a repository URL.
  final String baseUrl;

  /// Mirror root URL for a custom mirror, otherwise null.
  final String? customUrl;

  String get _origin {
    var origin = baseUrl;
    while (origin.length > 1 && origin.endsWith('/')) {
      origin = origin.substring(0, origin.length - 1);
    }
    return origin;
  }

  /// Complete download URL for [relativePath].
  String urlFor(String relativePath) {
    switch (kind) {
      case TranscriptionModelSourceKind.huggingFace:
        return '$_origin/$repo/resolve/$revision/$relativePath';
      case TranscriptionModelSourceKind.modelScope:
        return '$_origin/models/$repo/resolve/$revision/$relativePath';
      case TranscriptionModelSourceKind.customMirror:
        return _mirrorUrlFor(relativePath);
    }
  }

  /// Complete download URL for [path].
  String get url => urlFor(path);

  /// Parsed download URI.
  Uri get uri => Uri.parse(url);

  String _mirrorUrlFor(String relativePath) {
    final base = customUrl ?? '';
    if (relativePath.isEmpty) return base;
    final parsed = Uri.tryParse(base);
    if (parsed == null || parsed.scheme.isEmpty) {
      final trimmed = base.endsWith('/')
          ? base.substring(0, base.length - 1)
          : base;
      return '$trimmed/$relativePath';
    }
    final basePath = parsed.path;
    final prefix = basePath.isEmpty || basePath.endsWith('/')
        ? basePath
        : '$basePath/';
    return parsed.replace(path: '$prefix$relativePath').toString();
  }
}

/// One pinned file inside a multi-file model directory.
@immutable
class TranscriptionModelFile {
  const TranscriptionModelFile({
    required this.path,
    required this.bytes,
    required this.sha256,
    required this.required,
  });

  /// Relative path inside the model directory, `/`-separated.
  final String path;

  /// Exact pinned file size in bytes.
  final int bytes;

  /// Exact pinned lowercase hex SHA-256 of the file.
  final String sha256;

  /// Whether the file is required for the model directory to be usable.
  final bool required;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptionModelFile &&
          other.path == path &&
          other.bytes == bytes &&
          other.sha256 == sha256 &&
          other.required == required;

  @override
  int get hashCode => Object.hash(path, bytes, sha256, required);

  @override
  String toString() =>
      'TranscriptionModelFile($path, $bytes bytes, required: $required)';
}

/// One catalog model with its pinned multi-file directory.
@immutable
class TranscriptionModel {
  const TranscriptionModel({
    required this.id,
    required this.displayName,
    required this.family,
    required this.quant,
    required this.license,
    required this.languages,
    required this.minRamMb,
    required this.tier,
    required this.recommended,
    required this.supportsContext,
    required this.isoLanguageCodes,
    required this.needsPunctuationFix,
    required this.repo,
    required this.revision,
    required this.files,
    List<TranscriptionModelSource> sources = const <TranscriptionModelSource>[],
  }) : _sources = sources; // ignore: prefer_initializing_formals

  /// Stable catalog id used in profile options and on disk.
  final String id;

  /// Product-facing model name (data, not localized copy).
  final String displayName;

  /// Model family identifier: `qwen3_asr` or `whisper`.
  final String family;

  /// Quantization label, e.g. `8bit` or `4bit`.
  final String quant;

  /// Weight license identifier (SPDX expression).
  final String license;

  /// Language coverage entries (data, not localized copy).
  final List<String> languages;

  /// Conservative minimum free memory estimate in MiB.
  final int minRamMb;

  /// Catalog tier label, e.g. `lightweight` or `flagship`.
  final String tier;

  /// Whether this entry is the default recommended model.
  final bool recommended;

  /// Whether the model family accepts a context/hotword prompt.
  final bool supportsContext;

  /// Whether the model expects ISO language codes instead of full names.
  final bool isoLanguageCodes;

  /// Whether Chinese punctuation needs post-processing.
  final bool needsPunctuationFix;

  /// Repository path such as `mlx-community/Qwen3-ASR-0.6B-8bit`.
  final String repo;

  /// Pinned 40-character commit revision of [repo].
  final String revision;

  /// Pinned files that make up the model directory.
  final List<TranscriptionModelFile> files;

  final List<TranscriptionModelSource> _sources;

  /// Ordered transport sources for this model directory.
  ///
  /// When no explicit source is supplied, the pinned Hugging Face repository
  /// source for [repo] and [revision] is used.
  List<TranscriptionModelSource> get sources {
    if (_sources.isNotEmpty) return _sources;
    return <TranscriptionModelSource>[
      TranscriptionModelSource.huggingFace(repo: repo, revision: revision),
    ];
  }

  /// Selects and orders candidate transport sources for [preference].
  ///
  /// For [TranscriptionModelDownloadSource.auto], repository sources are
  /// ordered `[modelScope, huggingFace]` when [preferModelScope] is true
  /// and `[huggingFace, modelScope]` otherwise, followed by any remaining
  /// sources in their original relative order. Explicit source preferences
  /// filter to that transport kind only.
  List<TranscriptionModelSource> sourcesFor({
    TranscriptionModelDownloadSource preference =
        TranscriptionModelDownloadSource.auto,
    bool preferModelScope = false,
  }) {
    final available = sources;
    switch (preference) {
      case TranscriptionModelDownloadSource.auto:
        final primaryKind = preferModelScope
            ? TranscriptionModelSourceKind.modelScope
            : TranscriptionModelSourceKind.huggingFace;
        final secondaryKind = preferModelScope
            ? TranscriptionModelSourceKind.huggingFace
            : TranscriptionModelSourceKind.modelScope;
        return <TranscriptionModelSource>[
          for (final source in available)
            if (source.kind == primaryKind) source,
          for (final source in available)
            if (source.kind == secondaryKind) source,
          for (final source in available)
            if (source.kind != primaryKind && source.kind != secondaryKind)
              source,
        ];
      case TranscriptionModelDownloadSource.modelScope:
        return <TranscriptionModelSource>[
          for (final source in available)
            if (source.kind == TranscriptionModelSourceKind.modelScope) source,
        ];
      case TranscriptionModelDownloadSource.huggingFace:
        return <TranscriptionModelSource>[
          for (final source in available)
            if (source.kind == TranscriptionModelSourceKind.huggingFace) source,
        ];
      case TranscriptionModelDownloadSource.customMirror:
        return <TranscriptionModelSource>[
          for (final source in available)
            if (source.kind == TranscriptionModelSourceKind.customMirror)
              source,
        ];
    }
  }

  /// Total pinned size of all files in bytes.
  int get bytes {
    var total = 0;
    for (final file in files) {
      total += file.bytes;
    }
    return total;
  }

  /// Number of pinned files in the model directory.
  int get fileCount => files.length;

  /// Download URLs for every file in source order.
  List<String> get sourceUrls => <String>[
    for (final source in sources)
      for (final file in files) source.urlFor(file.path),
  ];

  @override
  String toString() =>
      'TranscriptionModel($id, $family, $quant, ${files.length} files)';
}

/// The three curated, OSI-licensed multi-file local transcription models.
abstract final class TranscriptionModelCatalog {
  /// Version recorded in each `manifest.json` as `catalogVersion`.
  static const String catalogVersion = '2';

  /// Default model id for the built-in local engine profile.
  static const String defaultModelId = 'qwen3-asr-0.6b-8bit';

  /// All catalog entries in display order.
  static const List<TranscriptionModel> models = <TranscriptionModel>[
    TranscriptionModel(
      id: 'qwen3-asr-0.6b-8bit',
      displayName: 'Qwen3-ASR-0.6B',
      family: 'qwen3_asr',
      quant: '8bit',
      license: 'Apache-2.0',
      languages: <String>['30 languages', '22 Chinese dialects'],
      minRamMb: 2048,
      tier: 'default',
      recommended: true,
      supportsContext: true,
      isoLanguageCodes: false,
      needsPunctuationFix: false,
      repo: 'mlx-community/Qwen3-ASR-0.6B-8bit',
      revision: '89e96d92ba34aca20b3e29fb10cc284097d1219f',
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'mlx-community/Qwen3-ASR-0.6B-8bit',
          revision: '89e96d92ba34aca20b3e29fb10cc284097d1219f',
        ),
        TranscriptionModelSource.modelScope(
          repo: 'mlx-community/Qwen3-ASR-0.6B-8bit',
          revision: '54e4c7130621e78fd227cf3a49893c670d9057f1',
        ),
      ],
      files: <TranscriptionModelFile>[
        TranscriptionModelFile(
          path: 'model.safetensors',
          bytes: 1006229426,
          sha256:
              'b5bfe4abc1b4c6e58b633096682ec2b6297298add1527119936107d211adf0e8',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'model.safetensors.index.json',
          bytes: 71815,
          sha256:
              'caa32ece76c395ba241533eb4aceb0efbc72488ef3d8d2fd3c677ce068dad57d',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'config.json',
          bytes: 7187,
          sha256:
              '5d104a945fed08728ab010f12bf3ce5ab4d0794bba276d81bff5bd83ae9d2be0',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer_config.json',
          bytes: 12487,
          sha256:
              '4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'vocab.json',
          bytes: 2776833,
          sha256:
              'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'merges.txt',
          bytes: 1671853,
          sha256:
              '8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'preprocessor_config.json',
          bytes: 330,
          sha256:
              '45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'generation_config.json',
          bytes: 142,
          sha256:
              '1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'chat_template.json',
          bytes: 1161,
          sha256:
              '75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff',
          required: true,
        ),
      ],
    ),
    TranscriptionModel(
      id: 'qwen3-asr-1.7b-8bit',
      displayName: 'Qwen3-ASR-1.7B',
      family: 'qwen3_asr',
      quant: '8bit',
      license: 'Apache-2.0',
      languages: <String>['30 languages', '22 Chinese dialects'],
      minRamMb: 4096,
      tier: 'flagship',
      recommended: false,
      supportsContext: true,
      isoLanguageCodes: false,
      needsPunctuationFix: false,
      repo: 'mlx-community/Qwen3-ASR-1.7B-8bit',
      revision: 'a8379a2e2f9e313c9292cdf1af4055ab56d50d55',
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'mlx-community/Qwen3-ASR-1.7B-8bit',
          revision: 'a8379a2e2f9e313c9292cdf1af4055ab56d50d55',
        ),
        TranscriptionModelSource.modelScope(
          repo: 'mlx-community/Qwen3-ASR-1.7B-8bit',
          revision: '579e237ce6ec925252973afe835d2f98a138602f',
        ),
      ],
      files: <TranscriptionModelFile>[
        TranscriptionModelFile(
          path: 'model.safetensors',
          bytes: 2463307541,
          sha256:
              'bf304b009cc7eca79283056f787b44c952d24ac22cec787b39732bba3c23c13c',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'model.safetensors.index.json',
          bytes: 78968,
          sha256:
              '0a5d0ec11188602242ff81a9969883d0fdeb98cd5d85cd1413089d897c201af5',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'config.json',
          bytes: 7188,
          sha256:
              '1b76b3b6c655fc54595da025f7a96474ad9fa86363303fbdd61a7d8483ccfaf7',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer_config.json',
          bytes: 12487,
          sha256:
              '4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'vocab.json',
          bytes: 2776833,
          sha256:
              'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'merges.txt',
          bytes: 1671853,
          sha256:
              '8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'preprocessor_config.json',
          bytes: 330,
          sha256:
              '45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'generation_config.json',
          bytes: 142,
          sha256:
              '1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'chat_template.json',
          bytes: 1161,
          sha256:
              '75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff',
          required: true,
        ),
      ],
    ),
    TranscriptionModel(
      id: 'whisper-large-v3-asr-8bit',
      displayName: 'Whisper large-v3',
      family: 'whisper',
      quant: '6bit',
      license: 'MIT',
      languages: <String>['99 languages'],
      minRamMb: 3072,
      tier: 'multilingual',
      recommended: false,
      supportsContext: false,
      isoLanguageCodes: false,
      needsPunctuationFix: true,
      repo: 'mlx-community/whisper-large-v3-asr-8bit',
      revision: '312652b62e45bb72b92e30270e9593f681a3b774',
      sources: <TranscriptionModelSource>[
        TranscriptionModelSource.huggingFace(
          repo: 'mlx-community/whisper-large-v3-asr-8bit',
          revision: '312652b62e45bb72b92e30270e9593f681a3b774',
        ),
        TranscriptionModelSource.modelScope(
          repo: 'mlx-community/whisper-large-v3-asr-8bit',
          revision: '0072babc968b6ee0a4b35387f2ae7ded55a41285',
        ),
      ],
      files: <TranscriptionModelFile>[
        TranscriptionModelFile(
          path: 'model.safetensors',
          bytes: 1261290490,
          sha256:
              'd58c595290b277bd7e5f3ac8922aa9275cd8bdf1de903e8448daab5a93dbdefd',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'model.safetensors.index.json',
          bytes: 151184,
          sha256:
              'b77404376b7106f830263e1ffb3b700e2151c52afcc886d5f994149bb017b028',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer.json',
          bytes: 2480617,
          sha256:
              '6d8cbd7cd0d8d5815e478dac67b85a26bbe77c1f5e0c6d76d1ce2abc0e5f21ca',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'vocab.json',
          bytes: 1036558,
          sha256:
              'e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'merges.txt',
          bytes: 493869,
          sha256:
              '2df2990a395e35e8dfbc7511e08c12d56018d8d04691e0133e5d63b21e154dc6',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'normalizer.json',
          bytes: 52666,
          sha256:
              'bf1c507dc8724ca9cf9903640dacfb69dae2f00edee4f21ceba106a7392f26dd',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'added_tokens.json',
          bytes: 34648,
          sha256:
              '3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'config.json',
          bytes: 1530,
          sha256:
              '945e2a85d9e387480ff2fc80101d08d3eecbfc5aa2a2162568f1318c14b201cc',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'generation_config.json',
          bytes: 3903,
          sha256:
              'fbdfa70135de9b1d31553393f14e80aaeb1936ea36576b2ba864055943c09d23',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'special_tokens_map.json',
          bytes: 2072,
          sha256:
              '1c70773c078cb2ca96e0fcff113102f1d3e2b1504272c3bb63b035d4a6700d87',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer_config.json',
          bytes: 282843,
          sha256:
              '844b642c73a91359722f47b35705f7174686df33d252695d8572cf9ac03a6389',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'preprocessor_config.json',
          bytes: 340,
          sha256:
              '7ccc62c6f2765af1f3b46c00c9b5894426835a05021c8b9c01eecb6dfb542711',
          required: true,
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
