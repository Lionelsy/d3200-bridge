import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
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
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('built-in failure copy follows the active locale on the same value', () {
    final health = _fold(['device not found: soundcore Work']);
    expect(health.detail, zh.healthDetailDriverMissing('soundcore Work'));
    expect(health.reason, zh.healthDetailDriverMissing('soundcore Work'));
    expect(health.nextStep, zh.healthNextStepReinstallDriver);
    expect(health.label, zh.healthLabelFailed);

    AppL10n.apply(const Locale('en'));
    expect(health.detail, en.healthDetailDriverMissing('soundcore Work'));
    expect(health.reason, en.healthDetailDriverMissing('soundcore Work'));
    expect(health.nextStep, en.healthNextStepReinstallDriver);
    expect(health.label, en.healthLabelFailed);

    AppL10n.apply(const Locale('zh'));
    expect(health.reason, zh.healthDetailDriverMissing('soundcore Work'));
  });

  test('retrying suffix is projected once in both locales', () {
    final health = _fold([
      'device not found: soundcore Work',
      '[Bridge] helper exited (code 1) after 0s',
    ]);
    final zhSuffix = zh.healthRetryingSuffix;
    expect(
      health.detail,
      '${zh.healthDetailDriverMissing('soundcore Work')}$zhSuffix',
    );
    expect(health.reason, health.detail);
    expect(health.nextStep, zh.healthNextStepReinstallDriver);
    expect(health.detail, isNot(contains('$zhSuffix$zhSuffix')));

    AppL10n.apply(const Locale('en'));
    final enSuffix = en.healthRetryingSuffix;
    expect(
      health.detail,
      '${en.healthDetailDriverMissing('soundcore Work')} $enSuffix',
    );
    expect(
      health.detail,
      'Virtual sound card soundcore Work not found. Check the driver. '
      '(retrying)',
    );
    expect(health.reason, health.detail);
    expect(health.nextStep, en.healthNextStepReinstallDriver);
    expect(health.detail, isNot(contains('$enSuffix$enSuffix')));
    expect(health.detail, isNot(contains('.$enSuffix')));
  });

  test('built-in retrying details do not repeat the retrying marker', () {
    final health = _fold([
      'engine start failed: Error Domain=com.apple.coreaudio.avfaudio '
          'Code=-10851 "(null)"',
      '[Bridge] helper exited (code 1) after 0s',
    ]);
    expect(health.detail, zh.healthDetailEngineStartFailed);
    expect(health.detail, isNot(contains('正在重试（正在重试）')));

    AppL10n.apply(const Locale('en'));
    final enSuffix = en.healthRetryingSuffix;
    expect(health.detail, en.healthDetailEngineStartFailed);
    expect(health.detail, 'Audio engine failed to start; retrying');
    expect(health.detail, isNot(contains('$enSuffix$enSuffix')));
    expect(RegExp(r'retrying.*retrying', caseSensitive: false).hasMatch(
      health.detail!,
    ), isFalse);
  });

  test('repeated retries do not stack the suffix', () {
    final health = _fold([
      'device not found: soundcore Work',
      '[Bridge] helper exited (code 1) after 0s',
      'device not found: soundcore Work',
      '[Bridge] helper exited (code 1) after 0s',
    ]);
    final suffix = zh.healthRetryingSuffix;
    final detail = health.detail!;
    expect(detail, endsWith(suffix));
    expect(detail, isNot(contains('$suffix$suffix')));
    expect(detail, '${zh.healthDetailDriverMissing('soundcore Work')}$suffix');
  });

  test('labels, starting state and axis summary follow the locale', () {
    expect(const BridgeHealth.starting().label, zh.healthLabelStarting);
    expect(const BridgeHealth.starting().reason, zh.healthStarting);
    expect(const BridgeHealth.starting().nextStep, zh.healthNextStepWaitStart);

    final green = _fold([
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
      '[Bridge] monitor listening on soundcore Work',
      '[Bridge] connected to 127.0.0.1:17890',
    ]);
    expect(green.endToEndReady, isTrue);
    expect(green.reason, isNull);
    expect(green.nextStep, isNull);
    expect(green.label, zh.healthLabelNormal);
    expect(
      green.axisSummary,
      zh.healthAxisSummary(
        zh.healthLabelNormal,
        zh.healthLabelNormal,
        zh.healthLabelNormal,
      ),
    );
    expect(green.detail, zh.healthDetailReadbackOk);

    AppL10n.apply(const Locale('en'));
    expect(green.label, en.healthLabelNormal);
    expect(
      green.axisSummary,
      en.healthAxisSummary(
        en.healthLabelNormal,
        en.healthLabelNormal,
        en.healthLabelNormal,
      ),
    );
    expect(green.detail, en.healthDetailReadbackOk);
    expect(const BridgeHealth.starting().label, en.healthLabelStarting);
    expect(const BridgeHealth.starting().reason, en.healthStarting);
    expect(const BridgeHealth.starting().nextStep, en.healthNextStepWaitStart);

    final idle = _fold([
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
      '[Bridge] monitor listening on soundcore Work',
      '[Bridge] connected to 127.0.0.1:17890',
      '[Bridge] monitor sleeping',
    ]);
    expect(idle.label, en.healthLabelNormalIdle);
    expect(idle.detail, en.healthDetailReadbackIdle);
  });

  test('partial axes and permission degradation localize reason and next step', () {
    final partial = _fold([
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
    ]);
    expect(partial.endToEndReady, isFalse);
    expect(partial.label, zh.healthLabelNotReady);
    expect(partial.reason, zh.healthReasonTcpNotReady);
    expect(partial.nextStep, zh.healthNextStepCheckPort);

    AppL10n.apply(const Locale('en'));
    expect(partial.label, en.healthLabelNotReady);
    expect(partial.reason, en.healthReasonTcpNotReady);
    expect(partial.nextStep, en.healthNextStepCheckPort);

    final permission = _fold([
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
      '[Bridge] monitor listening on soundcore Work',
      '[Bridge] connected to 127.0.0.1:17890',
      '[Bridge] microphone permission denied; watchdog disabled',
    ]);
    expect(permission.endToEndReady, isFalse);
    expect(permission.label, en.healthLabelNormalLimited);
    expect(permission.reason, en.healthMicPermissionReason);
    expect(permission.nextStep, en.healthMicPermissionNextStep);
    expect(permission.detail, en.healthMicPermissionDetail);

    AppL10n.apply(const Locale('zh'));
    expect(permission.label, zh.healthLabelNormalLimited);
    expect(permission.reason, zh.healthMicPermissionReason);
    expect(permission.nextStep, zh.healthMicPermissionNextStep);
    expect(permission.detail, zh.healthMicPermissionDetail);
  });

  test('explicit overrides are returned unchanged in either locale', () {
    const health = BridgeHealth.failed(
      detail: 'explicit detail',
      reason: 'explicit reason',
      nextStep: 'explicit next step',
    );
    expect(health.detail, 'explicit detail');
    expect(health.reason, 'explicit reason');
    expect(health.nextStep, 'explicit next step');

    AppL10n.apply(const Locale('en'));
    expect(health.detail, 'explicit detail');
    expect(health.reason, 'explicit reason');
    expect(health.nextStep, 'explicit next step');
  });

  test('lastError stays the raw helper line in both locales', () {
    const driverLine = 'device not found: soundcore Work';
    final driver = _fold([driverLine]);
    expect(driver.lastError, driverLine);
    expect(driver.lastError, isNot(driver.reason));

    final retried = _fold([
      driverLine,
      '[Bridge] helper exited (code 1) after 0s',
    ]);
    expect(retried.lastError, driverLine);
    expect(retried.reason, isNot(driverLine));

    AppL10n.apply(const Locale('en'));
    expect(driver.lastError, driverLine);
    expect(driver.reason, en.healthDetailDriverMissing('soundcore Work'));
    expect(driver.reason, isNot(driverLine));
    expect(retried.lastError, driverLine);
    expect(
      retried.reason,
      startsWith(en.healthDetailDriverMissing('soundcore Work')),
    );
    expect(retried.detail, endsWith(en.healthRetryingSuffix));
    expect(
      retried.detail,
      isNot(contains('${en.healthRetryingSuffix}${en.healthRetryingSuffix}')),
    );
  });

  test('equality is unaffected by the active locale', () {
    final health = _fold(['device not found: soundcore Work']);
    final twin = _fold(['device not found: soundcore Work']);

    expect(health, health);
    expect(health, twin);
    expect(health.hashCode, twin.hashCode);
    final cause = health.causeIdentity;
    expect(cause, isNotEmpty);

    AppL10n.apply(const Locale('en'));
    expect(health, health, reason: 'self-equality holds in English');
    expect(health, twin, reason: 'the same history compares equal in English');
    expect(health.hashCode, twin.hashCode);
    expect(
      health.causeIdentity,
      cause,
      reason: 'the dedupe identity does not depend on the locale',
    );
    expect(health.reason, en.healthDetailDriverMissing('soundcore Work'));
    expect(health.reason, isNot(zh.healthDetailDriverMissing('soundcore Work')));
  });

  test('default failed next step localizes while explicit detail stays raw', () {
    const health = BridgeHealth.failed(detail: 'explicit detail');
    expect(health.detail, 'explicit detail');
    expect(health.reason, 'explicit detail');
    expect(health.nextStep, zh.homeBridgeNoticeFallback);

    AppL10n.apply(const Locale('en'));
    expect(health.detail, 'explicit detail');
    expect(health.reason, 'explicit detail');
    expect(health.nextStep, en.homeBridgeNoticeFallback);
    expect(health.nextStep, isNot(zh.homeBridgeNoticeFallback));
  });

  test('degraded readback axis summary and cause localize together', () {
    final health = _fold([
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
      '[Bridge] connected to 127.0.0.1:17890',
      '[Bridge] monitor start failed: boom',
    ]);
    expect(health.label, zh.healthLabelNormalLimited);
    expect(health.reason, zh.healthDetailMonitorIssue);
    expect(health.nextStep, zh.healthNextStepCheckMic);
    expect(
      health.axisSummary,
      zh.healthAxisSummary(
        zh.healthLabelNormal,
        zh.healthLabelNormal,
        zh.healthAxisDegraded,
      ),
    );

    AppL10n.apply(const Locale('en'));
    expect(health.label, en.healthLabelNormalLimited);
    expect(health.reason, en.healthDetailMonitorIssue);
    expect(health.nextStep, en.healthNextStepCheckMic);
    expect(
      health.axisSummary,
      en.healthAxisSummary(
        en.healthLabelNormal,
        en.healthLabelNormal,
        en.healthAxisDegraded,
      ),
    );
    expect(
      health.axisSummary,
      isNot(
        zh.healthAxisSummary(
          zh.healthLabelNormal,
          zh.healthLabelNormal,
          zh.healthAxisDegraded,
        ),
      ),
    );
  });
}
