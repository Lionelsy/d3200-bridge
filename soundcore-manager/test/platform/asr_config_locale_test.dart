import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('AsrMode labels follow the locale and keep wire values', () {
    expect(AsrMode.auto.label, zh.asrConfigModeAuto);
    expect(AsrMode.stream.label, zh.asrConfigModeStream);
    expect(AsrMode.batch.label, zh.asrConfigModeBatch);
    expect(AsrMode.values.map((mode) => mode.wireName).toList(), [
      'auto',
      'stream',
      'batch',
    ]);
    expect(AsrMode.parse('stream'), AsrMode.stream);
    expect(AsrMode.parse(' BATCH '), AsrMode.batch);
    expect(AsrMode.parse('unknown'), AsrMode.auto);

    AppL10n.apply(const Locale('en'));
    expect(AsrMode.auto.label, en.asrConfigModeAuto);
    expect(AsrMode.stream.label, en.asrConfigModeStream);
    expect(AsrMode.batch.label, en.asrConfigModeBatch);
    expect(AsrMode.values.map((mode) => mode.wireName).toList(), [
      'auto',
      'stream',
      'batch',
    ]);
    expect(AsrMode.parse('stream'), AsrMode.stream);
    expect(AsrMode.parse('batch'), AsrMode.batch);
    expect(AsrMode.parse(42), AsrMode.auto);
  });

  test('AsrApiProtocol labels follow the locale and keep wire values', () {
    expect(AsrApiProtocol.openAi.label, zh.asrConfigProtocolOpenAi);
    expect(AsrApiProtocol.inference.label, zh.asrConfigProtocolInference);
    expect(AsrApiProtocol.values.map((protocol) => protocol.wireName).toList(), [
      'openai',
      'inference',
    ]);
    expect(AsrApiProtocol.parse('inference'), AsrApiProtocol.inference);
    expect(AsrApiProtocol.parse(' Inference '), AsrApiProtocol.inference);
    expect(AsrApiProtocol.parse('openai'), AsrApiProtocol.openAi);
    expect(AsrApiProtocol.parse('other'), AsrApiProtocol.openAi);

    AppL10n.apply(const Locale('en'));
    expect(AsrApiProtocol.openAi.label, en.asrConfigProtocolOpenAi);
    expect(AsrApiProtocol.inference.label, en.asrConfigProtocolInference);
    expect(AsrApiProtocol.values.map((protocol) => protocol.wireName).toList(), [
      'openai',
      'inference',
    ]);
    expect(AsrApiProtocol.parse('inference'), AsrApiProtocol.inference);
    expect(AsrApiProtocol.parse(null), AsrApiProtocol.openAi);
  });

  test('AsrSettings json round-trip is independent of the locale', () {
    const settings = AsrSettings(
      enabled: true,
      baseUrl: 'http://127.0.0.1:8390',
      model: 'model-a',
      language: 'zh',
      mode: AsrMode.stream,
      protocol: AsrApiProtocol.inference,
      chunkSeconds: 6,
      timeoutMs: 15000,
    );

    Map<String, Object?> roundTrip() {
      final json = settings.toJson();
      expect(json['mode'], 'stream');
      expect(json['protocol'], 'inference');
      final decoded = AsrSettings.fromJson(json);
      expect(decoded.mode, AsrMode.stream);
      expect(decoded.protocol, AsrApiProtocol.inference);
      expect(decoded.baseUrl, settings.baseUrl);
      expect(decoded.model, settings.model);
      expect(decoded.language, settings.language);
      return json;
    }

    final zhJson = roundTrip();
    AppL10n.apply(const Locale('en'));
    final enJson = roundTrip();
    expect(enJson, zhJson);
  });
}
