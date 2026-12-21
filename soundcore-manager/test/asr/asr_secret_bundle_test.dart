import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;
  const channel = MethodChannel(KeychainAsrSecretStore.channelName);

  setUpAll(() async {
    root = await installAppTestRoot('anker_secret_bundle_');
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await removeAppTestRoot(root);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  File secretFile(String profileId) => File(
    p.join(
      root.root.path,
      AppPaths.appDirName,
      'asr_secrets',
      '$profileId.json',
    ),
  );

  group('AsrSecretBundle model', () {
    test('omits empty fields, parses missing fields as empty', () {
      const bundle = AsrSecretBundle(
        apiKey: 'sk-1',
        appId: 'app-1',
        apiSecret: '',
        accessToken: 'tok-1',
      );
      expect(bundle.toJson(), {
        'apiKey': 'sk-1',
        'appId': 'app-1',
        'accessToken': 'tok-1',
      });
      expect(bundle.toJson().containsKey('apiSecret'), isFalse);
      final parsed = AsrSecretBundle.tryParse(bundle.toJsonString())!;
      expect(parsed.apiKey, 'sk-1');
      expect(parsed.appId, 'app-1');
      expect(parsed.apiSecret, '');
      expect(parsed.accessToken, 'tok-1');
      expect(parsed, bundle);
      expect(AsrSecretBundle.parseOrEmpty('not json'), AsrSecretBundle.empty);
      expect(AsrSecretBundle.tryParse('{"apiKey": 3}'), isNull);
      expect(AsrSecretBundle.tryParse('[]'), isNull);
    });

    test('rejects control characters, spaces and non-ASCII in any field', () {
      for (final bad in <String>[
        'sk 1',
        'sk\n1',
        'sk\t1',
        'sk\u0000',
        'sk\u007f',
        'sk-密钥',
      ]) {
        final bundle = AsrSecretBundle(apiKey: bad);
        expect(bundle.isValid, isFalse, reason: bad);
        expect(bundle.invalidFields, contains('apiKey'), reason: bad);
      }
      const valid = AsrSecretBundle(
        apiKey: r'!~#$%&()*+,-./:;<=>?@[]^_{}|',
        appId: 'app-id_1.2',
        apiSecret: 'secret==',
        accessToken: 'token+/=',
      );
      expect(valid.isValid, isTrue);
      expect(valid.invalidFields, isEmpty);
    });
  });

  group('Keychain bundle store and account support', () {
    late Map<String, String> items;
    late List<MethodCall> calls;

    setUp(() {
      items = <String, String>{};
      calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            final args = call.arguments is Map
                ? Map<String, Object?>.from(call.arguments as Map)
                : const <String, Object?>{};
            final account = args['account'] as String? ?? 'api-key';
            switch (call.method) {
              case 'probe':
                return <String, Object?>{'available': true, 'status': 0};
              case 'get':
                return items[account];
              case 'set':
                items[account] = args['value'] as String;
                return true;
              case 'delete':
                items.remove(account);
                return null;
              case 'exists':
                return items.containsKey(account);
            }
            throw MissingPluginException();
          });
    });

    test('default account falls back to api-key and keeps legacy call shapes', () async {
      final store = KeychainAsrSecretStore();
      expect(store.accountName, 'api-key');
      expect(store.usesDefaultAccount, isTrue);
      expect(await store.read(), isNull);
      expect(calls.last.arguments, isNull);

      expect(await store.write('sk-default'), isTrue);
      expect(calls.last.method, 'set');
      expect(calls.last.arguments, {'value': 'sk-default'});
      expect(items['api-key'], 'sk-default');

      expect(await store.read(), 'sk-default');
      expect(calls.last.method, 'get');
      expect(calls.last.arguments, isNull);

      expect(await store.exists(), isTrue);
      expect(calls.last.method, 'exists');
      // Default-account exists deliberately sends no account argument so the
      // native side can check the legacy services without reading a secret.
      expect(calls.last.arguments, isNull);

      expect(await store.deleteWithResult(), isTrue);
      expect(calls.last.method, 'delete');
      expect(calls.last.arguments, isNull);
      expect(items.containsKey('api-key'), isFalse);
    });

    test('explicit account passes account on get/set/delete', () async {
      final store = KeychainAsrSecretStore(account: 'profile.p_abc12345');
      expect(store.accountName, 'profile.p_abc12345');
      expect(store.usesDefaultAccount, isFalse);
      expect(await store.write('sk-profile'), isTrue);
      expect(calls.last.arguments, {
        'value': 'sk-profile',
        'account': 'profile.p_abc12345',
      });
      expect(await store.read(), 'sk-profile');
      expect(calls.last.arguments, {'account': 'profile.p_abc12345'});
      expect(await store.deleteWithResult(), isTrue);
      expect(calls.last.arguments, {'account': 'profile.p_abc12345'});
      expect(items.containsKey('profile.p_abc12345'), isFalse);
    });

    test('bundle store stores one JSON string under profile account', () async {
      const bundle = AsrSecretBundle(
        appId: 'app-42',
        apiSecret: 'sec-42',
        apiKey: 'key-42',
      );
      final store = KeychainAsrSecretBundleStore(profileId: 'p_abc12345');
      expect(store.account, 'profile.p_abc12345');
      expect(KeychainAsrSecretBundleStore.accountFor('p_abc12345'),
          'profile.p_abc12345');

      expect(await store.exists(), isFalse);
      expect(await store.write(bundle), isTrue);
      expect(calls.last.method, 'set');
      expect(calls.last.arguments, {
        'value': bundle.toJsonString(),
        'account': 'profile.p_abc12345',
      });
      expect(items['profile.p_abc12345'], bundle.toJsonString());
      expect(await store.exists(), isTrue);
      expect(await store.read(), bundle);
      expect(calls.last.method, 'get');
      expect(calls.last.arguments, {'account': 'profile.p_abc12345'});

      await store.delete();
      expect(calls.last.method, 'delete');
      expect(calls.last.arguments, {'account': 'profile.p_abc12345'});
      expect(await store.exists(), isFalse);
    });

    test('bundle store rejects invalid bundle before touching channel', () async {
      final store = KeychainAsrSecretBundleStore(profileId: 'p_abc12345');
      expect(
        await store.write(const AsrSecretBundle(apiKey: 'bad key')),
        isFalse,
      );
      expect(
        await store.write(const AsrSecretBundle(appId: 'a\nb')),
        isFalse,
      );
      expect(await store.write(AsrSecretBundle.empty), isFalse);
      expect(calls.where((call) => call.method == 'set'), isEmpty);
    });

    test('bundle store treats malformed stored JSON as no secret', () async {
      items['profile.p_abc12345'] = '{not json';
      final store = KeychainAsrSecretBundleStore(profileId: 'p_abc12345');
      expect(await store.read(), isNull);
    });
  });

  group('FileAsrSecretBundleStore', () {
    test('writes 0600 JSON atomically, reads, deletes and reports exists', () async {
      const profileId = 'p_file12345';
      final path = secretFile(profileId);
      if (await path.exists()) await path.delete();
      final store = FileAsrSecretBundleStore(profileId: profileId);
      const bundle = AsrSecretBundle(
        apiKey: 'sk-file',
        appId: 'app-file',
        apiSecret: 'sec-file',
        accessToken: 'tok-file',
      );

      final probe = await store.probe();
      expect(probe.available, isTrue);
      expect(await store.exists(), isFalse);
      expect(await store.read(), isNull);
      expect(await store.write(bundle), isTrue);
      expect(await path.exists(), isTrue);
      final mode = (await path.stat()).mode & 0x1FF;
      expect(mode, FileAsrSecretStore.ownerReadWriteMode,
          reason: 'secret file must be 0600');
      expect(await path.readAsString(), bundle.toJsonString());
      expect(await store.exists(), isTrue);
      expect(await store.read(), bundle);

      expect(await store.deleteWithResult(), isTrue);
      expect(await path.exists(), isFalse);
      expect(await store.exists(), isFalse);
      await store.delete(); // idempotent
    });

    test('rejects invalid bundle and leaves no file', () async {
      const profileId = 'p_reject123';
      final path = secretFile(profileId);
      if (await path.exists()) await path.delete();
      final store = FileAsrSecretBundleStore(profileId: profileId);
      expect(await store.write(AsrSecretBundle.empty), isFalse);
      expect(await store.write(const AsrSecretBundle(apiKey: 'a b')), isFalse);
      expect(await path.exists(), isFalse);
      expect(await store.read(), isNull);
    });

    test('corrupt JSON reads as null', () async {
      const profileId = 'p_corrupt123';
      final path = secretFile(profileId);
      await path.parent.create(recursive: true);
      await path.writeAsString('{oops');
      final store = FileAsrSecretBundleStore(profileId: profileId);
      expect(await store.read(), isNull);
    });

    test('bundleStoreForSecretRef resolves scoped refs only', () {
      expect(bundleStoreForSecretRef('keychain:p_abc12345'),
          isA<KeychainAsrSecretBundleStore>());
      expect(bundleStoreForSecretRef('file0600:p_abc12345'),
          isA<FileAsrSecretBundleStore>());
      expect(bundleStoreForSecretRef('memory:p_abc12345'),
          isA<MemoryAsrSecretBundleStore>());
      expect(bundleStoreForSecretRef('legacy-keychain'), isNull);
      expect(bundleStoreForSecretRef('legacy-file0600'), isNull);
      expect(bundleStoreForSecretRef(null), isNull);
      expect(bundleStoreForSecretRef('bad'), isNull);
    });
  });

  group('AppPaths secret bundle paths', () {
    test('stay under support/AnkerRecorder/asr_secrets and reject traversal', () async {
      final dir = await AppPaths.asrSecretsDirectory();
      expect(
        p.equals(
          dir.path,
          p.join(
            root.root.path,
            AppPaths.appDirName,
            'asr_secrets',
          ),
        ),
        isTrue,
      );
      await expectLater(
        AppPaths.asrSecretBundleFile('../escape'),
        throwsArgumentError,
      );
      final file = await AppPaths.asrSecretBundleFile('p_safe12345');
      expect(p.basename(file.path), 'p_safe12345.json');
    });
  });
}
