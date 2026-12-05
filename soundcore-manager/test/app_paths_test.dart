import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// `flutter_test_config.dart` sets a per-file fallback root; these tests
/// exercise AppPaths' own priority rules, so they own both seams explicitly.
const _channel = MethodChannel('plugins.flutter.io/path_provider');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandbox;
  Directory? savedRoot;
  Directory? savedFallback;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('anker_paths_test_');
    savedRoot = AppPaths.debugRootOverride;
    savedFallback = AppPaths.debugFallbackRoot;
    AppPaths.debugRootOverride = null;
    AppPaths.debugFallbackRoot = null;
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    AppSettingsStore.debugFileOverride = null;
    AppPaths.debugRootOverride = savedRoot;
    AppPaths.debugFallbackRoot = savedFallback;
    try {
      await sandbox.delete(recursive: true);
    } catch (_) {}
  });

  void mockProvider({String? documents, String? support, String? temp}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          return switch (call.method) {
            'getApplicationDocumentsDirectory' => documents,
            'getApplicationSupportDirectory' => support,
            'getTemporaryDirectory' => temp,
            _ => null,
          };
        });
  }

  test('debugRootOverride wins over a working provider', () async {
    mockProvider(
      documents: p.join(sandbox.path, 'docs'),
      support: p.join(sandbox.path, 'support'),
      temp: p.join(sandbox.path, 'temp'),
    );
    final override = Directory(p.join(sandbox.path, 'override'))..createSync();
    AppPaths.debugRootOverride = override;

    expect((await AppPaths.documentsDirectory()).path, override.path);
    expect((await AppPaths.supportDirectory()).path, override.path);
    expect((await AppPaths.temporaryDirectory()).path, override.path);
    expect(
      (await AppPaths.exportsDirectory()).path,
      p.join(override.path, 'AnkerRecorder', 'exports'),
    );
    expect(
      (await AppPaths.shareDirectory()).path,
      p.join(override.path, 'AnkerRecorder', 'share'),
    );
  });

  test('path_provider failure uses debugFallbackRoot', () async {
    final fallback = Directory(p.join(sandbox.path, 'fallback'))..createSync();
    AppPaths.debugFallbackRoot = fallback;

    expect((await AppPaths.documentsDirectory()).path, fallback.path);
    expect((await AppPaths.supportDirectory()).path, fallback.path);
    expect((await AppPaths.temporaryDirectory()).path, fallback.path);
    expect(
      (await AppPaths.documentsFile('app_settings.json')).path,
      p.join(fallback.path, 'AnkerRecorder', 'app_settings.json'),
    );
  });

  test('a working provider wins over debugFallbackRoot', () async {
    final documents = p.join(sandbox.path, 'docs');
    mockProvider(documents: documents, support: p.join(sandbox.path, 'sup'));
    AppPaths.debugFallbackRoot = Directory(p.join(sandbox.path, 'fallback'));

    expect((await AppPaths.documentsDirectory()).path, documents);
  });

  test(
    'unconfigured flutter test never resolves the shared AnkerRecorder tree',
    () async {
      expect(Platform.environment['FLUTTER_TEST'], 'true');

      final first = await AppPaths.documentsDirectory();
      final second = await AppPaths.temporaryDirectory();

      expect(second.path, first.path, reason: 'one cached root per process');
      expect(p.basename(first.path), startsWith('anker_test_unconfigured_'));
      expect(
        p.basename(first.path),
        isNot('AnkerRecorder'),
        reason: 'a shared AnkerRecorder root is exactly the D13 bug',
      );
      expect(p.isWithin(Directory.systemTemp.path, first.path), isTrue);
      expect(await first.exists(), isTrue);

      await first.delete(recursive: true);
    },
  );

  test(
    'exports/share are resolved without creating, ensure* creates',
    () async {
      final override = Directory(p.join(sandbox.path, 'root'))..createSync();
      AppPaths.debugRootOverride = override;

      final exports = await AppPaths.exportsDirectory();
      expect(await exports.exists(), isFalse);
      final share = await AppPaths.shareDirectory();
      expect(await share.exists(), isFalse);

      final ensuredExports = await AppPaths.ensureExportsDirectory();
      expect(ensuredExports.path, exports.path);
      expect(await ensuredExports.exists(), isTrue);

      final ensuredShare = await AppPaths.ensureShareDirectory();
      expect(ensuredShare.path, share.path);
      expect(await ensuredShare.exists(), isTrue);
    },
  );

  test('documents, support and temp stay separate bases', () async {
    final documents = p.join(sandbox.path, 'Documents');
    final support = p.join(sandbox.path, 'Support');
    final temp = p.join(sandbox.path, 'Temp');
    mockProvider(documents: documents, support: support, temp: temp);

    final settings = await AppPaths.documentsFile('app_settings.json');
    final keys = await AppPaths.supportFile('realtime_file_keys.json');
    final share = await AppPaths.ensureShareDirectory();

    expect(
      settings.path,
      p.join(documents, 'AnkerRecorder', 'app_settings.json'),
    );
    expect(
      keys.path,
      p.join(support, 'AnkerRecorder', 'realtime_file_keys.json'),
    );
    expect(share.path, p.join(temp, 'AnkerRecorder', 'share'));

    // Realtime keys must stay in Support and share sidecars in Temp; moving
    // either into Documents would change the upgrade-visible layout.
    expect(p.isWithin(documents, keys.path), isFalse);
    expect(p.isWithin(documents, share.path), isFalse);
    expect(p.isWithin(support, settings.path), isFalse);
    expect(p.isWithin(temp, settings.path), isFalse);
  });

  test(
    'a file-level store override still wins over debugRootOverride',
    () async {
      final override = Directory(p.join(sandbox.path, 'root'))..createSync();
      AppPaths.debugRootOverride = override;
      final explicit = File(p.join(sandbox.path, 'explicit_settings.json'));
      AppSettingsStore.debugFileOverride = explicit;

      await AppSettingsStore.save(AppSettings());

      expect(await explicit.exists(), isTrue);
      expect(
        await Directory(p.join(override.path, 'AnkerRecorder')).exists(),
        isFalse,
        reason:
            'the store must not touch AppPaths when its own override is set',
      );
    },
  );
}
