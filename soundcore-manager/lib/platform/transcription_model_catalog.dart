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

  /// Model family identifier:
  /// `qwen3_asr`, `glmasr`, `cohere_asr_v2` or `whisper`.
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

/// The five curated, OSI-licensed multi-file local transcription models.
abstract final class TranscriptionModelCatalog {
  /// Version recorded in each `manifest.json` as `catalogVersion`.
  static const String catalogVersion = '2';

  /// Default model id for the built-in local engine profile.
  static const String defaultModelId = 'qwen3-asr-0.6b-8bit';

  /// All catalog entries in display order.
  static const List<TranscriptionModel> models = <TranscriptionModel>[
    TranscriptionModel(
      id: 'cohere-transcribe-2.0-nano-8bit',
      displayName: 'Cohere Transcribe 2.0 Nano',
      family: 'cohere_asr_v2',
      quant: '8bit',
      license: 'Apache-2.0',
      languages: <String>[
        'ar',
        'de',
        'el',
        'en',
        'es',
        'fr',
        'it',
        'ja',
        'ko',
        'nl',
        'pl',
        'pt',
        'vi',
        'zh',
      ],
      minRamMb: 1024,
      tier: 'lightweight',
      recommended: false,
      supportsContext: false,
      isoLanguageCodes: true,
      needsPunctuationFix: true,
      repo: 'mlx-community/cohere-transcribe-2.0-nano-8bit',
      revision: 'a672c2ff33b580749bd81473b4526a1a0b021e9f',
      files: <TranscriptionModelFile>[
        TranscriptionModelFile(
          path: 'model.safetensors',
          bytes: 564756357,
          sha256:
              'f2f6c7d47702ff49b4b17d94f1876d92e136d6abfd74cc2364ddf0769764790f',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'model.safetensors.index.json',
          bytes: 121012,
          sha256:
              'dec1badb7abe7cf7402daba85a426daafcfda7ca8c437b697013c9235f35dc74',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'config.json',
          bytes: 2422,
          sha256:
              '1d19bb6e8606415cc7471971fc8dd9fb06793167c2205a926584f1e98a73bc59',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'processor_config.json',
          bytes: 1187,
          sha256:
              'c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer.json',
          bytes: 1816684,
          sha256:
              'e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer_config.json',
          bytes: 4238,
          sha256:
              '9acb489676f6933e83f121cb0974d1f055b283dca5b7bf7c99cc647c7942abc3',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'special_tokens_map.json',
          bytes: 4086,
          sha256:
              'd385b32b139031cd70ae6d5010b6ad47803e4e5e672418a8e2a10353eddb09bf',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'alignment_tokenizer/tokenizer.json',
          bytes: 1639617,
          sha256:
              'f8cc0473d6eddf38289a2084c3a12bbf211911ff95819fe5f3ee43c113bb1587',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'alignment_tokenizer/tokenizer_config.json',
          bytes: 269,
          sha256:
              '0c661b8af99274bf302673793b8e85ae90050d330a8be42cf121f61c64c75f68',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'generation_config.json',
          bytes: 250,
          sha256:
              '66f1c7bee7c16a0ec29b660a9c178693aa3aebc527b5b49491eae5485f947bf4',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'chat_template.jinja',
          bytes: 1921,
          sha256:
              '54a355aeca36937a3152140f93316847497717c68bdcbd534ec0db154812746c',
          required: true,
        ),
      ],
    ),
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
      id: 'glm-asr-nano-2512-4bit',
      displayName: 'GLM-ASR-Nano-2512',
      family: 'glmasr',
      quant: '4bit',
      license: 'MIT',
      languages: <String>['zh', 'en', 'yue'],
      minRamMb: 2048,
      tier: 'dialect',
      recommended: false,
      supportsContext: false,
      isoLanguageCodes: false,
      needsPunctuationFix: false,
      repo: 'mlx-community/GLM-ASR-Nano-2512-4bit',
      revision: '35553fa5bebfcc3ece3ce7d47b98827cb0ac9eef',
      files: <TranscriptionModelFile>[
        TranscriptionModelFile(
          path: 'model.safetensors',
          bytes: 1281444421,
          sha256:
              '88f3f3e72a7e8c486d599bf5c4a5c9ce9410739cfb55e45780e466bbd2a22c57',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'model.safetensors.index.json',
          bytes: 119993,
          sha256:
              '952c4a7ef1a29be8d1bc4298672f27a8c93f8c5d564885858be8cc4d4cfd37db',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'config.json',
          bytes: 710,
          sha256:
              '0e12b620f5be25e577cf6f073fcfb43f7e1c528aea94fd267058f0029708b5af',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer.json',
          bytes: 6834995,
          sha256:
              '6a3ea16b7964ccb586b8ef90b3044470c79a4a7b41968546347de3c04ed3b6eb',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer_config.json',
          bytes: 3779,
          sha256:
              'e7c52c3d75bddeffa45e54e7f3d44dba89e9eab36ffdef47ad448ae9284c81d3',
          required: true,
        ),
      ],
    ),
    TranscriptionModel(
      id: 'whisper-large-v3-turbo-asr-8bit',
      displayName: 'Whisper large-v3-turbo',
      family: 'whisper',
      quant: '8bit',
      license: 'MIT',
      languages: <String>['99 languages'],
      minRamMb: 2048,
      tier: 'multilingual',
      recommended: false,
      supportsContext: false,
      isoLanguageCodes: false,
      needsPunctuationFix: true,
      repo: 'mlx-community/whisper-large-v3-turbo-asr-8bit',
      revision: 'f0fca477e0a885ef4a61088d6cbbc8fc25e53268',
      files: <TranscriptionModelFile>[
        TranscriptionModelFile(
          path: 'model.safetensors',
          bytes: 863658987,
          sha256:
              '9564a6a5d66637e9207234f6c17ea583162c4edc35fd44a087e37768bf5ffc5b',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'model.safetensors.index.json',
          bytes: 68118,
          sha256:
              'e7e2059e00a17e2964de92c47aaf1475bdc9edab8937a578bc21cb6a6f01d37a',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'tokenizer.json',
          bytes: 2710337,
          sha256:
              '297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd',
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
          bytes: 1506,
          sha256:
              '9a0fa244c2ddc59048da5da250655c20cdc5c161204feaae7298d98e9ed838bb',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'generation_config.json',
          bytes: 3772,
          sha256:
              'cce11bfe3aaa6ae9e072ea2637caaec8795e68d9b67e655a5af16ee509681a4c',
          required: true,
        ),
        TranscriptionModelFile(
          path: 'special_tokens_map.json',
          bytes: 2186,
          sha256:
              'baea4ea09372eb4fca86b4e4346139fd73cb807d5087e9de0948e971739c3e74',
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
