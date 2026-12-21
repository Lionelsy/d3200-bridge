// ⑦ 审计：lib/ 与「本地 ASR 运行时」彻底解耦。
//
// 设计约束（纯客户端）：App 只通过 HTTP/WebSocket 访问用户配置的 ASR 服务；
// 该服务是可选的、不在本仓库内。App 不再查找/启动本地运行时（venv、模型
// 目录、asr_helper.py、spawn）。这组用例把「删干净」钉成可重复的门禁，
// 而不是只靠一次 code review：
//
//   - lib/ 全量源码不得出现 asr/env、asr/models、.venv、python、asr_helper、
//     asr/scripts、SOUNDCORE_ASR_* 等本地运行时痕迹（大小写不敏感）；
//   - `--parent-pid` 只允许出现在 bridge helper（pcm2blackhole）的启动参数里，
//     它是音频桥接的父进程看门狗，与 ASR 无关；
//   - 所有 `lib/**/asr_*.dart` 不得启动子进程（Process.start/run）；
//   - ASR 传输层只依赖 HttpClient / WebSocket，不得出现 python/模型路径。
//
// 断言从真实文件内容读取（File.readAsStringSync），并带正控（文件数、
// 目标文件必须存在），避免「扫了个空目录也算过」。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final lib = Directory('lib');
  final dartFiles =
      lib
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  /// 相对包根的可读路径，失败信息里能直接定位。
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

  group('lib/ 本地 ASR 运行时痕迹清零', () {
    test('正控：确实扫到了 lib 源码', () {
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
      ]) {
        expect(
          File(p.join('lib', name)).existsSync(),
          isTrue,
          reason: '被审计的 ASR 客户端文件必须存在：$name',
        );
      }
    });

    test('没有 asr/env、asr/models、.venv、python、asr_helper 等运行时路径', () {
      // 这些字符串一旦重新出现，说明有人把「本地 ASR helper」又接回了 App。
      const forbidden = <String>[
        'asr/env',
        'asr/models',
        'asr/serve',
        'asr/docs',
        '.venv',
        'venv/',
        'python',
        'asr_helper',
        'asr/scripts',
        'soundcore_asr_', // 旧的环境变量前缀
        'asr_python',
      ];
      final hits = <String>[];
      readAll(dartFiles).forEach((path, source) {
        final lower = source.toLowerCase();
        for (final needle in forbidden) {
          if (lower.contains(needle)) {
            hits.add('$path ← "$needle"');
          }
        }
      });
      expect(
        hits,
        isEmpty,
        reason:
            'lib/ 必须保持纯客户端；命中即本地运行时被重新耦合：\n${hits.join('\n')}',
      );
    });

    test('ASR 源码不解析任何模型/解释器路径', () {
      final asrFiles = dartFiles.where(isAsrSource).toList();
      expect(asrFiles, isNotEmpty);
      for (final file in asrFiles) {
        final source = file.readAsStringSync();
        for (final pattern in const [
          'models/',
          'checkpoint',
          'GGUF',
          'whisper',
          'funasr',
          'sensevoice',
        ]) {
          expect(
            source.toLowerCase(),
            isNot(contains(pattern.toLowerCase())),
            reason: '${rel(file)} 不得引用本地模型（$pattern）',
          );
        }
      }
    });

    test('ASR 预设表与目录是纯数据：无文件/进程 I/O、不引用本地模型目录', () {
      // 预设表/目录刻意不叫 asr_*.dart：它们要列出第三方模型 id（例如 whisper
      // 系列），而上面那条用例对 asr_* 文件禁掉这些字样。这里把「它们也
      // 不能变成运行时耦合」钉成门禁：只允许纯常量与代码合成的测试音。
      final presetFiles = <File>[
        File(p.join('lib', 'platform', 'transcription_presets.dart')),
        File(
          p.join('lib', 'platform', 'transcription_provider_catalog.dart'),
        ),
      ];
      for (final file in presetFiles) {
        expect(
          file.existsSync(),
          isTrue,
          reason: 'ASR 预设/目录必须留在 lib/platform 的纯数据文件里',
        );
        final lower = file.readAsStringSync().toLowerCase();
        for (final forbidden in const [
          'File(',
          'Process.',
          'models/',
          'GGUF',
          'checkpoint',
          'asr/env',
          'python',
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
      expect(urls, hasLength(16), reason: '两份文件的非空预设 baseUrl 都必须能被扫描到');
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

  group('--parent-pid 只属于桥接 helper', () {
    test('全 lib 只有 bridge_service.dart 使用 --parent-pid', () {
      final owners = <String>[];
      readAll(dartFiles).forEach((path, source) {
        if (source.contains('--parent-pid')) owners.add(path);
      });
      expect(
        owners,
        [
          'lib/platform/bridge_service.dart',
          'lib/platform/transcription_engine_service.dart',
        ],
        reason:
            '--parent-pid 是 pcm2blackhole 的父进程看门狗参数；本地转写引擎'
            '监督器是唯一新增的属主；ASR 客户端代码不得携带本地子进程参数',
      );
    });

    test('lib/platform 只有桥接与本地引擎监督器启动子进程', () {
      final owners = <String>[];
      final platformFiles = dartFiles.where(
        (file) => inDir(file, 'lib/platform'),
      );
      readAll(platformFiles).forEach((path, source) {
        if (RegExp(
          r'\bProcess\.(start|run|startSync|runSync)\b',
        ).hasMatch(source)) {
          owners.add(path);
        }
      });
      expect(
        owners,
        [
          'lib/platform/bridge_service.dart',
          'lib/platform/transcription_engine_service.dart',
        ],
        reason:
            '本地转写引擎监督器是唯一新增的子进程属主；asr_service/** 仍是纯客户端',
      );
    });

    test('该文件确实是 pcm2blackhole 桥接（不是 ASR helper）', () {
      final bridge = File(
        p.join('lib', 'platform', 'bridge_service.dart'),
      ).readAsStringSync();
      expect(bridge, contains('pcm2blackhole'));
      expect(bridge, contains('--tcp'));
      expect(bridge.toLowerCase(), isNot(contains('asr')));
    });

    test('ASR 文件与设置页的 ASR 段都不含 parent-pid', () {
      for (final file in dartFiles.where(isAsrOrSettingsSource)) {
        expect(
          file.readAsStringSync(),
          isNot(contains('parent-pid')),
          reason: '${rel(file)} 不得携带本地进程参数',
        );
      }
    });
  });

  group('ASR 只在进程内做网络 I/O', () {
    test('lib/**/asr_*.dart 不启动/执行子进程', () {
      for (final file in dartFiles.where(isAsrSource)) {
        final source = file.readAsStringSync();
        for (final forbidden in const [
          'Process.start',
          'Process.run',
          'Process.startSync',
          'Process.runSync',
        ]) {
          expect(
            source,
            isNot(contains(forbidden)),
            reason: '${rel(file)} 必须保持纯网络客户端（命中 $forbidden）',
          );
        }
      }
    });

    test('传输层用 HttpClient / WebSocket，指向 HTTP 服务而不是本地设备', () {
      final transport = File(
        p.join('lib', 'platform', 'asr_transport.dart'),
      ).readAsStringSync();
      expect(transport, contains('HttpClient'));
      expect(transport, contains('WebSocket.fromUpgradedSocket'));
      expect(transport, contains('Authorization'));
      expect(transport.toLowerCase(), isNot(contains('executable')));
      expect(transport.toLowerCase(), isNot(contains('stdout')));
    });

    test('AsrService 的产物只有日志文件，不落模型/音频缓存', () {
      final serviceParts = Directory(
        p.join('lib', 'platform', 'asr_service'),
      )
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
      final fileWrites = RegExp(
        r'(?<![A-Za-z0-9_])File\(([^)]*)\)',
      ).allMatches(service).map((m) => m.group(1)!.trim()).toList();
      expect(
        fileWrites,
        hasLength(1),
        reason: 'AsrService 只应有一个 File 构造：诊断日志；实际：$fileWrites',
      );
      expect(fileWrites.single, contains('soundcore-asr.log'));
    });
  });
}
