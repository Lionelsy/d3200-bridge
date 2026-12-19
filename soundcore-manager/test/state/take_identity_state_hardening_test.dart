// Boundary states of the durable take-identity journal.
//
// These cases pin the store and policy edges that the main journal suite does
// not exercise:
//   * a disabled store never creates a journal or accepts records;
//   * a record made before `load()` is persisted by the load-time write;
//   * duplicate journal rows fold forward to the highest lifecycle phase and
//     keep the live/path proof;
//   * a `.bak` recovery marks non-terminal rows unproven while terminal rows
//     keep their in-row proof;
//   * all three capacity-pruning tiers (terminal/preparing, non-App owner,
//     resumable App overload) plus the independent preparing cap;
//   * `latestResumableAppTake()` follows the monotonic token rule for positive
//     App tokens rather than the wall clock;
//   * the process-wide pending-write drain;
//   * `TakeOpenPlan.toString()` and the background-take policy branch.
//
// Pure Dart: every test uses its own temp directory and synthetic identities.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

int _fileIdAt(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;

DateTime _at(int offsetSeconds) =>
    DateTime(2026, 11, 23, 12, 0, 0).add(Duration(seconds: offsetSeconds));

TakeIdentity _identity({
  int token = 1700000000000,
  int? fileId,
  TakeOwner owner = TakeOwner.app,
  TakePhase phase = TakePhase.live,
  DateTime? startedAt,
  DateTime? updatedAt,
  String? deviceSerial = 'DEV-A',
  int? transportDurationMs,
  Set<int> preStartIds = const <int>{},
  String? exactPath,
  bool fileIdWasPreExisting = false,
  bool liveObserved = false,
  bool identityUnproven = false,
}) {
  final start = startedAt ?? _at(0);
  final file = fileId ?? _fileIdAt(start.add(const Duration(seconds: 1)));
  return TakeIdentity(
    token: token,
    fileId: file,
    owner: owner,
    phase: phase,
    startedAt: start,
    updatedAt: updatedAt ?? start.add(const Duration(seconds: 2)),
    deviceSerial: deviceSerial,
    transportDurationMs: transportDurationMs,
    preStartIds: preStartIds,
    exactPath: exactPath,
    fileIdWasPreExisting: fileIdWasPreExisting,
    liveObserved: liveObserved,
    identityUnproven: identityUnproven,
  );
}

TakeOpenFacts _facts({
  required TakeIdentity? identity,
  int? fileId,
  int? callerToken = 1700000000000,
  TakeOwner callerOwner = TakeOwner.app,
  String? deviceSerial = 'DEV-A',
  int? transportDurationMs,
  bool? deviceReportsSameFile,
  bool fileWasPreExisting = false,
  bool terminal = false,
  bool streamHasToken = false,
  int? streamToken,
  bool streamLive = false,
  bool explicitResume = false,
}) {
  final id = fileId ?? identity?.fileId ?? _fileIdAt(_at(1));
  return TakeOpenFacts(
    fileId: id,
    callerToken: callerToken,
    callerOwner: callerOwner,
    identity: identity,
    deviceSerial: deviceSerial,
    transportDurationMs: transportDurationMs,
    deviceReportsSameFile: deviceReportsSameFile,
    fileWasPreExisting: fileWasPreExisting,
    terminal: terminal,
    streamHasToken: streamHasToken,
    streamToken: streamToken,
    streamLive: streamLive,
    explicitResume: explicitResume,
  );
}

Future<void> _writeJournal(
  File file, {
  required List<TakeIdentity> takes,
  int lastIssuedToken = 0,
  int lastDeviceToken = 0,
}) async {
  await file.parent.create(recursive: true);
  await file.writeAsString(
    jsonEncode(<String, dynamic>{
      'version': TakeIdentityStore.schemaVersion,
      'lastIssuedToken': lastIssuedToken,
      'lastDeviceToken': lastDeviceToken,
      'takes': [for (final take in takes) take.toJson()],
      'fileIndex': <String, dynamic>{},
    }),
    flush: true,
  );
}

void main() {
  late Directory dir;
  late File journal;
  final stores = <TakeIdentityStore>[];

  TakeIdentityStore newStore({int maxTakes = 64, File? file}) {
    final store = TakeIdentityStore(debugFile: file ?? journal, maxTakes: maxTakes);
    stores.add(store);
    return store;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('anker_take_identity_state_');
    journal = File(p.join(dir.path, 'take_identity.json'));
  });

  tearDown(() async {
    for (final store in stores) {
      await store.close();
    }
    stores.clear();
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('a disabled store reports loaded, accepts nothing and writes no '
      'journal', () async {
    final disabled = TakeIdentityStore(enabled: false, debugFile: journal);
    expect(disabled.isEnabled, isFalse);
    expect(
      disabled.isLoaded,
      isTrue,
      reason: 'a disabled store has nothing to load and is usable immediately',
    );

    await disabled.load();
    expect(disabled.isEnabled, isFalse);
    expect(
      disabled.record(_identity(token: 1700000000001)),
      isFalse,
      reason: 'a disabled store must not accumulate identities',
    );
    expect(disabled.takes, isEmpty);
    await disabled.flush();
    expect(
      journal.existsSync(),
      isFalse,
      reason: 'no load, record or flush may create the journal file',
    );
    await disabled.close();
  });

  test('a record made before load is persisted by the load-time write', () async {
    final store = newStore();
    expect(store.isLoaded, isFalse);

    final identity = _identity(token: 1700000000010);
    expect(
      store.record(identity),
      isTrue,
      reason: 'memory is authoritative even before the journal is loaded',
    );
    expect(
      journal.existsSync(),
      isFalse,
      reason: 'writes are deferred until the initial load completes',
    );

    await store.load();
    expect(store.isLoaded, isTrue);
    expect(store.loadFailed, isFalse);
    await store.flush();

    expect(journal.existsSync(), isTrue);
    final raw = jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    expect(
      (raw['takes'] as List).any(
        (entry) => (entry as Map)['token'] == identity.token,
      ),
      isTrue,
      reason: 'the pre-load record survives the first persisted generation',
    );

    final restarted = newStore();
    await restarted.load();
    expect(restarted.identityForToken(identity.token), isNotNull);
    expect(restarted.latestResumableAppTake()?.token, identity.token);
  });

  test('duplicate journal rows fold forward to the highest phase and keep '
      'the live and path proof', () async {
    const token = 1700000000020;
    final start = _at(0);
    final fileId = _fileIdAt(_at(1));
    const exactPath = '/tmp/synthetic/exports/1783917000.opus';
    final finalized = _identity(
      token: token,
      fileId: fileId,
      phase: TakePhase.finalized,
      startedAt: start,
      updatedAt: _at(5),
      exactPath: exactPath,
    );
    final live = _identity(
      token: token,
      fileId: fileId,
      phase: TakePhase.live,
      startedAt: start,
      updatedAt: _at(10),
    );
    // The live row is *later* than the finalized row; the fold must still keep
    // the terminal phase while retaining the live edge and the exact path.
    await _writeJournal(
      journal,
      takes: [finalized, live],
      lastIssuedToken: token,
    );

    final store = newStore();
    await store.load();
    expect(store.loadFailed, isFalse);
    expect(store.takes, hasLength(1), reason: 'duplicate rows collapse to one');
    final folded = store.identityForToken(token);
    expect(folded, isNotNull);
    expect(folded!.phase, TakePhase.finalized);
    expect(folded.canResume, isFalse, reason: 'a finalized take cannot resume');
    expect(
      folded.liveObserved,
      isTrue,
      reason: 'the live edge is a monotonic fact and survives the fold',
    );
    expect(folded.exactPath, exactPath);
  });

  test('a .bak recovery marks non-terminal rows unproven and keeps terminal '
      'proof', () async {
    const terminalToken = 1700000000031;
    const liveToken = 1700000000032;
    const terminalPath = '/tmp/synthetic/exports/1783917100.opus';
    const livePath = '/tmp/synthetic/exports/1783917101.opus';
    final terminal = _identity(
      token: terminalToken,
      fileId: _fileIdAt(_at(1)),
      phase: TakePhase.finalized,
      updatedAt: _at(1),
      exactPath: terminalPath,
    );
    final live = _identity(
      token: liveToken,
      fileId: _fileIdAt(_at(2)),
      phase: TakePhase.live,
      startedAt: _at(2),
      updatedAt: _at(3),
      exactPath: livePath,
    );
    await _writeJournal(
      File('${journal.path}.bak'),
      takes: [terminal, live],
      lastIssuedToken: liveToken,
    );
    await journal.writeAsString('{ damaged main', flush: true);

    final store = newStore();
    await store.load();
    expect(store.loadFailed, isFalse);

    final recoveredTerminal = store.identityForToken(terminalToken);
    expect(recoveredTerminal, isNotNull);
    expect(recoveredTerminal!.phase, TakePhase.finalized);
    expect(
      recoveredTerminal.identityUnproven,
      isFalse,
      reason: 'a terminal row carries its own proof in-row',
    );
    expect(recoveredTerminal.exactPath, terminalPath);

    final recoveredLive = store.identityForToken(liveToken);
    expect(recoveredLive, isNotNull);
    expect(
      recoveredLive!.identityUnproven,
      isTrue,
      reason: 'a non-terminal row from the previous generation may already '
          'have finalized in the damaged main file',
    );
    expect(
      recoveredLive.canResume,
      isFalse,
      reason: 'an unproven identity must never append',
    );
    expect(recoveredLive.fileId, live.fileId);
    expect(recoveredLive.deviceSerial, 'DEV-A');
    expect(recoveredLive.exactPath, livePath);
  });

  test('capacity pruning drops terminal entries first, then non-App entries, '
      'then the oldest resumable App take', () async {
    // Tier 1: terminal/superseded rows go before resumable rows.
    final tier1 = newStore(
      maxTakes: 2,
      file: File(p.join(dir.path, 'tier1.json')),
    );
    await tier1.load();
    final finalized = _identity(
      token: 1700000000071,
      fileId: _fileIdAt(_at(1)),
      phase: TakePhase.finalized,
      updatedAt: _at(0),
    );
    final superseded = _identity(
      token: 1700000000072,
      fileId: _fileIdAt(_at(2)),
      phase: TakePhase.superseded,
      updatedAt: _at(1),
    );
    final preparing = _identity(
      token: 0,
      fileId: _fileIdAt(_at(3)),
      phase: TakePhase.preparing,
      startedAt: _at(2),
      updatedAt: _at(2),
    );
    final live = _identity(
      token: 1700000000073,
      fileId: _fileIdAt(_at(4)),
      updatedAt: _at(3),
    );
    expect(tier1.record(finalized), isTrue);
    expect(tier1.record(superseded), isTrue);
    expect(tier1.record(preparing), isTrue);
    expect(tier1.record(live), isTrue);
    expect(tier1.takes, hasLength(2));
    expect(tier1.identityForToken(finalized.token), isNull);
    expect(tier1.identityForFile(finalized.fileId!), isNull);
    expect(tier1.identityForToken(superseded.token), isNull);
    expect(tier1.identityForFile(superseded.fileId!), isNull);
    expect(tier1.identityForToken(0), isNotNull);
    expect(tier1.identityForFile(preparing.fileId!), isNotNull);
    expect(tier1.identityForToken(live.token), isNotNull);
    expect(tier1.identityForFile(live.fileId!), isNotNull);

    // Tier 2: a non-App row is evicted before a resumable App row.
    final tier2 = newStore(
      maxTakes: 2,
      file: File(p.join(dir.path, 'tier2.json')),
    );
    await tier2.load();
    final device = _identity(
      token: -1,
      owner: TakeOwner.device,
      fileId: _fileIdAt(_at(11)),
      updatedAt: _at(10),
    );
    final app1 = _identity(
      token: 1700000000081,
      fileId: _fileIdAt(_at(12)),
      updatedAt: _at(11),
    );
    final app2 = _identity(
      token: 1700000000082,
      fileId: _fileIdAt(_at(13)),
      updatedAt: _at(12),
    );
    expect(tier2.record(device), isTrue);
    expect(tier2.record(app1), isTrue);
    expect(tier2.record(app2), isTrue);
    expect(tier2.takes, hasLength(2));
    expect(tier2.identityForToken(device.token), isNull);
    expect(tier2.identityForFile(device.fileId!), isNull);
    expect(tier2.identityForToken(app1.token), isNotNull);
    expect(tier2.identityForToken(app2.token), isNotNull);

    // Tier 3: with only resumable App rows left, the oldest one is evicted.
    final tier3 = newStore(
      maxTakes: 2,
      file: File(p.join(dir.path, 'tier3.json')),
    );
    await tier3.load();
    final appOld = _identity(
      token: 1700000000091,
      fileId: _fileIdAt(_at(21)),
      updatedAt: _at(20),
    );
    final appMid = _identity(
      token: 1700000000092,
      fileId: _fileIdAt(_at(22)),
      updatedAt: _at(21),
    );
    final appNew = _identity(
      token: 1700000000093,
      fileId: _fileIdAt(_at(23)),
      updatedAt: _at(22),
    );
    expect(tier3.record(appOld), isTrue);
    expect(tier3.record(appMid), isTrue);
    expect(tier3.record(appNew), isTrue);
    expect(tier3.takes, hasLength(2));
    expect(tier3.identityForToken(appOld.token), isNull);
    expect(tier3.identityForFile(appOld.fileId!), isNull);
    expect(tier3.identityForToken(appMid.token), isNotNull);
    expect(tier3.identityForFile(appMid.fileId!), isNotNull);
    expect(tier3.identityForToken(appNew.token), isNotNull);
    expect(tier3.identityForFile(appNew.fileId!), isNotNull);
  });

  test('the preparing cap keeps only the newest preparing entries', () async {
    final store = newStore(maxTakes: 8);
    await store.load();
    final oldest = _identity(
      token: 0,
      fileId: _fileIdAt(_at(31)),
      phase: TakePhase.preparing,
      startedAt: _at(30),
      updatedAt: _at(30),
    );
    final middle = _identity(
      token: 0,
      fileId: _fileIdAt(_at(32)),
      phase: TakePhase.preparing,
      startedAt: _at(31),
      updatedAt: _at(31),
    );
    final newest = _identity(
      token: 0,
      fileId: _fileIdAt(_at(33)),
      phase: TakePhase.preparing,
      startedAt: _at(32),
      updatedAt: _at(32),
    );
    expect(store.record(oldest), isTrue);
    expect(store.record(middle), isTrue);
    expect(store.record(newest), isTrue);

    expect(store.takes, hasLength(TakeIdentityStore.maxPreparingEntries));
    expect(store.identityForFile(oldest.fileId!), isNull);
    expect(store.identityForFile(middle.fileId!), isNotNull);
    expect(store.identityForFile(newest.fileId!), isNotNull);
  });

  test('latestResumableAppTake follows the monotonic token rule, not the wall '
      'clock', () async {
    final store = newStore();
    await store.load();
    final olderTokenLaterWrite = _identity(
      token: 1700000000101,
      fileId: _fileIdAt(_at(41)),
      updatedAt: _at(50),
    );
    final largerTokenEarlierWrite = _identity(
      token: 1700000000102,
      fileId: _fileIdAt(_at(42)),
      updatedAt: _at(40),
    );
    store.record(olderTokenLaterWrite);
    store.record(largerTokenEarlierWrite);

    expect(
      store.latestResumableAppTake()?.token,
      1700000000102,
      reason: 'positive App tokens are monotonic; the larger token is newer '
          'even when its row was updated earlier',
    );
    expect(
      store.takes.first.token,
      1700000000102,
      reason: 'the journal sort uses the same monotonic token ordering',
    );
  });

  test('the process-wide drain flushes a recorded identity without an '
      'explicit flush', () async {
    final store = newStore();
    await store.load();
    final identity = _identity(token: 1700000000111);
    expect(store.record(identity), isTrue);

    await TakeIdentityStore.debugDrainPendingWrites();

    expect(journal.existsSync(), isTrue);
    final raw = jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    expect(
      (raw['takes'] as List).any(
        (entry) => (entry as Map)['token'] == identity.token,
      ),
      isTrue,
    );
    expect(store.debugCommittedWrites, greaterThanOrEqualTo(1));
  });

  test('TakeOpenPlan.toString names every field', () {
    const plan = TakeOpenPlan(
      mode: TakeOpenMode.resume,
      token: 42,
      reason: 'same App take',
      identityUnproven: true,
    );
    expect(
      plan.toString(),
      'TakeOpenPlan(mode=resume, token=42, reason=same App take, '
      'identityUnproven=true)',
    );

    const noToken = TakeOpenPlan(
      mode: TakeOpenMode.fresh,
      token: null,
      reason: 'no take token',
    );
    expect(
      noToken.toString(),
      'TakeOpenPlan(mode=fresh, token=null, reason=no take token, '
      'identityUnproven=false)',
    );
  });

  test('a background take opens fresh even when all identity gates match', () {
    const policy = TakeIdentityPolicy();
    const token = -5;
    final start = _at(0);
    final fileId = _fileIdAt(_at(1));
    final identity = _identity(
      token: token,
      fileId: fileId,
      owner: TakeOwner.background,
      phase: TakePhase.live,
      startedAt: start,
      updatedAt: _at(2),
    );
    final plan = policy.decideTakeOpen(
      _facts(
        identity: identity,
        fileId: fileId,
        callerToken: token,
        callerOwner: TakeOwner.background,
        deviceSerial: 'DEV-A',
        streamLive: false,
      ),
    );
    expect(plan.mode, TakeOpenMode.fresh);
    expect(plan.reason, 'background takes never resume an App take');
    expect(
      plan.identityUnproven,
      isTrue,
      reason: 'a background file is never proof of this App take',
    );
    expect(plan.token, token);
  });
}
