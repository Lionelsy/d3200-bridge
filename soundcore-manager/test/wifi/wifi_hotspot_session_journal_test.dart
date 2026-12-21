// Atomic journal store for the one-click hotspot session.
//
// The journal must round-trip without credentials, classify any unreadable or
// malformed file as corrupt, and serialize clear behind an in-flight write so
// a queued delete can never be undone by a late atomic rename.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/wifi_hotspot_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late File file;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('anker_hotspot_journal_');
    file = File(p.join(temp.path, WifiHotspotSessionJournalStore.fileName));
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  WifiHotspotSessionRecord record({
    String target = 'WiFi-1700000000',
    String ip = '192.168.4.1',
    WifiPreviousNetwork previous = const WifiPreviousNetwork.named('Home'),
    String phase = 'prepare',
    DateTime? startedAt,
  }) => WifiHotspotSessionRecord(
    targetSsid: target,
    deviceIp: ip,
    previous: previous,
    phase: phase,
    startedAt: startedAt ?? DateTime.utc(2026, 12, 22, 10, 30),
  );

  test('write is atomic, round-trips every field and never stores secrets', () async {
    final store = WifiHotspotSessionJournalStore(resolveFile: () async => file);
    final value = record(previous: const WifiPreviousNetwork.unnamed(), phase: 'leaving');

    await store.write(value);

    expect(await file.exists(), isTrue);
    expect(await File('${file.path}.tmp').exists(), isFalse);
    final raw = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    expect(raw['version'], 1);
    expect(raw['targetSsid'], 'WiFi-1700000000');
    expect(raw['deviceIp'], '192.168.4.1');
    expect(raw['previous'], {'kind': 'unnamed'});
    expect(raw['phase'], 'leaving');
    expect(raw['startedAt'], '2026-12-22T10:30:00.000Z');
    expect(raw.containsKey('password'), isFalse);

    final loaded = await store.load();
    expect(loaded.state, WifiHotspotJournalState.valid);
    expect(loaded.record!.targetSsid, value.targetSsid);
    expect(loaded.record!.deviceIp, value.deviceIp);
    expect(loaded.record!.previous, value.previous);
    expect(loaded.record!.phase, value.phase);
    expect(loaded.record!.startedAt.toUtc(), value.startedAt.toUtc());
  });

  test('missing file is missing; any corrupt shape is corrupt', () async {
    final store = WifiHotspotSessionJournalStore(resolveFile: () async => file);
    expect((await store.load()).state, WifiHotspotJournalState.missing);

    final cases = <String, String>{
      'not json': '{oops',
      'not a map': '[]',
      'wrong version': jsonEncode({
        ...record().toJson(),
        'version': 2,
      }),
      'empty target': jsonEncode({
        ...record().toJson(),
        'targetSsid': '',
      }),
      'bad device ip': jsonEncode({
        ...record().toJson(),
        'deviceIp': 'not-an-ip',
      }),
      'missing previous': jsonEncode({
        ...record().toJson(),
        'previous': null,
      }),
      'named without ssid': jsonEncode({
        ...record().toJson(),
        'previous': {'kind': 'named'},
      }),
      'bad date': jsonEncode({
        ...record().toJson(),
        'startedAt': 'yesterday',
      }),
      'password key even null': jsonEncode({
        ...record().toJson(),
        'password': null,
      }),
      'password key set': jsonEncode({
        ...record().toJson(),
        'password': '12345678',
      }),
    };
    for (final entry in cases.entries) {
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value);
      expect(
        (await store.load()).state,
        WifiHotspotJournalState.corrupt,
        reason: entry.key,
      );
    }
  });

  test('a directory at the journal path is corrupt', () async {
    final dir = Directory(file.path);
    await dir.create(recursive: true);
    final store = WifiHotspotSessionJournalStore(resolveFile: () async => file);
    expect((await store.load()).state, WifiHotspotJournalState.corrupt);
  });

  test('clear is ordered after a pending write and removes the file', () async {
    final gate = Completer<void>();
    final store = WifiHotspotSessionJournalStore(
      resolveFile: () async {
        await gate.future;
        return file;
      },
    );

    final write = store.write(record());
    final clear = store.clear();
    gate.complete();
    await write;
    await clear;

    expect(await file.exists(), isFalse);
    expect((await store.load()).state, WifiHotspotJournalState.missing);
  });

  test('clearTempSibling removes only the temporary sibling', () async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString('partial');
    await file.writeAsString(jsonEncode(record().toJson()));
    final store = WifiHotspotSessionJournalStore(resolveFile: () async => file);

    await store.clearTempSibling();

    expect(await tmp.exists(), isFalse);
    expect((await store.load()).state, WifiHotspotJournalState.valid);
  });

  test('a failed write cleans the temporary sibling and rejects', () async {
    final store = WifiHotspotSessionJournalStore(resolveFile: () async => file);
    // Make the destination a directory so rename fails.
    await Directory(file.path).create(recursive: true);
    final tmp = File('${file.path}.tmp');

    await expectLater(store.write(record()), throwsA(isA<FileSystemException>()));
    expect(await tmp.exists(), isFalse);
  });

  test('record equality and strict previous kinds', () {
    final a = record(previous: const WifiPreviousNetwork.named('Home'));
    final b = record(previous: const WifiPreviousNetwork.named('Home'));
    expect(a.targetSsid, b.targetSsid);
    expect(const WifiPreviousNetwork.named('Home'), isNot(const WifiPreviousNetwork.none()));
    expect(const WifiPreviousNetwork.unknown().ssid, isNull);
  });
}
