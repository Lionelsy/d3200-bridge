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
      final asrFiles = dartFiles
          .where((file) => p.basename(file.path).startsWith('asr_'))
          .toList();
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
  });

  group('--parent-pid 只属于桥接 helper', () {
    test('全 lib 只有 bridge_service.dart 使用 --parent-pid', () {
      final owners = <String>[];
      readAll(dartFiles).forEach((path, source) {
        if (source.contains('--parent-pid')) owners.add(path);
      });
      expect(
        owners,
        ['lib/platform/bridge_service.dart'],
        reason:
            '--parent-pid 是 pcm2blackhole 的父进程看门狗参数；ASR 是纯网络'
            '客户端，不得再出现本地子进程的生命周期参数',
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
      for (final file in dartFiles.where(
        (file) =>
            p.basename(file.path).startsWith('asr_') ||
            p.basename(file.path) == 'settings_screen.dart',
      )) {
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
      for (final file in dartFiles.where(
        (file) => p.basename(file.path).startsWith('asr_'),
      )) {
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
      final service = File(
        p.join('lib', 'platform', 'asr_service.dart'),
      ).readAsStringSync();
      // 唯一允许的磁盘写入：诊断日志（坑 11 的同类要求）。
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
