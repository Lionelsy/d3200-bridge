import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_notify.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

BridgeHealth _fold(Iterable<String> lines) {
  var health = const BridgeHealth.starting();
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('cause is stable, non-empty and separates unrelated states', () {
    final driver = _fold(['device not found: soundcore Work']);
    final tcp = _fold(['[Bridge] could not connect to 127.0.0.1:17890']);
    const partial = BridgeHealth.ready(engineAxis: BridgeAxisState.up);
    const emptyDetail = BridgeHealth.failed(detail: '');

    final driverCause = bridgeUnhealthyCause(driver);
    expect(driverCause, isNotEmpty);
    expect(bridgeUnhealthyCause(driver), driverCause);
    expect(driverCause, isNot(bridgeUnhealthyCause(tcp)));
    expect(driverCause, isNot(bridgeUnhealthyCause(partial)));
    expect(bridgeUnhealthyCause(partial), isNotEmpty);
    expect(bridgeUnhealthyCause(emptyDetail), isNotEmpty);
  });

  test('retry transitions and locale switches keep a built-in cause stable', () {
    final before = _fold(['device not found: soundcore Work']);
    final retrying = nextBridgeHealth(
      before,
      '[Bridge] helper exited (code 1) after 0s',
    );
    final cause = bridgeUnhealthyCause(before);
    expect(cause, isNotEmpty);
    expect(bridgeUnhealthyCause(retrying), cause);

    AppL10n.apply(const Locale('en'));
    expect(before.reason, contains('Virtual sound card'));
    expect(bridgeUnhealthyCause(before), cause);
    expect(bridgeUnhealthyCause(retrying), cause);
  });

  test('legacy retry wording in explicit copy is normalized', () {
    const withClause = BridgeHealth.failed(
      detail: '桥接进程已退出，正在重试',
      failureKind: BridgeFailureKind.exit,
    );
    const withoutClause = BridgeHealth.failed(
      detail: '桥接进程已退出',
      failureKind: BridgeFailureKind.exit,
    );
    expect(
      bridgeUnhealthyCause(withClause),
      bridgeUnhealthyCause(withoutClause),
    );

    const withSuffix = BridgeHealth.failed(
      detail: '未找到虚拟声卡 soundcore Work，请检查驱动（正在重试）',
      failureKind: BridgeFailureKind.driver,
    );
    const withoutSuffix = BridgeHealth.failed(
      detail: '未找到虚拟声卡 soundcore Work，请检查驱动',
      failureKind: BridgeFailureKind.driver,
    );
    expect(
      bridgeUnhealthyCause(withSuffix),
      bridgeUnhealthyCause(withoutSuffix),
    );
  });

  test('degraded ready cause stays stable across locales', () {
    final permission = _fold([
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
      '[Bridge] monitor listening on soundcore Work',
      '[Bridge] connected to 127.0.0.1:17890',
      '[Bridge] microphone permission denied; watchdog disabled',
    ]);
    final cause = bridgeUnhealthyCause(permission);
    expect(cause, isNotEmpty);

    AppL10n.apply(const Locale('en'));
    expect(permission.reason, isNot(zh.healthMicPermissionReason));
    expect(bridgeUnhealthyCause(permission), cause);
  });
}
