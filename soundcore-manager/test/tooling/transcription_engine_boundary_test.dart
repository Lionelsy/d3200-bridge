// Explicit boundary audit for the local transcription engine integration.
//
// Intent: the App's ASR service stays a pure network client. Only the bridge
// supervisor and the local transcription engine supervisor may own helper
// processes, and the engine helper name, model directory and catalog data
// live in the dedicated model/engine files. This replaces the earlier coupling
// audit and keeps every previous invariant as a repeatable gate:
//
//   * lib/ must not contain local runtime traces (interpreter, environment,
//     helper-script or package-manager tokens);
//   * the ASR service directory stays a pure client: no process API, no model
//     paths, no helper markers;
//   * the local engine helper path/markers and the model directory/weight
//     format are owned by an explicit whitelist only;
//   * the model catalog is pure data and every entry carries a pinned SHA-256
//     and an OSI license;
//   * preset tables stay pure data.
//
// Tokens below are written as adjacent string literals so this source file
// itself never carries the banned runtime tokens it scans for.

import 'dart:io';

import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const List<String> _forbiddenRuntimeTokens = <String>[
  'asr/'
      'env',
  'asr/'
      'models',
  'asr/'
      'serve',
  'asr/'
      'docs',
  '.ve'
      'nv',
  'ven'
      'v/',
  'py'
      'thon',
  'asr_'
      'helper',
  'asr/'
      'scripts',
  'soundcore_'
      'asr_',
  'asr_'
      'py'
      'thon',
  'Home'
      'brew',
  'brew '
      'install',
  'pip '
      'install',
  'py'
      'env',
  'virtual'
      'env',
];

const String _engineHelperName =
    'pcm'
    '2text';
const String _modelDirectoryName =
    'transcription-'
    'models';
const String _parentPidFlag =
    '--parent'
    '-pid';
const String _tokenHeader =
    'X-D3200-'
    'Token';
const String _weightFormatToken =
    'safe'
    'tensors';
const String _engineResourcePath =
    'Contents/Resources/'
    'pcm'
    '2text';

const List<String> _engineMarkers = <String>[
  'pcm'
      '2text starting',
  'pcm'
      '2text listening',
  'pcm'
      '2text model-loading',
  'pcm'
      '2text model-loaded',
  'pcm'
      '2text ready',
  'pcm'
      '2text inference',
  'pcm'
      '2text inference-error',
  'pcm'
      '2text vad',
  'pcm'
      '2text idle-exit',
  'pcm'
      '2text parent-exit',
  'pcm'
      '2text signal-exit',
  'pcm'
      '2text failed',
];

const List<String> _catalogHostTokens = <String>[
  'hugging'
      'face.co',
  'model'
      'scope.cn',
  'mlx-'
      'community/',
];

// Excluded model families must never enter the curated catalog.
const List<String> _excludedModelTokens = <String>[
  'sense'
      'voice',
  'paraformer',
];

const String _bridgeOwner = 'lib/platform/bridge_service.dart';
const String _engineOwner = 'lib/platform/transcription_engine_service.dart';
const String _storeOwner = 'lib/platform/transcription_model_store.dart';
const String _catalogOwner = 'lib/platform/transcription_model_catalog.dart';
const String _pathsOwner = 'lib/platform/app_paths.dart';
const String _transferOwner = 'lib/platform/model_transfer.dart';
const String _adapterOwner = 'lib/platform/asr_provider_adapter.dart';

/// Model/engine boundary whitelist: the helper path and stderr markers live
/// only in the engine supervisor; the model directory, weight format and
/// catalog data live only in the model store/catalog/AppPaths files.
///
/// `model_transfer.dart` is explicitly whitelisted as the Dart side of the
/// `soundcore/modelTransfer` native channel wrapper (available disk bytes,
/// system proxy settings and the anti-sleep activity token). It performs no
/// downloads or network I/O and carries no helper path, model directory,
/// weight format or catalog data, which the dedicated test below enforces.
const List<String> _modelBoundaryWhitelist = <String>[
  _engineOwner,
  _storeOwner,
  _catalogOwner,
  _pathsOwner,
  _transferOwner,
];

/// The only non-platform files allowed to call a process API: Finder reveal
/// and System Settings shortcuts using the literal `open` executable only.
const List<String> _uiOpenOwners = <String>[
  'lib/ui/screens/files_screen/file_rows.dart',
  'lib/ui/screens/files_screen/wifi_join_sheet.dart',
  'lib/ui/screens/recording_detail_screen.dart',
  'lib/ui/screens/settings_screen/bridge_diagnostics.dart',
];

final RegExp _processCallRe = RegExp(r'\bProcess\.([A-Za-z_]\w*)\s*\(');
final RegExp _processOpenCallRe = RegExp(r"Process\.run\(\s*'open'");
final RegExp _processApiTokenRe = RegExp(r'\bProcess\.[A-Za-z_]\w*');

void main() {
  final lib = Directory('lib');
  final dartFiles =
      lib
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  /// Relative path from the package root, for readable failure messages.
  String rel(File file) => p.relative(file.path);

  Map<String, String> readAll(Iterable<File> files) => {
    for (final file in files) rel(file): file.readAsStringSync(),
  };

  /// Split service parts live beside their parent file; audit filters must
  /// include them even when their basename does not start with `asr_`.
  bool inDir(File file, String dir) {
    final path = p.normalize(file.path).replaceAll('\\', '/');
    return path.startsWith('$dir/');
  }

  bool isAsrSource(File file) =>
      p.basename(file.path).startsWith('asr_') ||
      inDir(file, 'lib/platform/asr_service');

  bool isAsrOrSettingsSource(File file) =>
      isAsrSource(file) ||
      p.basename(file.path) == 'settings_screen.dart' ||
      inDir(file, 'lib/ui/screens/settings_screen');

  Set<String> filesContaining(
    Map<String, String> sources,
    String needle, {
    bool caseInsensitive = false,
  }) => <String>{
    for (final entry in sources.entries)
      if ((caseInsensitive ? entry.value.toLowerCase() : entry.value).contains(
        caseInsensitive ? needle.toLowerCase() : needle,
      ))
        entry.key,
  };

  Set<String> filesContainingAny(
    Map<String, String> sources,
    Iterable<String> needles, {
    bool caseInsensitive = false,
  }) => <String>{
    for (final entry in sources.entries)
      if (needles.any(
        (needle) => (caseInsensitive ? entry.value.toLowerCase() : entry.value)
            .contains(caseInsensitive ? needle.toLowerCase() : needle),
      ))
        entry.key,
  };

  group('lib/ 本地运行时痕迹清零', () {
    test('正控：确实扫到了 lib 源码与边界文件', () {
      expect(
        lib.existsSync(),
        isTrue,
        reason: 'flutter test 的工作目录必须是包根（soundcore-manager/）',
      );
      expect(
        dartFiles.length,
        greaterThanOrEqualTo(70),
        reason: '文件数正控：防止目录结构变化让扫描静默变空',
      );
      for (final name in const [
        'platform/asr_config.dart',
        'platform/asr_service.dart',
        'platform/asr_transport.dart',
        'platform/asr_secret_store.dart',
        'state/asr_settings_store.dart',
        'platform/app_paths.dart',
        'platform/bridge_service.dart',
        'platform/model_transfer.dart',
        'platform/transcription_engine_service.dart',
        'platform/transcription_model_catalog.dart',
        'platform/transcription_model_store.dart',
        'platform/transcription_presets.dart',
        'platform/transcription_provider_catalog.dart',
      ]) {
        expect(
          File(p.join('lib', name)).existsSync(),
          isTrue,
          reason: '被审计的边界文件必须存在：$name',
        );
      }
      expect(TranscriptionModelCatalog.models, isNotEmpty);
    });

    test('没有本地解释器、虚拟环境、helper 脚本或包管理器痕迹', () {
      // These strings once again mean a local runtime or developer toolchain
      // was re-coupled into the app; the local engine is a bundled binary
      // helper, not an interpreter environment.
      final hits = <String>[];
      readAll(dartFiles).forEach((path, source) {
        final lower = source.toLowerCase();
        for (final needle in _forbiddenRuntimeTokens) {
          if (lower.contains(needle.toLowerCase())) {
            hits.add('$path ← "$needle"');
          }
        }
      });
      expect(
        hits,
        isEmpty,
        reason: 'lib/ 不得重新耦合本地解释器/开发环境/helper 脚本：\n${hits.join('\n')}',
      );
    });

    test('ASR 源码不解析任何模型或解释器路径', () {
      final asrFiles = dartFiles.where(isAsrSource).toList();
      expect(asrFiles, isNotEmpty);
      for (final file in asrFiles) {
        final source = file.readAsStringSync();
        for (final pattern in const [
          'models/',
          'check'
              'point',
          'safe'
              'tensors',
          'whis'
              'per',
          'fun'
              'asr',
          'sense'
              'voice',
        ]) {
          expect(
            source.toLowerCase(),
            isNot(contains(pattern.toLowerCase())),
            reason: '${rel(file)} 不得引用本地模型（$pattern）',
          );
        }
      }
    });

    test('lib/platform/asr_service/** 仍是纯客户端：无进程、无模型/运行时痕迹', () {
      final serviceDir = Directory(p.join('lib', 'platform', 'asr_service'));
      expect(serviceDir.existsSync(), isTrue);
      final serviceFiles =
          serviceDir
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.dart'))
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      expect(serviceFiles, isNotEmpty);
      final catalog = TranscriptionModelCatalog.models;
      final modelNeedles = <String>[
        for (final model in catalog) ...<String>[
          model.id,
          for (final file in model.files) ...<String>[
            file.path,
            file.sha256,
          ],
        ],
      ];
      for (final file in serviceFiles) {
        final source = file.readAsStringSync();
        final lower = source.toLowerCase();
        expect(
          _processApiTokenRe.hasMatch(source),
          isFalse,
          reason: '${rel(file)} 必须保持纯网络客户端（不得出现进程 API）',
        );
        for (final needle in <String>{
          ..._forbiddenRuntimeTokens,
          'models/',
          'check'
              'point',
          'safe'
              'tensors',
          'whis'
              'per',
          'fun'
              'asr',
          'sense'
              'voice',
          _modelDirectoryName,
          ..._catalogHostTokens,
          ...modelNeedles,
        }) {
          expect(
            lower,
            isNot(contains(needle.toLowerCase())),
            reason: '${rel(file)} 不得出现本地模型/运行时痕迹（$needle）',
          );
        }
        // Case-sensitive helper contract strings must not leak into the
        // client directory either; the options constant in
        // asr_provider_adapter.dart is the single wire-value exception and
        // lives outside lib/platform/asr_service/.
        for (final needle in <String>{
          _engineHelperName,
          _engineResourcePath,
          _tokenHeader,
          _parentPidFlag,
          ..._engineMarkers,
        }) {
          expect(
            source.contains(needle),
            isFalse,
            reason: '${rel(file)} 不得携带本地引擎 helper 契约（$needle）',
          );
        }
      }
    });

    test('ASR 传输层用 HttpClient / WebSocket，指向 HTTP 服务而不是本地设备', () {
      final transport = File(p.join('lib', 'platform', 'asr_transport.dart'))
          .readAsStringSync();
      expect(transport, contains('HttpClient'));
      expect(transport, contains('WebSocket.fromUpgradedSocket'));
      expect(transport, contains('Authorization'));
      expect(transport.toLowerCase(), isNot(contains('executable')));
      expect(transport.toLowerCase(), isNot(contains('stdout')));
    });

    test('AsrService 的产物只有日志文件，不落模型/音频缓存', () {
      final serviceParts =
          Directory(p.join('lib', 'platform', 'asr_service'))
              .listSync()
              .whereType<File>()
              .where((file) => file.path.endsWith('.dart'))
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      final service = [
        File(p.join('lib', 'platform', 'asr_service.dart')),
        ...serviceParts,
      ].map((file) => file.readAsStringSync()).join('\n');
      // 唯一允许的磁盘写入是诊断日志，不得落模型或音频缓存。
      final fileWrites = RegExp(r'(?<![A-Za-z0-9_])File\(([^)]*)\)')
          .allMatches(service)
          .map((m) => m.group(1)!.trim())
          .toList();
      expect(
        fileWrites,
        hasLength(1),
        reason: 'AsrService 只应有一个 File 构造：诊断日志；实际：$fileWrites',
      );
      expect(fileWrites.single, contains('soundcore-asr.log'));
    });
  });

  group('本地转写引擎与模型边界白名单', () {
    test('引擎 helper 路径与 stderr 标记只属于 transcription_engine_service.dart', () {
      final sources = readAll(dartFiles);
      final hits = <String>{
        ...filesContaining(sources, _engineResourcePath),
        ...filesContainingAny(sources, _engineMarkers),
      };
      expect(
        hits,
        {_engineOwner},
        reason:
            '本地转写 helper 的路径与稳定 stderr 标记只能由监督器引用；'
            '其它文件命中：${hits.difference({_engineOwner})}',
      );
      // Positive control: the supervisor really carries every marker.
      final engine = File(_engineOwner).readAsStringSync();
      for (final marker in _engineMarkers) {
        expect(engine, contains(marker), reason: '监督器缺少标记：$marker');
      }
      expect(engine, contains(_engineResourcePath));
    });

    test('裸 helper 名只允许监督器与既有的 profile options 线值', () {
      final sources = readAll(dartFiles);
      final hits = filesContaining(sources, _engineHelperName);
      expect(hits, {_engineOwner, _adapterOwner});
      final adapter = File(_adapterOwner).readAsStringSync();
      final lines = adapter.split('\n');
      var allowedLines = 0;
      for (final line in lines) {
        if (!line.contains(_engineHelperName)) continue;
        final isOptionWireValue =
            line.contains('enginePcm2text') || line.contains('options.engine');
        expect(
          isOptionWireValue,
          isTrue,
          reason:
              'asr_provider_adapter.dart 中只允许 options.engine 的线值/常量'
              '引用 helper 名：$line',
        );
        if (isOptionWireValue) allowedLines++;
      }
      expect(allowedLines, greaterThan(0));
      expect(
        adapter,
        contains("enginePcm2text = '$_engineHelperName'"),
        reason: 'profile options 线值常量必须仍可被审计到',
      );
    });

    test('本地引擎 token 请求头只属于监督器与本地 inference 适配器', () {
      final sources = readAll(dartFiles);
      final hits = filesContaining(sources, _tokenHeader);
      expect(hits, {_engineOwner, _adapterOwner});
      final adapter = File(_adapterOwner).readAsStringSync();
      for (final line in adapter.split('\n')) {
        if (!line.contains(_tokenHeader)) continue;
        expect(
          line.contains('tokenHeader') ||
              line.contains('optionLocalEngineToken'),
          isTrue,
          reason: 'adapter 只在内存 profile 带本地引擎 token 时附加请求头：$line',
        );
      }
    });

    test('模型目录、权重格式与目录数据只属于模型边界白名单', () {
      final sources = readAll(dartFiles);
      final catalog = TranscriptionModelCatalog.models;
      expect(
        catalog,
        isNotEmpty,
        reason: 'positive control: catalog models are visible to the scan',
      );
      final modelDirHits = filesContaining(sources, _modelDirectoryName);
      expect(modelDirHits, {
        _pathsOwner,
        _storeOwner,
      }, reason: 'transcription-models 目录名只能由 AppPaths 与模型存储引用');
      final weightFormatHits = filesContaining(
        sources,
        _weightFormatToken,
        caseInsensitive: true,
      );
      expect(weightFormatHits, {
        _catalogOwner,
        _storeOwner,
      }, reason: '权重格式与魔数只能由模型目录/存储引用');
      final hostHits = filesContainingAny(sources, _catalogHostTokens);
      expect(hostHits, {_catalogOwner}, reason: '模型来源主机只能由纯数据目录引用');
      final dataNeedles = <String>[
        for (final model in catalog) ...<String>[
          model.id,
          model.repo,
          for (final file in model.files) file.sha256,
        ],
      ];
      expect(dataNeedles, isNotEmpty);
      final dataHits = filesContainingAny(sources, dataNeedles);
      expect(dataHits, {
        _catalogOwner,
      }, reason: '模型 id / 权重文件名 / SHA-256 只能存在于纯数据目录');
      final boundaryHits = <String>{
        ...modelDirHits,
        ...weightFormatHits,
        ...hostHits,
        ...dataHits,
      };
      expect(
        boundaryHits.difference(_modelBoundaryWhitelist.toSet()),
        isEmpty,
        reason:
            '模型边界引用越出显式白名单：${boundaryHits.difference(_modelBoundaryWhitelist.toSet())}',
      );
      expect(_modelBoundaryWhitelist, contains(_transferOwner));
    });

    test('model_transfer.dart 是显式白名单内的纯通道封装', () {
      final file = File(_transferOwner);
      expect(file.existsSync(), isTrue);
      final source = file.readAsStringSync();
      expect(source, contains('soundcore/modelTransfer'));
      for (final method in const [
        'availableDiskBytes',
        'systemProxySettings',
        'beginActivity',
        'endActivity',
      ]) {
        expect(source, contains(method), reason: '通道封装缺少方法 $method');
      }
      expect(
        RegExp(r'''import\s+['"]dart:io['"]''').hasMatch(source),
        isFalse,
        reason: 'model_transfer.dart 不得引入 dart:io',
      );
      expect(
        _processApiTokenRe.hasMatch(source),
        isFalse,
        reason: 'model_transfer.dart 不得启动子进程',
      );
      expect(
        RegExp(r'\bFile\s*\(').hasMatch(source),
        isFalse,
        reason: 'model_transfer.dart 不得读写模型文件',
      );
      expect(source.contains('HttpClient'), isFalse);
      expect(source.contains(_engineHelperName), isFalse);
      expect(source.contains(_modelDirectoryName), isFalse);
      expect(source.contains(_weightFormatToken), isFalse);
      // No helper, model directory or weight format references belong here.
      final sources = readAll(dartFiles);
      expect(filesContaining(sources, 'model_transfer.dart'), {
        _storeOwner,
        _engineOwner,
      });
    });

    test('模型目录是纯数据：无文件/进程/网络 I/O，每条有 sha256 与 license', () {
      final file = File(_catalogOwner);
      expect(file.existsSync(), isTrue);
      final source = file.readAsStringSync();
      final lower = source.toLowerCase();
      expect(
        RegExp(r'''import\s+['"]dart:io['"]''').hasMatch(source),
        isFalse,
        reason: 'transcription_model_catalog.dart 不得引入 dart:io',
      );
      expect(
        RegExp(
          r'(?<![A-Za-z0-9_])file\s*\(',
          caseSensitive: false,
        ).hasMatch(source),
        isFalse,
        reason: '模型目录必须保持纯数据（命中 File( 构造）',
      );
      for (final forbidden in const [
        'Proc'
            'ess.',
        'Direc'
            'tory(',
        'Http'
            'Client',
        'Sock'
            'et',
        'asr/'
            'env',
        'py'
            'thon',
        'home'
            'brew',
        'check'
            'point',
      ]) {
        expect(
          lower,
          isNot(contains(forbidden.toLowerCase())),
          reason: '模型目录必须保持纯数据（命中 $forbidden）',
        );
      }
      final models = TranscriptionModelCatalog.models;
      expect(models, hasLength(3));
      expect(TranscriptionModelCatalog.catalogVersion, '2');
      expect(
        TranscriptionModelCatalog.defaultModelId,
        'qwen3-asr-0.6b-8bit',
      );
      expect(
        models.map((model) => model.id).toSet(),
        hasLength(models.length),
        reason: '目录 id 必须唯一',
      );
      final sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
      final revisionPattern = RegExp(r'^[0-9a-f]{40}$');
      final relativePathPattern = RegExp(
        r'^[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$',
      );
      for (final model in models) {
        expect(
          model.license.trim(),
          isNotEmpty,
          reason: '${model.id} 缺少 license 记录',
        );
        expect(model.bytes, greaterThan(0), reason: '${model.id} 缺少固定字节数');
        expect(
          model.repo,
          startsWith('mlx-community/'),
          reason: '${model.id} 必须固定到 mlx-community 仓库：${model.repo}',
        );
        expect(
          revisionPattern.hasMatch(model.revision),
          isTrue,
          reason: '${model.id} 缺少 40 位提交 revision：${model.revision}',
        );
        expect(model.files, isNotEmpty, reason: '${model.id} 缺少模型文件列表');
        var totalBytes = 0;
        for (final file in model.files) {
          expect(
            relativePathPattern.hasMatch(file.path),
            isTrue,
            reason: '${model.id} 模型文件路径不安全：${file.path}',
          );
          expect(
            sha256Pattern.hasMatch(file.sha256),
            isTrue,
            reason: '${model.id}/${file.path} 缺少 64 位小写 SHA-256：${file.sha256}',
          );
          expect(
            file.bytes,
            greaterThan(0),
            reason: '${model.id}/${file.path} 缺少固定字节数',
          );
          expect(
            file.required,
            isTrue,
            reason: '${model.id}/${file.path} 必须为必需文件',
          );
          totalBytes += file.bytes;
        }
        expect(
          model.bytes,
          totalBytes,
          reason: '${model.id} 总字节数必须等于逐文件之和',
        );
        expect(
          model.files.any((file) => file.path.endsWith('.safetensors')),
          isTrue,
          reason: '${model.id} 必须包含 safetensors 权重文件',
        );
        expect(model.sources, isNotEmpty, reason: '${model.id} 缺少下载源');
        final searchable = <String>[
          model.id,
          model.displayName,
          model.family,
          model.repo,
        ].join(' ').toLowerCase();
        for (final excluded in _excludedModelTokens) {
          expect(
            searchable,
            isNot(contains(excluded)),
            reason: '${model.id} 收录了已排除的模型族：$excluded',
          );
        }
      }
      final defaultModel = TranscriptionModelCatalog.byId(
        TranscriptionModelCatalog.defaultModelId,
      );
      expect(defaultModel, isNotNull);
      expect(defaultModel!.recommended, isTrue);
      expect(TranscriptionModelCatalog.byId('missing-model'), isNull);
    });

    test('ASR 预设表与目录是纯数据：无文件/进程 I/O、不引用本地模型目录', () {
      // 预设表/目录刻意不叫 asr_*.dart：它们要列出第三方模型 id（例如
      // whisper 系列），而 asr_* 文件禁止这些字样。这里把「它们也不能变成
      // 运行时耦合」钉成门禁：只允许纯常量与代码合成的测试音。
      final presetFiles = <File>[
        File(p.join('lib', 'platform', 'transcription_presets.dart')),
        File(p.join('lib', 'platform', 'transcription_provider_catalog.dart')),
      ];
      for (final file in presetFiles) {
        expect(
          file.existsSync(),
          isTrue,
          reason: 'ASR 预设/目录必须留在 lib/platform 的纯数据文件里',
        );
        final lower = file.readAsStringSync().toLowerCase();
        for (final forbidden in const [
          'Fi'
              'le(',
          'Proc'
              'ess.',
          'models/',
          'safe'
              'tensors',
          'check'
              'point',
          'asr/'
              'env',
          'py'
              'thon',
        ]) {
          expect(
            lower,
            isNot(contains(forbidden.toLowerCase())),
            reason: '${rel(file)} 必须保持纯数据（命中 $forbidden）',
          );
        }
      }
      final urls = <String>[];
      for (final file in presetFiles) {
        final source = file.readAsStringSync();
        urls.addAll(
          RegExp(r'''baseUrl:\s*['"]([^'"]+)['"]''')
              .allMatches(source)
              .map((match) => match.group(1)!),
        );
      }
      expect(urls, hasLength(8), reason: '预设目录的非空 baseUrl 都必须能被扫描到');
      expect(
        urls,
        containsAll(const [
          'http://127.0.0.1:8390',
          'http://127.0.0.1:8080',
          'https://api.openai.com',
          'https://api.groq.com/openai',
          'https://api.siliconflow.cn',
          'https://api.together.ai',
          'https://api.mistral.ai',
          'https://dashscope.aliyuncs.com/compatible-mode',
        ]),
        reason: '本地与各 OpenAI 兼容预设的地址都要可扫描',
      );
      for (final url in urls) {
        expect(
          Uri.parse(url).scheme,
          anyOf('http', 'https'),
          reason: '预设地址只允许 http(s)：$url',
        );
      }
    });
  });

  group('子进程属主：桥接与本地引擎监督器', () {
    test('全 lib 只有 bridge_service.dart 与 transcription_engine_service.dart 使用 parent-pid', () {
      final owners = <String>[];
      readAll(dartFiles).forEach((path, source) {
        if (source.contains(_parentPidFlag)) owners.add(path);
      });
      expect(
        owners,
        [_bridgeOwner, _engineOwner],
        reason:
            '父进程看门狗参数只属于桥接 helper 与本地转写引擎监督器；'
            'ASR 客户端代码不得携带本地子进程生命周期参数',
      );
    });

    test('lib/platform 只有桥接与本地引擎监督器启动/执行子进程', () {
      final owners = <String>[];
      final platformFiles = dartFiles.where(
        (file) => inDir(file, 'lib/platform'),
      );
      readAll(platformFiles).forEach((path, source) {
        if (_processCallRe.hasMatch(source)) owners.add(path);
      });
      expect(owners, [
        _bridgeOwner,
        _engineOwner,
      ], reason: '本地转写引擎监督器与桥接是仅有的两个 helper 子进程属主');
    });

    test('Process.start 的属主恰为这两个监督器文件', () {
      final owners = <String>[];
      readAll(dartFiles).forEach((path, source) {
        for (final match in _processCallRe.allMatches(source)) {
          if (match.group(1) == 'start' || match.group(1) == 'startSync') {
            owners.add(path);
          }
        }
      });
      expect(owners.toSet(), {_bridgeOwner, _engineOwner});
    });

    test('非 platform 的 Process 调用仅限 UI 的 open（Finder / 系统设置）', () {
      final owners = <String>[];
      final uiFiles = dartFiles.where((file) => !inDir(file, 'lib/platform'));
      for (final file in uiFiles) {
        final source = file.readAsStringSync();
        final calls = _processCallRe.allMatches(source).toList();
        if (calls.isEmpty) continue;
        final path = rel(file);
        owners.add(path);
        expect(
          _uiOpenOwners,
          contains(path),
          reason: '$path 不得调用 Process API（仅 UI 的 open 白名单除外）',
        );
        for (final call in calls) {
          expect(
            call.group(1),
            'run',
            reason: '$path 只允许 Process.run(open, ...)，不得使用 ${call.group(1)}',
          );
        }
        expect(
          _processOpenCallRe.allMatches(source).length,
          calls.length,
          reason: '$path 的每个 Process.run 都必须调用字面量 open',
        );
      }
      expect(
        owners.toSet(),
        _uiOpenOwners.toSet(),
        reason: 'UI open 白名单必须与实际调用一致（防止过时白名单）',
      );
      for (final path in _uiOpenOwners) {
        final source = File(path).readAsStringSync();
        expect(_processOpenCallRe.hasMatch(source), isTrue);
      }
    });

    test('桥接文件确实是 pcm2blackhole 桥接（不是 ASR/转写 helper）', () {
      final bridge = File(_bridgeOwner).readAsStringSync();
      expect(bridge, contains('pcm2blackhole'));
      expect(bridge, contains('--tcp'));
      expect(bridge, contains(_parentPidFlag));
      expect(bridge.toLowerCase(), isNot(contains('asr')));
      expect(bridge.contains(_engineHelperName), isFalse);
    });

    test('本地引擎监督器确实是 pcm2text 监督器（不是桥接）', () {
      final engine = File(_engineOwner).readAsStringSync();
      expect(engine, contains(_engineResourcePath));
      expect(engine, contains(_parentPidFlag));
      expect(engine, contains(_tokenHeader));
      expect(engine, contains('127.0.0.1'));
      expect(
        engine,
        contains(
          'Proc'
          'ess.start',
        ),
      );
      expect(engine.contains('pcm2blackhole'), isFalse);
    });

    test('ASR 文件与设置页的 ASR 段都不含 parent-pid', () {
      for (final file in dartFiles.where(isAsrOrSettingsSource)) {
        expect(
          file.readAsStringSync(),
          isNot(contains(_parentPidFlag)),
          reason: '${rel(file)} 不得携带本地进程参数',
        );
      }
    });
  });

  group('ASR 只在进程内做网络 I/O', () {
    test('lib/**/asr_*.dart 与 asr_service/** 不启动/执行子进程', () {
      for (final file in dartFiles.where(isAsrSource)) {
        final source = file.readAsStringSync();
        expect(
          _processApiTokenRe.hasMatch(source),
          isFalse,
          reason: '${rel(file)} 必须保持纯网络客户端（不得使用进程 API）',
        );
        for (final forbidden in const [
          'Proc'
              'ess.start',
          'Proc'
              'ess.run',
          'Proc'
              'ess.startSync',
          'Proc'
              'ess.runSync',
        ]) {
          expect(
            source,
            isNot(contains(forbidden)),
            reason: '${rel(file)} 必须保持纯网络客户端（命中 $forbidden）',
          );
        }
      }
    });
  });
}
