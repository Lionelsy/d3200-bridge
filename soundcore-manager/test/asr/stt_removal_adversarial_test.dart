// Adversarial review of the built-in STT removal and its naming red lines
// (history kept).
//
// Intent: the in-app STT subsystem was removed and does not come back. Local
// transcription is now provided by a separate bundled helper (`pcm2text`, an
// independent loopback process) and OSI-licensed models the user downloads on
// demand into the app container; neither is an in-app STT module, settings
// key, API key or view-model state. The token lists below stay as naming
// hygiene red lines for lib/: the local engine and model manager use
// `transcriptionEngine` / `TranscriptionModel*` naming instead of the banned
// `speech_*`, `stt*`, `moss`, `soniox`, `applespeech`, `ApiKey` or
// `package:http/` forms.
//
// Written from two invariants, deliberately *not* from the implementation's own
// tests:
//   1. historical transcripts.json data must stay readable (text, speakers,
//      aliases, translation, provider/revision schema);
//   2. built-in STT stays removed: no modules, no settings keys, no API keys,
//      no STT state on view models, and the audio chain untouched.
//
// Nothing here binds a socket (no port 17890), talks BLE, or reads/writes the
// real app container: transcripts/settings go to a fresh temp directory.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/transcript_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// ---------------------------------------------------------------------------
// Source-scanning helpers
// ---------------------------------------------------------------------------

/// Tokens that must not silently reappear in `lib/` outside the allowlist.
/// Case-insensitive so `SttProvider.soniox` / `enum ... { moss }` are caught
/// even though the source-gate grep is case-sensitive.
final RegExp _sttTokenRe = RegExp(
  r'soniox|moss|applespeech|apple_speech|sttprovider|sttdisplaymode|'
  r'sttfileprogress|sttfilestage|stttranslationturn|sttstreamsession|'
  r'mossjobstage|speechresourcestatus|speechlanguage|mossexception|'
  r'speech_recogn|speech_to_text',
  caseSensitive: false,
);

/// Names of the removed STT entry points. Their reappearance would mean the
/// feature (not just a leftover comment) is back.
const _revivedSttIdentifiers = <String>[
  'transcribeRecording',
  'retranscribe',
  'translateRecording',
  'prepareRecordingTranslation',
  'setSonioxApiKey',
  'validateAndSaveMossApiKey',
  'setSpeechProvider',
  'setAutoTranscribe',
  'rememberTranscript',
  'xaiApiKey',
];

/// Files allowed to mention legacy providers *only* to decode old JSON.
const _expectedAllowlist = <String>{
  'lib/state/legacy_stt_provider.dart',
  'lib/state/recording.dart',
};

const _allowlistPath = 'test/fixtures/stt-removal-allowlist.txt';

/// The audio-path files whose uncommitted diff and current contents must stay
/// STT-free.
const _audioPathFiles = <String>[
  'lib/audio/pcm_tap.dart',
  'lib/ble/realtime_stream.dart',
];

/// Runs the guarded `git diff` for [_audioPathFiles] and returns its added
/// lines, or null when this working directory cannot answer for both files:
///
///  * not inside a work tree (a `git archive` export, a plain copy),
///  * the index does not track both files (an untracked copy inside another
///    repository),
///  * the checkout is not this package (`show-prefix` is neither empty nor
///    `soundcore-manager/`, e.g. a copy under `sub/` of a parent repository),
///  * `HEAD` does not contain both files (a repository without commits).
///
/// A null return means "git cannot answer; scan the working files directly" in
/// the caller; it is never a skip. An empty string means git answered but the
/// audio-path files have no added lines (a clean checkout, or a diff that only
/// removes lines); the caller still scans the current contents of the files,
/// because an empty diff alone says nothing about whether the files mention
/// STT. Once every guard passes, `git diff` must succeed, so a failure there is
/// a test failure rather than another fallback.
Future<String?> _gitAudioPathAddedLines() async {
  Future<ProcessResult> git(List<String> args) => Process.run('git', args);

  try {
    final inside = await git(['rev-parse', '--is-inside-work-tree']);
    if (inside.exitCode != 0) return null;
    if ((inside.stdout as String).trim() != 'true') return null;

    // Read the prefix early because it spells the `HEAD:<path>` objects below.
    final prefixResult = await git(['rev-parse', '--show-prefix']);
    if (prefixResult.exitCode != 0) return null;
    final prefix = (prefixResult.stdout as String).trim();

    // Check the index before rejecting a foreign prefix, so a package copied
    // under an untracked `sub/` reports "files are not tracked" and a foreign
    // but tracked subdirectory reports the prefix mismatch.
    final tracked = await git([
      'ls-files',
      '--error-unmatch',
      ..._audioPathFiles,
    ]);
    if (tracked.exitCode != 0) return null;

    if (prefix.isNotEmpty && prefix != 'soundcore-manager/') return null;

    for (final file in _audioPathFiles) {
      final inHead = await git(['cat-file', '-e', 'HEAD:$prefix$file']);
      if (inHead.exitCode != 0) return null;
    }

    final result = await git([
      'diff',
      'HEAD',
      '--',
      ..._audioPathFiles,
    ]);
    expect(
      result.exitCode,
      0,
      reason: 'git diff failed after the repository guards passed: '
          '${result.stderr}',
    );
    return (result.stdout as String)
        .split('\n')
        .where((line) => line.startsWith('+') && !line.startsWith('+++'))
        .map((line) => line.substring(1))
        .join('\n');
  } on ProcessException {
    // git is not installed: still run the direct file scan in the caller.
    return null;
  }
}

List<File> _libFiles() {
  final files = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();
  files.sort((a, b) => a.path.compareTo(b.path));
  return files;
}

String _rel(File file) => p.normalize(file.path);

/// Reads [parent] together with every `*.dart` part in the sibling directory
/// named after it, joined in deterministic order (parent first, then parts
/// sorted by path).
String _readWithParts(String parent) {
  final partDir = parent.substring(0, parent.length - '.dart'.length);
  final parts = Directory(partDir)
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    parent,
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
}

/// Realtime stream parts are new untracked files; the tracked-file diff guard
/// above cannot see them, so their current contents are scanned directly.
List<String> _realtimePartFiles() {
  final files = Directory('lib/ble/realtime_stream')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [for (final file in files) _rel(file)];
}

Set<String> _allowlist() {
  final file = File(_allowlistPath);
  expect(
    file.existsSync(),
    isTrue,
    reason:
        'The allowlist must exist and list every file that still mentions '
        'legacy STT names; without it the gate cannot be audited.',
  );
  return {
    for (final line in file.readAsLinesSync())
      if (line.trim().isNotEmpty && !line.trim().startsWith('#'))
        p.normalize(line.trim()),
  };
}

/// Returns the `{ ... }` body of a class declaration.
String _classBlock(String source, String className) {
  final match = RegExp('class\\s+$className\\b').firstMatch(source);
  expect(match, isNotNull, reason: 'class $className not found');
  final open = source.indexOf('{', match!.start);
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    final ch = source[i];
    if (ch == '{') depth++;
    if (ch == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
  }
  fail('unterminated class $className');
}

Set<String> _fieldsOf(String classBlock) {
  final regex = RegExp(
    r'^\s*final\s+[A-Za-z_][A-Za-z0-9_<>?,\s]*?\s+([A-Za-z_]\w*)\s*;',
    multiLine: true,
  );
  return {
    for (final match in regex.allMatches(classBlock)) match.group(1)!,
  };
}

Set<String> _constructorParams(String classBlock, String className) {
  final start = classBlock.indexOf('const $className(');
  expect(start, greaterThanOrEqualTo(0), reason: '$className const ctor');
  final end = classBlock.indexOf('});', start);
  expect(end, greaterThan(start), reason: '$className const ctor end');
  final params = classBlock.substring(start, end);
  return {
    for (final match in RegExp(r'this\.([A-Za-z_]\w*)').allMatches(params))
      match.group(1)!,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // -------------------------------------------------------------------------
  group('STT is gone from lib/', () {
    test('lib/ai and the deleted STT modules stay deleted', () {
      expect(
        Directory('lib/ai').existsSync(),
        isFalse,
        reason: 'lib/ai was removed with STT and must not be recreated',
      );
      for (final path in const [
        'lib/state/moss_jobs.dart',
        'lib/ui/screens/communication_screen.dart',
        'lib/ui/widgets/transcript_panel.dart',
      ]) {
        expect(
          File(path).existsSync(),
          isFalse,
          reason: '$path is on the STT delete list',
        );
      }
    });

    test('every import/export in lib resolves to an existing file', () {
      final directive = RegExp(
        '''^\\s*(?:import|export)\\s+['"]([^'"]+)['"]''',
        multiLine: true,
      );
      final unresolved = <String>[];
      for (final file in _libFiles()) {
        final rel = _rel(file);
        final source = file.readAsStringSync();
        for (final match in directive.allMatches(source)) {
          final target = match.group(1)!;
          String? resolved;
          if (target.startsWith('dart:')) continue;
          if (target.startsWith('package:anker_recorder/')) {
            resolved = p.normalize(
              p.join('lib', target.substring('package:anker_recorder/'.length)),
            );
          } else if (target.startsWith('package:')) {
            continue; // third-party; pubspec resolution, not our deletion list
          } else {
            resolved = p.normalize(p.join(p.dirname(rel), target));
          }
          if (!File(resolved).existsSync()) {
            unresolved.add('$rel -> $target');
          }
        }
      }
      expect(
        unresolved,
        isEmpty,
        reason:
            'a dangling import means a deleted STT file is still referenced: '
            '$unresolved',
      );
    });

    test('STT identifiers only survive in the allowlisted legacy files', () {
      final allowlist = _allowlist();
      final hits = <String>{
        for (final file in _libFiles())
          if (_sttTokenRe.hasMatch(file.readAsStringSync())) _rel(file),
      };

      expect(
        hits.difference(allowlist),
        isEmpty,
        reason:
            'these files still mention STT and are not allowlisted: '
            '${hits.difference(allowlist)}',
      );
      expect(
        allowlist.difference(_expectedAllowlist),
        isEmpty,
        reason:
            'the allowlist must stay limited to legacy JSON decode/schema '
            'files; found ${allowlist.difference(_expectedAllowlist)}',
      );
      for (final entry in allowlist) {
        expect(
          File(entry).existsSync(),
          isTrue,
          reason: 'stale allowlist entry: $entry',
        );
        expect(
          entry.startsWith('lib/ui/') || entry.endsWith('recorder_controller.dart'),
          isFalse,
          reason:
              'UI/controller files must not be blanket-allowed to keep STT '
              'names: $entry',
        );
      }
    });

    test('SttProvider exists once, is self-contained, and keeps the old names',
        () {
      final definitions = <String>[
        for (final file in _libFiles())
          if (RegExp(r'enum\s+SttProvider\b')
              .hasMatch(file.readAsStringSync()))
            _rel(file),
      ];
      expect(definitions, ['lib/state/legacy_stt_provider.dart']);

      final legacy = File('lib/state/legacy_stt_provider.dart');
      final source = legacy.readAsStringSync();
      expect(
        RegExp(r'^\s*(?:import|export)\s', multiLine: true).hasMatch(source),
        isFalse,
        reason:
            'legacy_stt_provider.dart must stay a plain enum: importing a '
            'provider here is how STT comes back',
      );

      // Old transcripts.json metadata stores these exact names.
      expect(
        SttProvider.values.map((provider) => provider.name).toList(),
        ['apple', 'soniox', 'moss'],
      );
      for (final name in const ['apple', 'soniox', 'moss']) {
        expect(SttProvider.parse(name)?.name, name);
      }
      expect(SttProvider.parse('whisper'), isNull);
      expect(SttProvider.parse(null), isNull);
      expect(SttProvider.parse(7), isNull);
    });

    test('pubspec no longer depends on http and lib never imports it', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(
        RegExp(r'^\s+http:\s', multiLine: true).hasMatch(pubspec),
        isFalse,
        reason: 'the STT removal dropped the http dependency; only '
            'web_socket_channel (Wi-Fi export) may remain',
      );
      expect(
        pubspec,
        contains('web_socket_channel'),
        reason: 'the Soniox websocket was removed; web_socket_channel is the '
            'Wi-Fi export transport and must stay',
      );
      for (final file in _libFiles()) {
        expect(
          file.readAsStringSync(),
          isNot(contains('package:http/')),
          reason: '${_rel(file)} imports package:http',
        );
      }
    });

    test('no STT entry points, API-key fields or speech channels remain', () {
      for (final file in _libFiles()) {
        final source = file.readAsStringSync();
        for (final identifier in _revivedSttIdentifiers) {
          expect(
            source.contains(identifier),
            isFalse,
            reason: '${_rel(file)} still has $identifier',
          );
        }
        expect(
          source.contains('ApiKey'),
          isFalse,
          reason: '${_rel(file)} still has an API key field',
        );
      }
      // A stale export would leak SttProvider into the app's public surface.
      for (final file in _libFiles()) {
        expect(
          file.readAsStringSync(),
          isNot(matches(RegExp(r'export\s+[^;]*legacy_stt_provider\.dart'))),
          reason: '${_rel(file)} re-exports the legacy STT enum',
        );
      }
    });
  });

  // -------------------------------------------------------------------------
  group('historical transcripts.json stays readable', () {
    late Directory dir;
    late String audioPath;
    late String transcriptText;
    late Map<String, dynamic> seed;
    late TranscriptStoreData decoded;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('stt-transcripts-');
      // The audio file referenced by history is deliberately never created.
      audioPath = p.join(dir.path, '1783917051.wav');
      // Speaker prefixes are line-anchored, so the stored text keeps the
      // newline the old pipeline emitted alongside the legacy <end> marker.
      transcriptText = '说话人 1：你好<end>\n说话人 2：欢迎回来';
      seed = jsonDecode(
        jsonEncode({
          'version': 2,
          'byPath': {audioPath: transcriptText},
          'byFileId': {'1783917051': transcriptText},
          'aliasesByPath': {
            audioPath: {'1': '张三', '2': '李四'},
          },
          'aliasesByFileId': {
            '1783917051': {'1': '张三', '2': '李四'},
          },
          'metadata': {
            'file:1783917051': {
              'provider': 'soniox',
              'sourceLanguage': 'zh-CN',
              'revision': 2,
            },
          },
          'translations': {
            'file:1783917051': {
              'text': 'Hello from Zhang San. Welcome back from Li Si.',
              'sourceLanguage': 'zh-CN',
              'targetLanguage': 'en-US',
              'provider': 'moss',
              'sourceRevision': 2,
            },
          },
        }),
      ) as Map<String, dynamic>;

      // Drive the same parse path as TranscriptStore.load()
      // (transcript_store.dart:50-51): a real file on disk -> jsonDecode ->
      // decode.
      final file = File(p.join(dir.path, 'transcripts.json'));
      await file.writeAsString(jsonEncode(seed));
      final onDisk = jsonDecode(await file.readAsString());
      decoded = TranscriptStore.decode(onDisk);
    });

    tearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    test('text and aliases load even though the audio file is gone', () {
      expect(
        File(audioPath).existsSync(),
        isFalse,
        reason: 'the fixture intentionally has no local audio',
      );
      expect(decoded.byPath[audioPath], transcriptText);
      expect(decoded.byFileId[1783917051], transcriptText);
      expect(decoded.aliasesByPath[audioPath], {'1': '张三', '2': '李四'});
      expect(decoded.aliasesByFileId[1783917051], {'1': '张三', '2': '李四'});
    });

    test('metadata and translation survive with their provider/revision', () {
      final metadata = decoded.metadata['file:1783917051'];
      final translation = decoded.translations['file:1783917051'];

      expect(metadata, isNotNull);
      expect(metadata!.provider, SttProvider.soniox);
      expect(metadata.sourceLanguage, 'zh-CN');
      expect(metadata.revision, 2);

      expect(translation, isNotNull);
      expect(translation!.text, 'Hello from Zhang San. Welcome back from Li Si.');
      expect(translation.sourceLanguage, 'zh-CN');
      expect(translation.targetLanguage, 'en-US');
      expect(translation.provider, SttProvider.moss);
      expect(translation.sourceRevision, 2);
    });

    test('stored text still renders speakers, aliases and legacy markers', () {
      final text = decoded.byPath[audioPath]!;
      final aliases = decoded.aliasesByPath[audioPath]!;

      final speakers = extractTranscriptSpeakers(text, aliases: aliases);
      expect(speakers.map((s) => s.id).toList(), ['1', '2']);
      expect(
        speakers.map((s) => s.displayLabel).toList(),
        ['张三', '李四'],
      );

      final renamed = applyTranscriptSpeakerAliases(text, aliases);
      expect(renamed, startsWith('张三：'));
      expect(renamed, contains('李四：'));

      final normalized = normalizeSttText(text);
      expect(normalized, isNot(contains('<end>')));
      expect(normalized, contains('你好'));
      expect(normalized, contains('欢迎回来'));
    });

    test('re-encoding keeps the version 2 schema and provider strings', () {
      final encoded = TranscriptStore.encode(
        byPath: decoded.byPath,
        byFileId: decoded.byFileId,
        aliasesByPath: decoded.aliasesByPath,
        aliasesByFileId: decoded.aliasesByFileId,
        metadata: decoded.metadata,
        translations: decoded.translations,
      );

      expect(encoded.keys.toSet(), {
        'version',
        'byPath',
        'byFileId',
        'aliasesByPath',
        'aliasesByFileId',
        'metadata',
        'translations',
      });
      expect(encoded['version'], 2);
      final metadata = (encoded['metadata'] as Map)['file:1783917051'] as Map;
      final translation =
          (encoded['translations'] as Map)['file:1783917051'] as Map;
      expect(
        metadata['provider'],
        'soniox',
        reason: 'rewriting a legacy provider name would change the schema',
      );
      expect(translation['provider'], 'moss');
      expect(translation['sourceRevision'], 2);

      final again = TranscriptStore.decode(jsonDecode(jsonEncode(encoded)));
      expect(again.byPath, decoded.byPath);
      expect(again.byFileId, decoded.byFileId);
      expect(again.aliasesByPath, decoded.aliasesByPath);
      expect(again.aliasesByFileId, decoded.aliasesByFileId);
      expect(again.translations['file:1783917051']!.text,
          translation['text']);
    });

    test('an unknown legacy provider degrades without dropping text', () {
      final data = TranscriptStore.decode({
        'version': 2,
        'byPath': {'/gone/old.wav': '旧文字稿'},
        'metadata': {
          'path:/gone/old.wav': {'provider': 'deepgram', 'revision': 1},
        },
        'translations': {
          'path:/gone/old.wav': {
            'text': 'old translation',
            'sourceLanguage': 'zh',
            'targetLanguage': 'en',
            'provider': 'unknown-provider',
            'sourceRevision': 1,
          },
        },
      });

      expect(data.byPath['/gone/old.wav'], '旧文字稿');
      expect(data.metadata['path:/gone/old.wav']!.provider, SttProvider.soniox);
      expect(
        data.translations['path:/gone/old.wav']!.provider,
        SttProvider.apple,
      );
      expect(
        data.translations['path:/gone/old.wav']!.text,
        'old translation',
      );
    });
  });

  // -------------------------------------------------------------------------
  group('RecordingViewData no longer carries STT state', () {
    test('field set is exactly the ten read-only fields', () {
      final source = File('lib/state/recording.dart').readAsStringSync();
      final block = _classBlock(source, 'RecordingViewData');
      final fields = _fieldsOf(block);

      expect(fields, {
        'reference',
        'path',
        'title',
        'text',
        'translation',
        'sourceLanguage',
        'live',
        'paused',
        'audioLocked',
        'finalizing',
      });
      expect(_constructorParams(block, 'RecordingViewData'), fields);
      expect(
        RegExp(r'\bget\s+[A-Za-z_]\w*').hasMatch(block),
        isFalse,
        reason: 'a getter could re-expose processing/error/progress',
      );
      for (final forbidden in const [
        'mode',
        'provider',
        'processing',
        'error',
        'progress',
        'transcriptionEnabled',
        'speechReady',
      ]) {
        expect(
          fields,
          isNot(contains(forbidden)),
          reason: 'RecordingViewData.$forbidden was deleted with STT',
        );
      }
    });

    test('a historical transcript renders as read-only view data', () {
      const translation = RecordingTranslation(
        text: 'Hello',
        sourceLanguage: 'zh',
        targetLanguage: 'en',
        provider: SttProvider.soniox,
        sourceRevision: 1,
      );
      const view = RecordingViewData(
        reference: RecordingReference(fileId: 42),
        path: '/gone/42.wav',
        title: '历史记录',
        text: '说话人 1：你好',
        translation: translation,
        sourceLanguage: 'zh-CN',
      );

      expect(view.reference.key, 'file:42');
      expect(view.text, isNotEmpty);
      expect(view.translation!.text, 'Hello');
      expect(view.live, isFalse);
      expect(view.paused, isFalse);
      expect(view.audioLocked, isFalse);
      expect(view.finalizing, isFalse);
    });
  });

  // -------------------------------------------------------------------------
  group('app_settings.json drops STT keys and API keys', () {
    late Directory dir;
    late File file;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('stt-settings-');
      file = File(p.join(dir.path, 'app_settings.json'));
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    const legacy = <String, Object?>{
      'speechProvider': 'soniox',
      'sonioxApiKey': 'sk-soniox-legacy',
      'mossApiKey': 'sk-moss-legacy',
      'xaiApiKey': 'sk-xai-legacy',
      'sttMode': 'conversation',
      'autoTranscribe': true,
      'transcriptLanguage': 'auto',
      'translationTargetLanguage': 'ja',
      'ownerLanguage': 'zh',
      'guestLanguage': 'en',
      'autoRealtime': false,
      'audioProfile': 'far',
      'autoDeleteDeviceRecordings': false,
    };
    const legacyKeys = <String>{
      'speechProvider',
      'sonioxApiKey',
      'mossApiKey',
      'xaiApiKey',
      'sttMode',
      'autoTranscribe',
      'transcriptLanguage',
      'translationTargetLanguage',
      'ownerLanguage',
      'guestLanguage',
    };

    test('a legacy JSON loads into exactly the allowed keys', () {
      final settings = AppSettings.fromJson(Map<String, dynamic>.from(legacy));

      expect(settings.toJson(), {
        'autoRealtime': false,
        'audioProfile': 'far',
        'autoDeleteDeviceRecordings': false,
      });
      expect(
        settings.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'the data-safety switch must not flip to true while dropping '
            'STT keys',
      );
    });

    test('saving after load never writes an API key back', () async {
      await file.writeAsString(jsonEncode(legacy));

      final loaded = await AppSettingsStore.load();
      expect(loaded.autoRealtime, isFalse);
      expect(loaded.audioProfile, 'far');
      expect(loaded.autoDeleteDeviceRecordings, isFalse);

      await AppSettingsStore.save(loaded, strict: true);

      final raw = await file.readAsString();
      final json = jsonDecode(raw) as Map<String, dynamic>;
      expect(json.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
      });
      for (final secret in const [
        'sk-soniox-legacy',
        'sk-moss-legacy',
        'sk-xai-legacy',
      ]) {
        expect(raw, isNot(contains(secret)));
      }
      for (final key in legacyKeys) {
        expect(json, isNot(contains(key)));
      }
    });

    test(
      'a startup load leaves no legacy STT key on disk',
      () async {
        await file.writeAsString(jsonEncode(legacy));

        // This is the app's startup path: RecorderController._loadPersistedSettings
        // calls AppSettingsStore.load() (recorder_controller.dart:215) and only
        // persists when legacy pendingDeviceDeletes were present (:220-225).
        final loaded = await AppSettingsStore.load();
        expect(loaded.audioProfile, 'far');

        final raw = await file.readAsString();
        final leftover = legacyKeys
            .where((key) => raw.contains('"$key"'))
            .toList()
          ..sort();
        expect(
          leftover,
          isEmpty,
          reason:
              'after a startup load the file must no longer carry STT '
              'config or API keys, but $leftover are still there. Actual code: '
              'AppSettingsStore.load() never writes and '
              '_loadPersistedSettings() only calls _persistSettings() when '
              'legacy pendingDeviceDeletes were non-empty, so a user who never '
              'opens the settings screen keeps the plaintext keys forever.',
        );
      },
    );

    // This guard is about removed STT/API-key configuration. The disclosure added one
    // UI-only disclosure flag (`autoDeleteNoticeSeen`), so the allowed set is
    // five; it still must not be a getter, and the constructor parameter set
    // must stay exactly equal to the stored fields.
    test('AppSettings has exactly the five allowed fields', () {
      final source =
          File('lib/state/app_settings_store.dart').readAsStringSync();
      final block = _classBlock(source, 'AppSettings');
      final fields = _fieldsOf(block);

      expect(fields, {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'autoDeleteNoticeSeen',
        'pendingDeviceDeletes',
      });
      expect(_constructorParams(block, 'AppSettings'), fields);
      expect(
        RegExp(r'\bget\s+[A-Za-z_]\w*').hasMatch(block),
        isFalse,
        reason: 'a getter would re-expose a removed STT setting',
      );
    });
  });

  // -------------------------------------------------------------------------
  group('48 kHz / PcmTap / readback watchdog untouched', () {
    test('the 48 kHz PCM16 mono constants are intact', () {
      expect(OggOpus.sampleRate, 48000);
      expect(OggOpus.frameSize, 160, reason: '160 B Opus slice per 20 ms');
      expect(OggOpus.samplesPerFrame, 960, reason: '20 ms at 48 kHz');
      expect(
        OggOpus.samplesPerFrame * 2,
        1920,
        reason: '48 kHz mono s16le PCM must be 1,920 B per slice',
      );
      final controller = _readWithParts('lib/state/recorder_controller.dart');
      expect(
        controller,
        contains('OpusPcmDecoder(outputSampleRate: 48000)'),
        reason: 'the tap decoder silently regressing to 16 kHz was pitfall #5',
      );
      expect(
        controller,
        contains('_pcmTap.write('),
        reason: 'the realtime frame must still be mirrored to the tap',
      );
    });

    test('PcmTap keeps port 17890 and the FLUTTER_TEST bind guard', () {
      expect(PcmTap.defaultPort, 17890);
      final source = File('lib/audio/pcm_tap.dart').readAsStringSync();
      expect(source, contains('static const int defaultPort = 17890;'));
      expect(source, contains("Platform.environment['FLUTTER_TEST'] == 'true'"));
      expect(source, contains('InternetAddress.loopbackIPv4'));
      expect(
        RegExp(r'\.flush\(').hasMatch(source),
        isFalse,
        reason: 'per-frame socket.flush() dropped the bridge client (pitfall #8)',
      );
      expect(_sttTokenRe.hasMatch(source), isFalse);
    });

    test('realtime_stream never resets _decryptOn and keeps the drop guard', () {
      final source = _readWithParts('lib/ble/realtime_stream.dart');
      expect(
        RegExp(r'_decryptOn\s*=\s*false\s*;').allMatches(source).length,
        1,
        reason: 'only the field declaration may set _decryptOn = false; zeroing '
            'it on pause/resume decodes ciphertext into full-scale noise '
            '(a pause without the file key must not be treated as plain PCM)',
      );
      expect(source, contains('chunk[0] != 0xbc'));
      expect(source, contains('restoreFileDecryptor'));
      expect(source, contains('secret.fileId != _fileId'));
      expect(_sttTokenRe.hasMatch(source), isFalse);
    });

    test('the readback watchdog still exists with its constants', () {
      final bridge = File('../bridge/main.swift');
      expect(
        bridge.existsSync(),
        isTrue,
        reason: 'bridge/main.swift holds the readback watchdog',
      );
      final source = [
        bridge,
        File('../bridge/BridgePolicy.swift'),
        File('../bridge/BridgeSelfTest.swift'),
      ].map((file) => file.readAsStringSync()).join('\n');
      expect(source, contains('sampleRate: 48000'));
      expect(source, contains('static let targetMs: Double = 120'));
      expect(source, contains('static let queueJumpMs: Double = 320'));
      expect(
        source,
        contains('let queueTargetMs: Double = QueueDecision.targetMs'),
      );
      expect(source, contains('func checkReadback()'));
      expect(
        source,
        contains('watchdog: output silent at device -> restart'),
        reason: 'the no-hear recovery path must not be weakened',
      );
      expect(source, contains('noHearRestarts'));
      expect(_sttTokenRe.hasMatch(source), isFalse);
    });

    test('no STT line was added to the audio-path files (git diff)', () async {
      final added = await _gitAudioPathAddedLines();
      if (added != null && added.isNotEmpty) {
        expect(
          _sttTokenRe.hasMatch(added),
          isFalse,
          reason: 'the uncommitted audio-path changes must not touch STT',
        );
      }
      // The diff alone cannot carry the invariant: a clean checkout (or a
      // checkout where the audio-path files have no added lines) yields an
      // empty diff, and a checkout git cannot answer for yields null. Always
      // scan the current contents of the files so a no-diff checkout does not
      // turn this into a vacuous assertion.
      for (final file in <String>[
        ..._audioPathFiles,
        ..._realtimePartFiles(),
      ]) {
        final source = File(file).readAsStringSync();
        expect(
          _sttTokenRe.hasMatch(source),
          isFalse,
          reason: switch (added) {
            null =>
              '$file mentions STT and this checkout has no usable HEAD '
                  'diff to inspect',
            '' =>
              '$file mentions STT and git diff HEAD reported no added '
                  'audio-path lines to inspect',
            _ => '$file mentions STT in the current audio-path sources',
          },
        );
      }
    });
  });
}
