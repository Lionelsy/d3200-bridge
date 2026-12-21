import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(MethodChannelModelTransferPlatform.channelName);
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) handler;

  setUp(() {
    calls = <MethodCall>[];
    handler = (call) async => null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return handler(call);
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    ModelTransferPlatform.debugInstance = null;
  });

  test('channel and method names match the native contract', () {
    expect(
      MethodChannelModelTransferPlatform.channelName,
      'soundcore/modelTransfer',
    );
    expect(
      MethodChannelModelTransferPlatform.availableDiskBytesMethod,
      'availableDiskBytes',
    );
    expect(
      MethodChannelModelTransferPlatform.systemProxySettingsMethod,
      'systemProxySettings',
    );
    expect(
      MethodChannelModelTransferPlatform.beginActivityMethod,
      'beginActivity',
    );
    expect(MethodChannelModelTransferPlatform.endActivityMethod, 'endActivity');
    expect(MethodChannelModelTransferPlatform.proxyHostKeys, <String>[
      'httpProxy',
      'httpsProxy',
      'socksProxy',
    ]);
    expect(MethodChannelModelTransferPlatform.proxyPortKeys, <String>[
      'httpPort',
      'httpsPort',
      'socksPort',
    ]);
    expect(
      MethodChannelModelTransferPlatform.proxyAutoConfigKey,
      'proxyAutoConfig',
    );
  });

  test(
    'availableDiskBytes passes the path and returns the int reply',
    () async {
      handler = (call) async => 123456789;
      const platform = MethodChannelModelTransferPlatform();
      final result = await platform.availableDiskBytes('/tmp/models');
      expect(result, 123456789);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'availableDiskBytes');
      expect(calls.single.arguments, <String, Object?>{'path': '/tmp/models'});
    },
  );

  test(
    'availableDiskBytes rejects malformed replies with PlatformException',
    () async {
      const platform = MethodChannelModelTransferPlatform();
      for (final reply in <Object?>[null, '123', 12.5, true]) {
        handler = (call) async => reply;
        await expectLater(
          platform.availableDiskBytes('/tmp/models'),
          throwsA(isA<PlatformException>()),
          reason: 'reply=$reply',
        );
      }
    },
  );

  test('availableDiskBytes surfaces native PlatformException', () async {
    handler = (call) async {
      throw PlatformException(code: 'invalid_path', message: 'no such path');
    };
    const platform = MethodChannelModelTransferPlatform();
    await expectLater(
      platform.availableDiskBytes('/missing'),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'invalid_path'),
      ),
    );
  });

  test('systemProxySettings parses allowed keys and drops unknown/malformed values', () async {
    handler = (call) async => <Object?, Object?>{
      'httpProxy': ' 127.0.0.1 ',
      'httpPort': 7890,
      'httpsProxy': 'proxy.local',
      'httpsPort': 8443,
      'socksProxy': '',
      'socksPort': 0,
      'autoConfigUrl': 'http://pac.invalid/proxy.pac',
      'unknown': 'ignored',
    };
    const platform = MethodChannelModelTransferPlatform();
    final settings = await platform.systemProxySettings();
    expect(calls.single.method, 'systemProxySettings');
    expect(calls.single.arguments, isNull);
    expect(settings, <String, Object?>{
      'httpProxy': '127.0.0.1',
      'httpPort': 7890,
      'httpsProxy': 'proxy.local',
      'httpsPort': 8443,
    });
  });

  test(
    'systemProxySettings keeps proxyAutoConfig only when true',
    () async {
      const platform = MethodChannelModelTransferPlatform();
      handler = (call) async => <Object?, Object?>{
        'proxyAutoConfig': true,
        'httpPort': 'bad',
        'unknown': true,
      };
      expect(await platform.systemProxySettings(), <String, Object?>{
        'proxyAutoConfig': true,
      });

      for (final value in <Object?>[false, 1, 'true', null]) {
        handler = (call) async => <String, Object?>{'proxyAutoConfig': value};
        expect(
          await platform.systemProxySettings(),
          isEmpty,
          reason: 'proxyAutoConfig=$value',
        );
      }
    },
  );

  test(
    'systemProxySettings returns an empty map when no proxy is configured',
    () async {
      const platform = MethodChannelModelTransferPlatform();
      handler = (call) async => <String, Object?>{};
      expect(await platform.systemProxySettings(), isEmpty);

      handler = (call) async => null;
      expect(await platform.systemProxySettings(), isEmpty);
    },
  );

  test('systemProxySettings rejects a non-map reply', () async {
    handler = (call) async => 'not a map';
    const platform = MethodChannelModelTransferPlatform();
    await expectLater(
      platform.systemProxySettings(),
      throwsA(isA<PlatformException>()),
    );
  });

  test('beginActivity sends the reason and returns the token id', () async {
    handler = (call) async => 42;
    const platform = MethodChannelModelTransferPlatform();
    final id = await platform.beginActivity('Local transcription');
    expect(id, 42);
    expect(calls.single.method, 'beginActivity');
    expect(calls.single.arguments, <String, Object?>{
      'reason': 'Local transcription',
    });
  });

  test('beginActivity rejects non-int replies', () async {
    handler = (call) async => '42';
    const platform = MethodChannelModelTransferPlatform();
    await expectLater(
      platform.beginActivity('x'),
      throwsA(isA<PlatformException>()),
    );
  });

  test('endActivity sends the id and accepts a null reply', () async {
    handler = (call) async => null;
    const platform = MethodChannelModelTransferPlatform();
    await platform.endActivity(42);
    expect(calls.single.method, 'endActivity');
    expect(calls.single.arguments, <String, Object?>{'id': 42});
  });

  test(
    'missing handler surfaces MissingPluginException to the caller',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      const platform = MethodChannelModelTransferPlatform();
      await expectLater(
        platform.availableDiskBytes('/tmp'),
        throwsA(isA<MissingPluginException>()),
      );
    },
  );

  test(
    'instance uses the method channel adapter unless overridden for tests',
    () async {
      expect(
        ModelTransferPlatform.instance,
        isA<MethodChannelModelTransferPlatform>(),
      );
      handler = (call) async => 7;
      expect(
        await ModelTransferPlatform.instance.availableDiskBytes('/tmp'),
        7,
      );

      final fake = _FakePlatform();
      ModelTransferPlatform.debugInstance = fake;
      expect(ModelTransferPlatform.instance, same(fake));
      expect(await ModelTransferPlatform.instance.beginActivity('r'), 9);
      expect(fake.lastReason, 'r');

      ModelTransferPlatform.debugInstance = null;
      expect(
        ModelTransferPlatform.instance,
        isA<MethodChannelModelTransferPlatform>(),
      );
    },
  );

  test('custom MethodChannel instance can be injected', () async {
    const customChannel = MethodChannel('test/customTransfer');
    final customCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(customChannel, (call) async {
          customCalls.add(call);
          return 5;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(customChannel, null),
    );
    const platform = MethodChannelModelTransferPlatform(channel: customChannel);
    final result = await platform.availableDiskBytes('/tmp');
    expect(result, 5);
    expect(customCalls.single.method, 'availableDiskBytes');
    expect(calls, isEmpty);
  });
}

class _FakePlatform implements ModelTransferPlatform {
  String? lastReason;
  int nextToken = 9;

  @override
  Future<int> availableDiskBytes(String path) async => 1 << 40;

  @override
  Future<Map<String, Object?>> systemProxySettings() async =>
      <String, Object?>{};

  @override
  Future<int> beginActivity(String reason) async {
    lastReason = reason;
    return nextToken++;
  }

  @override
  Future<void> endActivity(int id) async {}
}
