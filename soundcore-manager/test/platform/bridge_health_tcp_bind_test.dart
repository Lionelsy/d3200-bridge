// Bridge health for the app-side PCM listener bind failure: the kind-based
// value projects its copy from the ARB catalog in zh and en, keeps the failed
// state, axes and retry flag in equality, has a locale-independent cause
// identity distinct from a TCP connect failure, and alerts once per cause
// until the bridge recovers end to end.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_notify.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, String> _readArb(String path) {
  final decoded = jsonDecode(File(path).readAsStringSync());
  final arb = <String, String>{};
  for (final entry in (decoded as Map<String, dynamic>).entries) {
    final value = entry.value;
    if (value is String) arb[entry.key] = value;
  }
  return arb;
}

void main() {
  final zhArb = _readArb('lib/l10n/app_zh.arb');
  final enArb = _readArb('lib/l10n/app_en.arb');
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test(
    'tcpBindFailed projects detail, reason and nextStep from the ARB copy',
    () {
      const health = BridgeHealth.tcpBindFailed();

      AppL10n.apply(const Locale('zh'));
      expect(health.detail, zhArb['healthDetailTcpBindFailed']);
      expect(health.reason, zhArb['healthReasonTcpBindFailed']);
      expect(health.nextStep, zhArb['healthNextStepTcpBindFailed']);
      expect(health.detail, zh.healthDetailTcpBindFailed);
      expect(health.reason, zh.healthReasonTcpBindFailed);
      expect(health.nextStep, zh.healthNextStepTcpBindFailed);

      AppL10n.apply(const Locale('en'));
      expect(health.detail, enArb['healthDetailTcpBindFailed']);
      expect(health.reason, enArb['healthReasonTcpBindFailed']);
      expect(health.nextStep, enArb['healthNextStepTcpBindFailed']);
      expect(health.detail, en.healthDetailTcpBindFailed);
      expect(health.reason, en.healthReasonTcpBindFailed);
      expect(health.nextStep, en.healthNextStepTcpBindFailed);
    },
  );

  test('tcpBindFailed detail never gets a retry suffix', () {
    const retrying = BridgeHealth.tcpBindFailed();
    expect(retrying.retrying, isTrue);
    expect(retrying.detail, zh.healthDetailTcpBindFailed);
    expect(retrying.detail, isNot(contains(zh.healthRetryingSuffix)));

    const settled = BridgeHealth.tcpBindFailed(retrying: false);
    expect(settled.retrying, isFalse);
    expect(settled.detail, zh.healthDetailTcpBindFailed);
    expect(settled.detail, isNot(contains(zh.healthRetryingSuffix)));

    AppL10n.apply(const Locale('en'));
    expect(retrying.detail, en.healthDetailTcpBindFailed);
    expect(retrying.detail, isNot(contains(en.healthRetryingSuffix)));
    expect(settled.detail, en.healthDetailTcpBindFailed);
    expect(settled.detail, isNot(contains(en.healthRetryingSuffix)));
  });

  test('tcpBindFailed is a failed health with no last error, unknown axes and the failed label', () {
    final health = const BridgeHealth.tcpBindFailed();
    expect(
      BridgeFailureKind.values.indexOf(BridgeFailureKind.tcpBind),
      BridgeFailureKind.values.indexOf(BridgeFailureKind.tcpConnect) + 1,
    );
    expect(health.state, BridgeState.failed);
    expect(health.isFailed, isTrue);
    expect(health.isReady, isFalse);
    expect(health.failureKind, BridgeFailureKind.tcpBind);
    expect(health.retrying, isTrue);
    expect(health.lastError, isNull);
    expect(health.degraded, isFalse);
    expect(health.readbackCause, ReadbackCause.none);
    expect(health.engineAxis, BridgeAxisState.unknown);
    expect(health.tcpAxis, BridgeAxisState.unknown);
    expect(health.readbackAxis, BridgeAxisState.unknown);
    expect(health.endToEndReady, isFalse);
    expect(health.needsExplanation, isTrue);
    expect(health.label, zh.healthLabelFailed);

    AppL10n.apply(const Locale('en'));
    expect(health.label, en.healthLabelFailed);
    expect(health.needsExplanation, isTrue);
  });

  test('tcpBindFailed equality covers retrying and the three axes', () {
    const base = BridgeHealth.tcpBindFailed();
    expect(base, const BridgeHealth.tcpBindFailed());
    expect(base.hashCode, const BridgeHealth.tcpBindFailed().hashCode);
    expect(base, const BridgeHealth.tcpBindFailed(retrying: true));

    const settled = BridgeHealth.tcpBindFailed(retrying: false);
    expect(base, isNot(settled));
    expect(settled, const BridgeHealth.tcpBindFailed(retrying: false));

    const engineUp = BridgeHealth.tcpBindFailed(engineAxis: BridgeAxisState.up);
    const tcpUp = BridgeHealth.tcpBindFailed(tcpAxis: BridgeAxisState.up);
    const readbackIdle = BridgeHealth.tcpBindFailed(
      readbackAxis: BridgeAxisState.idle,
    );
    expect(engineUp, isNot(base));
    expect(tcpUp, isNot(base));
    expect(readbackIdle, isNot(base));
    expect(engineUp.engineAxis, BridgeAxisState.up);
    expect(tcpUp.tcpAxis, BridgeAxisState.up);
    expect(readbackIdle.readbackAxis, BridgeAxisState.idle);

    const custom = BridgeHealth.tcpBindFailed(
      engineAxis: BridgeAxisState.up,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.idle,
    );
    expect(
      custom,
      const BridgeHealth.tcpBindFailed(
        engineAxis: BridgeAxisState.up,
        tcpAxis: BridgeAxisState.down,
        readbackAxis: BridgeAxisState.idle,
      ),
    );
    expect(custom.engineAxis, BridgeAxisState.up);
    expect(custom.tcpAxis, BridgeAxisState.down);
    expect(custom.readbackAxis, BridgeAxisState.idle);
    expect(custom, isNot(base));

    const allUp = BridgeHealth.tcpBindFailed(
      retrying: false,
      engineAxis: BridgeAxisState.up,
      tcpAxis: BridgeAxisState.up,
      readbackAxis: BridgeAxisState.up,
    );
    expect(
      allUp.endToEndReady,
      isFalse,
      reason: 'a failed state is never end-to-end ready',
    );
    expect(allUp.needsExplanation, isTrue);
  });

  test('tcpBindFailed has a stable cause identity distinct from a TCP connect failure', () {
    const health = BridgeHealth.tcpBindFailed();
    expect(health.causeIdentity, 'builtin:tcpBindFailed');
    expect(
      bridgeUnhealthyCause(health),
      'failed|tcpBind|none|builtin:tcpBindFailed',
    );

    final tcpConnect = bridgeHealthFromLogLine(
      '[Bridge] could not connect to 127.0.0.1:17890',
    );
    expect(tcpConnect, isNotNull);
    expect(tcpConnect!.state, BridgeState.failed);
    expect(tcpConnect.failureKind, BridgeFailureKind.tcpConnect);
    expect(tcpConnect.causeIdentity, 'builtin:tcpConnectFailed');
    expect(
      bridgeUnhealthyCause(tcpConnect),
      'failed|tcpConnect|none|builtin:tcpConnectFailed',
    );
    expect(health.causeIdentity, isNot(tcpConnect.causeIdentity));
    expect(
      bridgeUnhealthyCause(health),
      isNot(bridgeUnhealthyCause(tcpConnect)),
    );

    final zhCause = bridgeUnhealthyCause(health);
    AppL10n.apply(const Locale('en'));
    expect(health.causeIdentity, 'builtin:tcpBindFailed');
    expect(bridgeUnhealthyCause(health), zhCause);
    expect(
      bridgeUnhealthyCause(health),
      'failed|tcpBind|none|builtin:tcpBindFailed',
    );
    expect(
      bridgeUnhealthyCause(const BridgeHealth.tcpBindFailed(retrying: false)),
      'failed|tcpBind|none|builtin:tcpBindFailed',
    );
  });

  test(
    'the notifier alerts once per bind failure cause until the bridge recovers',
    () {
      final alerts = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: alerts.add,
        schedule: (d, cb) {},
      );
      addTearDown(notifier.dispose);

      notifier.observe(const BridgeHealth.tcpBindFailed());
      expect(alerts, hasLength(1));
      expect(alerts.single, const BridgeHealth.tcpBindFailed());
      expect(alerts.single.failureKind, BridgeFailureKind.tcpBind);

      // The same cause again, including a non-retrying projection, is silent.
      notifier.observe(const BridgeHealth.tcpBindFailed());
      notifier.observe(const BridgeHealth.tcpBindFailed(retrying: false));
      expect(alerts, hasLength(1));

      // Starting keeps the remembered cause: the same failure stays silent.
      notifier.observe(const BridgeHealth.starting());
      expect(alerts, hasLength(1));
      notifier.observe(const BridgeHealth.tcpBindFailed());
      expect(alerts, hasLength(1));

      // A full recovery clears the memory; the next failure alerts again.
      notifier.observe(
        const BridgeHealth.ready(
          engineAxis: BridgeAxisState.up,
          tcpAxis: BridgeAxisState.up,
          readbackAxis: BridgeAxisState.up,
        ),
      );
      expect(alerts, hasLength(1));

      notifier.observe(const BridgeHealth.tcpBindFailed());
      expect(alerts, hasLength(2));
      expect(alerts.last.failureKind, BridgeFailureKind.tcpBind);
      notifier.observe(const BridgeHealth.tcpBindFailed());
      expect(alerts, hasLength(2));
    },
  );
}
