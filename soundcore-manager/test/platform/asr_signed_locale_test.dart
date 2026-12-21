// Locale regression for ASR setting labels and the ad-hoc signed login-item
// copy: labels follow the active language while wire values and fixed
// identifiers (/inference, OpenAI, ad-hoc) stay verbatim.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

bool _hasCjk(String text) => _cjk.hasMatch(text);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('ASR mode and protocol labels localize while identifiers stay fixed', () {
    for (final mode in AsrMode.values) {
      final labelZh = mode.label;
      expect(labelZh, isNotEmpty, reason: '${mode.wireName} zh label');
      expect(
        mode.wireName,
        switch (mode) {
          AsrMode.auto => 'auto',
          AsrMode.stream => 'stream',
          AsrMode.batch => 'batch',
        },
      );
    }
    expect(AsrApiProtocol.inference.label, contains('/inference'));
    expect(AsrApiProtocol.openAi.label, contains('OpenAI'));

    AppL10n.apply(const Locale('en'));
    for (final mode in AsrMode.values) {
      final label = mode.label;
      expect(label, isNotEmpty, reason: '${mode.wireName} en label');
      expect(_hasCjk(label), isFalse, reason: '${mode.wireName} en label');
    }
    for (final protocol in AsrApiProtocol.values) {
      final label = protocol.label;
      expect(label, isNotEmpty, reason: '${protocol.wireName} en label');
      expect(_hasCjk(label), isFalse, reason: '${protocol.wireName} en label');
    }
    expect(AsrApiProtocol.inference.label, contains('/inference'));
    expect(AsrApiProtocol.openAi.label, contains('OpenAI'));

    expect(AsrApiProtocol.inference.label, isNot(zh.asrConfigProtocolInference));
    expect(AsrApiProtocol.openAi.label, isNot(zh.asrConfigProtocolOpenAi));
  });

  test('login item labels follow the active locale for every status', () {
    final cases = <(LoginItemStatus, String Function(AppLocalizations))>[
      (LoginItemStatus.enabled, (l) => l.loginItemLabelEnabled),
      (
        LoginItemStatus.requiresApproval,
        (l) => l.loginItemLabelRequiresApproval,
      ),
      (LoginItemStatus.notRegistered, (l) => l.loginItemLabelNotRegistered),
      (LoginItemStatus.unsupported, (l) => l.loginItemLabelUnsupported),
      (LoginItemStatus.error, (l) => l.loginItemLabelError),
    ];
    for (final (status, labelOf) in cases) {
      final typed = LoginItemState(status: status);
      expect(typed.label, labelOf(zh), reason: '$status zh');
      expect(_hasCjk(typed.label), isTrue, reason: '$status zh label');
    }

    AppL10n.apply(const Locale('en'));
    for (final (status, labelOf) in cases) {
      final state = LoginItemState(status: status);
      expect(state.label, labelOf(en), reason: '$status en');
      expect(state.label, isNot(labelOf(zh)), reason: '$status en differs');
      expect(_hasCjk(state.label), isFalse, reason: '$status en label');
    }
  });

  test('ad-hoc signed login item detail renders in both locales', () {
    const state = LoginItemState(
      status: LoginItemStatus.error,
      reason: LoginItemReason.invalidSignature,
    );
    final zhDetail = state.localizedDetail(zh);
    expect(zhDetail, zh.loginItemInvalidSignature);
    expect(zhDetail, contains('ad-hoc 签名'));

    AppL10n.apply(const Locale('en'));
    final enDetail = state.localizedDetail(en);
    expect(enDetail, en.loginItemInvalidSignature);
    expect(enDetail, contains('ad-hoc signed'));
    expect(_hasCjk(enDetail!), isFalse);
    expect(enDetail, isNot(zhDetail));
  });

  test('ad-hoc signed storage note keeps identifiers in both locales', () {
    for (final l in [zh, en]) {
      final note = l.asrSettingsKeyStorageFileNote;
      expect(note, contains('Keychain'));
      expect(note, contains('API Key'));
      expect(note, contains('0600'));
      expect(note, contains('ad-hoc'));
    }
    expect(_hasCjk(zh.asrSettingsKeyStorageFileNote), isTrue);
    expect(_hasCjk(en.asrSettingsKeyStorageFileNote), isFalse);
  });
}
