// ASR profile test verification isolation: real RecorderController, real
// AsrService profile runtime and a fake loopback ASR server on port 0.
//
// A successful profile test writes `verifiedAt` and clears failed health only
// when the tested draft matches the saved configuration and its tested
// credential equals the freshly read stored credential; a response the caller
// reports stale changes no verification state.
import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_profile_match.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

late AppTestRoot _testRoot;
late File _journalFile;
late Directory _settingsDir;

const String _deviceId = 'DEV-ASR';
const String _profileId = 'p_editor01';
const String _storedSecret = 'sk-stored';
const String _probeDetail = 'detail';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The loopback fake server needs the real HttpClient; the flutter_test
  // binding replaces it with a client that always answers 400.
  HttpOverrides.global = null;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_asr_profile_verification_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_asr_profile_verification_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
    DeviceStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'bound_device.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await HotwordStore.debugDrainPendingWrites();
    HotwordStore.debugResetForTesting();
    await removeAppTestRoot(_testRoot);
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    if (await _journalFile.exists()) await _journalFile.delete();
    final backup = File('${_journalFile.path}.bak');
    if (await backup.exists()) await backup.delete();
  });

  test(
    'changed draft configuration does not write verifiedAt or touch health',
    () async {
      final server = await _startServer();
      final variants = <String, AsrProfile Function(AsrProfile saved)>{
        'model': (saved) => saved.copyWith(model: 'gpt-other-model'),
        'baseUrl': (saved) => saved.copyWith(baseUrl: '${server.baseUrl}/'),
        'label': (saved) => saved.copyWith(label: 'Renamed'),
        'options': (saved) => saved.copyWith(
          options: const <String, Object?>{'fieldProfile': 'minimal'},
        ),
        'mode': (saved) => saved.copyWith(mode: AsrMode.batch),
      };
      for (final variant in variants.entries) {
        final loaded = await _loadedController(server);
        final saved = loaded.harness.service.profilesDocument.profileById(
          _profileId,
        )!;
        final draft = variant.value(saved);
        expect(
          draft,
          isNot(equals(saved)),
          reason: '${variant.key} must differ from the saved profile',
        );
        final notifications = _watchNotifications(loaded.controller);
        final beforeDocument = loaded.controller.asrProfilesDocument;
        final beforeCredential = loaded.controller
            .asrProfileCredentialStatusFor(_profileId);
        final requestsBefore = server.transcriptionRequests;

        final result = await loaded.controller.testAsrProfile(draft);

        expect(
          server.transcriptionRequests,
          requestsBefore + 1,
          reason: '${variant.key} must still send the test upload',
        );
        expect(
          result.kind,
          AsrTranscriptionTestKind.success,
          reason: '${variant.key}: ${result.message}',
        );
        expect(
          (await loaded.harness.store.load()).profiles.single.verifiedAt,
          isNull,
          reason: '${variant.key} must not write verifiedAt to disk',
        );
        expect(
          loaded.harness.service.profilesDocument
              .profileById(_profileId)!
              .verifiedAt,
          isNull,
          reason: '${variant.key} must not write verifiedAt in memory',
        );
        expect(
          identical(loaded.controller.asrProfilesDocument, beforeDocument),
          isTrue,
          reason: '${variant.key} must leave the controller document unchanged',
        );
        expect(
          loaded.controller.asrProfilesDocument
              .profileById(_profileId)!
              .verifiedAt,
          isNull,
        );
        expect(
          loaded.controller.asrProfileCredentialStatusFor(_profileId),
          beforeCredential,
        );
        expect(loaded.harness.service.health.value, AsrServiceHealth.failed);
        expect(loaded.harness.service.healthDetail.value, _probeDetail);
        expect(
          notifications.count,
          0,
          reason: '${variant.key} must not notify',
        );
      }
    },
  );

  test('typed secret different from the stored one does not stamp', () async {
    final server = await _startServer();
    final loaded = await _loadedController(server);
    final saved = loaded.harness.service.profilesDocument.profileById(
      _profileId,
    )!;
    final notifications = _watchNotifications(loaded.controller);
    final beforeDocument = loaded.controller.asrProfilesDocument;
    final beforeCredential = loaded.controller.asrProfileCredentialStatusFor(
      _profileId,
    );

    final result = await loaded.controller.testAsrProfile(
      saved,
      secretFields: const AsrSecretBundle(apiKey: 'sk-typed-different'),
    );

    expect(
      result.kind,
      AsrTranscriptionTestKind.success,
      reason: result.message,
    );
    expect(
      (await loaded.harness.store.load()).profiles.single.verifiedAt,
      isNull,
    );
    expect(
      loaded.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNull,
    );
    expect(
      identical(loaded.controller.asrProfilesDocument, beforeDocument),
      isTrue,
    );
    expect(
      loaded.controller.asrProfileCredentialStatusFor(_profileId),
      beforeCredential,
    );
    expect(loaded.harness.service.health.value, AsrServiceHealth.failed);
    expect(loaded.harness.service.healthDetail.value, _probeDetail);
    expect(notifications.count, 0);
  });

  test(
    'typed secret equal to the stored one stamps and clears failed health',
    () async {
      final server = await _startServer();
      final loaded = await _loadedController(server);
      final saved = loaded.harness.service.profilesDocument.profileById(
        _profileId,
      )!;
      final notifications = _watchNotifications(loaded.controller);

      final result = await loaded.controller.testAsrProfile(
        saved,
        secretFields: const AsrSecretBundle(apiKey: _storedSecret),
      );

      expect(
        result.kind,
        AsrTranscriptionTestKind.success,
        reason: result.message,
      );
      // One read while testing plus the marking step's fresh credential read
      // from the saved profile's bundle store.
      expect(loaded.harness.secretStore.readCalls, greaterThanOrEqualTo(2));
      expect(
        (await loaded.harness.store.load()).profiles.single.verifiedAt,
        isNotNull,
      );
      expect(
        loaded.harness.service.profilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNotNull,
      );
      expect(
        loaded.controller.asrProfilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNotNull,
      );
      expect(loaded.harness.service.health.value, AsrServiceHealth.stopped);
      expect(loaded.harness.service.healthDetail.value, isNot(_probeDetail));
      expect(notifications.count, 1);
    },
  );

  test(
    'unchanged saved configuration stamps and clears failed health',
    () async {
      final server = await _startServer();
      final loaded = await _loadedController(server);
      final saved = loaded.harness.service.profilesDocument.profileById(
        _profileId,
      )!;
      final notifications = _watchNotifications(loaded.controller);

      final result = await loaded.controller.testAsrProfile(saved.copyWith());

      expect(
        result.kind,
        AsrTranscriptionTestKind.success,
        reason: result.message,
      );
      // The marking step re-reads the stored credential instead of trusting the
      // read performed while testing.
      expect(loaded.harness.secretStore.readCalls, greaterThanOrEqualTo(2));
      final written =
          (await loaded.harness.store.load()).profiles.single.verifiedAt;
      expect(written, isNotNull);
      expect(DateTime.tryParse(written!), isNotNull);
      expect(
        loaded.harness.service.profilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNotNull,
      );
      expect(
        loaded.controller.asrProfilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNotNull,
      );
      expect(loaded.harness.service.health.value, AsrServiceHealth.stopped);
      expect(loaded.harness.service.healthDetail.value, isNot(_probeDetail));
      expect(notifications.count, 1);
    },
  );

  test('stored secret replaced between test and marking is rejected', () async {
    final server = await _startServer();
    final rotating = _RotatingBundleStore(
      first: const AsrSecretBundle(apiKey: 'sk-old'),
      later: const AsrSecretBundle(apiKey: 'sk-rotated'),
    );
    final loaded = await _loadedController(server, secretStore: rotating);
    final saved = loaded.harness.service.profilesDocument.profileById(
      _profileId,
    )!;
    final notifications = _watchNotifications(loaded.controller);
    final beforeDocument = loaded.controller.asrProfilesDocument;

    final result = await loaded.controller.testAsrProfile(saved);

    expect(
      result.kind,
      AsrTranscriptionTestKind.success,
      reason: result.message,
    );
    expect(rotating.readCalls, greaterThanOrEqualTo(2));
    expect(
      (await loaded.harness.store.load()).profiles.single.verifiedAt,
      isNull,
    );
    expect(
      loaded.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNull,
    );
    expect(
      identical(loaded.controller.asrProfilesDocument, beforeDocument),
      isTrue,
    );
    expect(loaded.harness.service.health.value, AsrServiceHealth.failed);
    expect(loaded.harness.service.healthDetail.value, _probeDetail);
    expect(notifications.count, 0);
  });

  test(
    'secret ref changed between snapshot and marking does not stamp',
    () async {
      final server = await _startServer();
      final gated = _GatedBundleStore(const AsrSecretBundle(apiKey: 'sk-old'));
      final harness = await _profileHarness(server, secretStore: gated);
      final service = harness.service;
      await service.loadProfiles(publishHealth: false);
      service.restoreProbeFailure(AsrServiceHealth.failed, _probeDetail);
      final saved = service.profilesDocument.profileById(_profileId)!;
      final fingerprint = asrCredentialFingerprint(
        const AsrSecretBundle(apiKey: 'sk-old'),
      );

      gated.gateReadNumber = 1;
      final marking = service.markProfileVerifiedFromTest(
        saved,
        testedCredentialFingerprint: fingerprint,
      );
      await gated.readStarted.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            fail('timed out waiting for the marking credential read'),
      );

      // While the fresh credential read is pending, another writer switches the
      // profile to a different secret backend and the runtime reloads it.
      final updated = saved.copyWith(secretRef: AsrSecretRefs.file(saved.id));
      expect(
        await harness.store.save(
          service.profilesDocument.copyWith(profiles: <AsrProfile>[updated]),
        ),
        isTrue,
      );
      await service.loadProfiles(publishHealth: false);

      gated.readRelease.complete();
      final markingResult = await marking;

      expect(markingResult, isNull);
      expect((await harness.store.load()).profiles.single.verifiedAt, isNull);
      expect(
        service.profilesDocument.profileById(_profileId)!.verifiedAt,
        isNull,
      );
      expect(service.health.value, AsrServiceHealth.failed);
      expect(service.healthDetail.value, _probeDetail);
    },
  );

  test('persistVerification true applies the same rules', () async {
    final server = await _startServer();

    final differingHarness = await _profileHarness(server);
    await differingHarness.service.loadProfiles(publishHealth: false);
    final savedForDiffering = differingHarness.service.profilesDocument
        .profileById(_profileId)!;
    final differing = savedForDiffering.copyWith(model: 'gpt-other-model');
    final differingResult = await differingHarness.service.testProfile(
      differing,
      persistVerification: true,
    );
    expect(
      differingResult.kind,
      AsrTranscriptionTestKind.success,
      reason: differingResult.message,
    );
    expect(
      (await differingHarness.store.load()).profiles.single.verifiedAt,
      isNull,
    );
    expect(
      differingHarness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNull,
    );

    final savedHarness = await _profileHarness(server);
    await savedHarness.service.loadProfiles(publishHealth: false);
    final saved = savedHarness.service.profilesDocument.profileById(
      _profileId,
    )!;
    final savedResult = await savedHarness.service.testProfile(
      saved,
      persistVerification: true,
    );
    expect(
      savedResult.kind,
      AsrTranscriptionTestKind.success,
      reason: savedResult.message,
    );
    expect(
      (await savedHarness.store.load()).profiles.single.verifiedAt,
      isNotNull,
    );
    expect(
      savedHarness.service.profilesDocument.profileById(_profileId)!.verifiedAt,
      isNotNull,
    );
  });

  test(
    'stale response guarded by the caller changes no verification state',
    () async {
      final server = await _startServer();

      // A guard that already reports stale at call time.
      final first = await _loadedController(server);
      final firstSaved = first.harness.service.profilesDocument.profileById(
        _profileId,
      )!;
      final firstNotifications = _watchNotifications(first.controller);
      final firstBeforeDocument = first.controller.asrProfilesDocument;
      final firstBeforeCredential = first.controller
          .asrProfileCredentialStatusFor(_profileId);
      first.controller.asrTestResponseGuard = () => false;
      final firstResult = await first.controller.testAsrProfile(firstSaved);
      first.controller.asrTestResponseGuard = null;
      expect(
        firstResult.kind,
        AsrTranscriptionTestKind.success,
        reason: firstResult.message,
      );
      expect(
        (await first.harness.store.load()).profiles.single.verifiedAt,
        isNull,
      );
      expect(
        first.harness.service.profilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNull,
      );
      expect(
        identical(first.controller.asrProfilesDocument, firstBeforeDocument),
        isTrue,
      );
      expect(
        first.controller.asrProfileCredentialStatusFor(_profileId),
        firstBeforeCredential,
      );
      expect(first.harness.service.health.value, AsrServiceHealth.failed);
      expect(first.harness.service.healthDetail.value, _probeDetail);
      expect(firstNotifications.count, 0);

      // A guard bound to a mutable flag that turns false while the request is
      // paused by the server gate.
      final second = await _loadedController(server);
      final secondSaved = second.harness.service.profilesDocument.profileById(
        _profileId,
      )!;
      var current = true;
      second.controller.asrTestResponseGuard = () => current;
      final secondNotifications = _watchNotifications(second.controller);
      final secondBeforeDocument = second.controller.asrProfilesDocument;
      final secondBeforeCredential = second.controller
          .asrProfileCredentialStatusFor(_profileId);
      final reached = Completer<void>();
      final release = Completer<void>();
      server.transcriptionGate = (_) async {
        if (!reached.isCompleted) reached.complete();
        await release.future;
      };
      final secondPending = second.controller.testAsrProfile(secondSaved);
      await reached.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('timed out waiting for the paused request'),
      );
      current = false;
      release.complete();
      final secondResult = await secondPending;
      server.transcriptionGate = null;
      second.controller.asrTestResponseGuard = null;
      expect(
        secondResult.kind,
        AsrTranscriptionTestKind.success,
        reason: secondResult.message,
      );
      expect(
        (await second.harness.store.load()).profiles.single.verifiedAt,
        isNull,
      );
      expect(
        second.harness.service.profilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNull,
      );
      expect(
        identical(second.controller.asrProfilesDocument, secondBeforeDocument),
        isTrue,
      );
      expect(
        second.controller.asrProfileCredentialStatusFor(_profileId),
        secondBeforeCredential,
      );
      expect(second.harness.service.health.value, AsrServiceHealth.failed);
      expect(second.harness.service.healthDetail.value, _probeDetail);
      expect(secondNotifications.count, 0);

      // A guard that reports the response current lets the marking proceed.
      final third = await _loadedController(server);
      final thirdSaved = third.harness.service.profilesDocument.profileById(
        _profileId,
      )!;
      third.controller.asrTestResponseGuard = () => true;
      final thirdNotifications = _watchNotifications(third.controller);
      final thirdResult = await third.controller.testAsrProfile(thirdSaved);
      third.controller.asrTestResponseGuard = null;
      expect(
        thirdResult.kind,
        AsrTranscriptionTestKind.success,
        reason: thirdResult.message,
      );
      expect(
        (await third.harness.store.load()).profiles.single.verifiedAt,
        isNotNull,
      );
      expect(
        third.harness.service.profilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNotNull,
      );
      expect(
        third.controller.asrProfilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNotNull,
      );
      expect(third.harness.service.health.value, AsrServiceHealth.stopped);
      expect(thirdNotifications.count, 1);
    },
  );

  test('guard is read when the call starts', () async {
    final server = await _startServer();

    // The call starts unguarded; a guard installed while the request is
    // pending does not make this call stale.
    final unguarded = await _loadedController(server);
    final unguardedSaved = unguarded.harness.service.profilesDocument
        .profileById(_profileId)!;
    final unguardedNotifications = _watchNotifications(unguarded.controller);
    final firstReached = Completer<void>();
    final firstRelease = Completer<void>();
    server.transcriptionGate = (_) async {
      if (!firstReached.isCompleted) firstReached.complete();
      await firstRelease.future;
    };
    final firstPending = unguarded.controller.testAsrProfile(unguardedSaved);
    await firstReached.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => fail('timed out waiting for the paused request'),
    );
    unguarded.controller.asrTestResponseGuard = () => false;
    firstRelease.complete();
    final firstResult = await firstPending;
    server.transcriptionGate = null;
    unguarded.controller.asrTestResponseGuard = null;
    expect(
      firstResult.kind,
      AsrTranscriptionTestKind.success,
      reason: firstResult.message,
    );
    expect(unguarded.harness.secretStore.readCalls, greaterThanOrEqualTo(2));
    expect(
      (await unguarded.harness.store.load()).profiles.single.verifiedAt,
      isNotNull,
    );
    expect(
      unguarded.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNotNull,
    );
    expect(unguarded.harness.service.health.value, AsrServiceHealth.stopped);
    expect(unguardedNotifications.count, 1);

    // A guard installed at call time and cleared from the slot while the
    // request is pending still belongs to the call.
    final guarded = await _loadedController(server);
    final guardedSaved = guarded.harness.service.profilesDocument.profileById(
      _profileId,
    )!;
    guarded.controller.asrTestResponseGuard = () => true;
    final guardedNotifications = _watchNotifications(guarded.controller);
    final secondReached = Completer<void>();
    final secondRelease = Completer<void>();
    server.transcriptionGate = (_) async {
      if (!secondReached.isCompleted) secondReached.complete();
      await secondRelease.future;
    };
    final secondPending = guarded.controller.testAsrProfile(guardedSaved);
    await secondReached.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => fail('timed out waiting for the paused request'),
    );
    guarded.controller.asrTestResponseGuard = null;
    secondRelease.complete();
    final secondResult = await secondPending;
    server.transcriptionGate = null;
    expect(
      secondResult.kind,
      AsrTranscriptionTestKind.success,
      reason: secondResult.message,
    );
    expect(guarded.harness.secretStore.readCalls, greaterThanOrEqualTo(2));
    expect(
      (await guarded.harness.store.load()).profiles.single.verifiedAt,
      isNotNull,
    );
    expect(
      guarded.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNotNull,
    );
    expect(guarded.harness.service.health.value, AsrServiceHealth.stopped);
    expect(guardedNotifications.count, 1);
  });

  test('guard turning stale during the marking read writes nothing', () async {
    final server = await _startServer();
    final gated = _GatedBundleStore(
      const AsrSecretBundle(apiKey: _storedSecret),
    );
    final loaded = await _loadedController(server, secretStore: gated);
    final saved = loaded.harness.service.profilesDocument.profileById(
      _profileId,
    )!;
    var current = true;
    loaded.controller.asrTestResponseGuard = () => current;
    final notifications = _watchNotifications(loaded.controller);
    final beforeDocument = loaded.controller.asrProfilesDocument;
    final beforeCredential = loaded.controller.asrProfileCredentialStatusFor(
      _profileId,
    );

    // The test's own read is not gated; the marking's fresh read is the
    // second one.
    gated.gateReadNumber = 2;
    final pending = loaded.controller.testAsrProfile(saved);
    await gated.readStarted.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () =>
          fail('timed out waiting for the marking credential read'),
    );
    current = false;
    gated.readRelease.complete();
    final result = await pending;
    loaded.controller.asrTestResponseGuard = null;

    expect(
      result.kind,
      AsrTranscriptionTestKind.success,
      reason: result.message,
    );
    expect(gated.readCalls, greaterThanOrEqualTo(2));
    expect(
      (await loaded.harness.store.load()).profiles.single.verifiedAt,
      isNull,
    );
    expect(
      loaded.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNull,
    );
    expect(
      identical(loaded.controller.asrProfilesDocument, beforeDocument),
      isTrue,
    );
    expect(
      loaded.controller.asrProfileCredentialStatusFor(_profileId),
      beforeCredential,
    );
    expect(loaded.harness.service.health.value, AsrServiceHealth.failed);
    expect(loaded.harness.service.healthDetail.value, _probeDetail);
    expect(notifications.count, 0);
  });

  test('test before the runtime document was loaded still checks identity and credential', () async {
    final server = await _startServer();

    // Differing draft: success, but nothing is stamped and nothing is
    // adopted; the runtime still loads the document to compare against.
    final differingHarness = await _profileHarness(server);
    final differingController = _controller(
      _FakeBle(),
      await _openIdentityStore(),
      differingHarness.service,
    );
    differingHarness.service.restoreProbeFailure(
      AsrServiceHealth.failed,
      _probeDetail,
    );
    final differingNotifications = _watchNotifications(differingController);
    final differingDocument = differingController.asrProfilesDocument;
    final savedForDiffering =
        (await differingHarness.store.load()).profiles.single;
    final differing = savedForDiffering.copyWith(model: 'gpt-other-model');
    expect(differingController.asrProfilesLoaded, isFalse);
    expect(differingHarness.service.profilesLoaded, isFalse);

    final differingResult = await differingController.testAsrProfile(differing);

    expect(
      differingResult.kind,
      AsrTranscriptionTestKind.success,
      reason: differingResult.message,
    );
    expect(
      (await differingHarness.store.load()).profiles.single.verifiedAt,
      isNull,
    );
    expect(differingHarness.service.profilesLoaded, isTrue);
    expect(
      differingHarness.service.profilesDocument.profileById(_profileId),
      isNotNull,
    );
    expect(
      differingHarness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNull,
    );
    expect(differingController.asrProfilesLoaded, isFalse);
    expect(
      identical(differingController.asrProfilesDocument, differingDocument),
      isTrue,
    );
    expect(
      differingController.asrProfilesDocument.profileById(_profileId),
      isNull,
    );
    expect(differingHarness.service.health.value, AsrServiceHealth.failed);
    expect(differingHarness.service.healthDetail.value, _probeDetail);
    expect(differingNotifications.count, 0);

    // Matching draft: the document is loaded, adopted, stamped and the
    // failed health is cleared.
    final matchingHarness = await _profileHarness(server);
    final matchingController = _controller(
      _FakeBle(),
      await _openIdentityStore(),
      matchingHarness.service,
    );
    matchingHarness.service.restoreProbeFailure(
      AsrServiceHealth.failed,
      _probeDetail,
    );
    final matchingNotifications = _watchNotifications(matchingController);
    final matchingSaved = (await matchingHarness.store.load()).profiles.single;
    expect(matchingController.asrProfilesLoaded, isFalse);

    final matchingResult = await matchingController.testAsrProfile(
      matchingSaved,
    );

    expect(
      matchingResult.kind,
      AsrTranscriptionTestKind.success,
      reason: matchingResult.message,
    );
    expect(matchingController.asrProfilesLoaded, isTrue);
    expect(
      matchingController.asrProfilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNotNull,
    );
    expect(
      (await matchingHarness.store.load()).profiles.single.verifiedAt,
      isNotNull,
    );
    expect(matchingHarness.service.health.value, AsrServiceHealth.stopped);
    expect(matchingNotifications.count, 1);

    // Direct persistVerification also loads, checks and writes without a
    // prior load.
    final directHarness = await _profileHarness(server);
    final directSaved = (await directHarness.store.load()).profiles.single;
    expect(directHarness.service.profilesLoaded, isFalse);

    final directResult = await directHarness.service.testProfile(
      directSaved,
      persistVerification: true,
    );

    expect(
      directResult.kind,
      AsrTranscriptionTestKind.success,
      reason: directResult.message,
    );
    expect(
      (await directHarness.store.load()).profiles.single.verifiedAt,
      isNotNull,
    );
    expect(
      directHarness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNotNull,
    );
  });

  test(
    'marking write failure adopts nothing and still clears failed health',
    () async {
      final server = await _startServer();
      final loaded = await _loadedController(server);
      final saved = loaded.harness.service.profilesDocument.profileById(
        _profileId,
      )!;
      final notifications = _watchNotifications(loaded.controller);
      final beforeDocument = loaded.controller.asrProfilesDocument;

      // A directory at the profiles path makes the store save fail.
      await loaded.harness.profilesFile.delete();
      await Directory(loaded.harness.profilesFile.path).create(recursive: true);

      final result = await loaded.controller.testAsrProfile(saved);

      expect(
        result.kind,
        AsrTranscriptionTestKind.success,
        reason: result.message,
      );
      // The test read the credential and the marking re-read it fresh before
      // attempting the write.
      expect(loaded.harness.secretStore.readCalls, greaterThanOrEqualTo(2));
      expect(
        loaded.harness.service.profilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNull,
      );
      expect(
        loaded.controller.asrProfilesDocument
            .profileById(_profileId)!
            .verifiedAt,
        isNull,
      );
      expect(
        identical(loaded.controller.asrProfilesDocument, beforeDocument),
        isTrue,
      );
      expect(loaded.harness.service.health.value, AsrServiceHealth.stopped);
      expect(notifications.count, 1);
    },
  );

  test('no-auth openAI profile (empty bundle) stamps when unchanged', () async {
    final server = await _startServer();

    // The unchanged no-auth profile resolves to an empty credential bundle and
    // still stamps verifiedAt and clears failed health.
    final unchanged = await _loadedController(
      server,
      profile: _noAuthProfile(server),
      secret: null,
    );
    final saved = unchanged.harness.service.profilesDocument.profileById(
      _profileId,
    )!;
    final unchangedNotifications = _watchNotifications(unchanged.controller);

    final unchangedResult = await unchanged.controller.testAsrProfile(saved);

    expect(
      unchangedResult.kind,
      AsrTranscriptionTestKind.success,
      reason: unchangedResult.message,
    );
    expect(
      (await unchanged.harness.store.load()).profiles.single.verifiedAt,
      isNotNull,
    );
    expect(
      unchanged.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNotNull,
    );
    expect(
      unchanged.controller.asrProfilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNotNull,
    );
    expect(unchanged.harness.service.health.value, AsrServiceHealth.stopped);
    expect(unchangedNotifications.count, 1);

    // A changed draft of the same no-auth profile must not stamp either: the
    // empty bundle does not skip the saved-configuration identity check.
    final renamed = await _loadedController(
      server,
      profile: _noAuthProfile(server),
      secret: null,
    );
    final renamedSaved = renamed.harness.service.profilesDocument.profileById(
      _profileId,
    )!;
    final renamedNotifications = _watchNotifications(renamed.controller);

    final renamedResult = await renamed.controller.testAsrProfile(
      renamedSaved.copyWith(label: 'Renamed'),
    );

    expect(
      renamedResult.kind,
      AsrTranscriptionTestKind.success,
      reason: renamedResult.message,
    );
    expect(
      (await renamed.harness.store.load()).profiles.single.verifiedAt,
      isNull,
    );
    expect(
      renamed.harness.service.profilesDocument
          .profileById(_profileId)!
          .verifiedAt,
      isNull,
    );
    expect(renamed.harness.service.health.value, AsrServiceHealth.failed);
    expect(renamedNotifications.count, 0);
  });
}

// ── Fixtures and helpers ────────────────────────────────────────────────

AsrProfile _editorProfile(FakeAsrServer server) => AsrProfile(
  id: _profileId,
  label: 'OpenAI',
  provider: AsrProviderIds.openAi,
  baseUrl: server.baseUrl,
  model: 'gpt-transcribe',
  mode: AsrMode.auto,
  options: const <String, Object?>{'fieldProfile': 'openai'},
  secretRef: 'memory:$_profileId',
);

AsrProfile _noAuthProfile(FakeAsrServer server) => AsrProfile(
  id: _profileId,
  label: 'Local OpenAI',
  provider: AsrProviderIds.openAi,
  baseUrl: server.baseUrl,
  model: 'gpt-transcribe',
  mode: AsrMode.batch,
  options: const <String, Object?>{
    'authMode': 'none',
    'fieldProfile': 'openai',
  },
  secretRef: null,
);

Future<FakeAsrServer> _startServer() async {
  final server = await FakeAsrServer.start();
  server.transcriptionText = (_) => 'ok';
  addTearDown(server.close);
  return server;
}

class _Harness {
  _Harness({
    required this.service,
    required this.store,
    required this.profilesFile,
    required this.secretStore,
  });

  final AsrService service;
  final AsrProfileStore store;
  final File profilesFile;
  final _CountingBundleStore secretStore;
}

int _harnessCounter = 0;

Future<_Harness> _profileHarness(
  FakeAsrServer server, {
  AsrProfile? profile,
  AsrSecretBundleStore? secretStore,
  String? secret = _storedSecret,
}) async {
  final stamp = '${DateTime.now().microsecondsSinceEpoch}_${_harnessCounter++}';
  final profilesFile = File(p.join(_settingsDir.path, 'profiles_$stamp.json'));
  final legacyFile = File(p.join(_settingsDir.path, 'legacy_$stamp.json'));
  final journalFile = File(p.join(_settingsDir.path, 'journal_$stamp.json'));
  AsrSecretSaveJournal.debugFileOverride = journalFile;
  addTearDown(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    await AsrProfileStore.debugDrainPendingWrites();
    for (final file in <File>[
      profilesFile,
      legacyFile,
      journalFile,
      File('${profilesFile.path}.corrupt'),
    ]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  });
  final store = AsrProfileStore(
    fileResolver: () async => profilesFile,
    legacyFileResolver: () async => legacyFile,
  );
  final AsrSecretBundleStore inner;
  if (secretStore != null) {
    inner = secretStore;
  } else {
    final memory = MemoryAsrSecretBundleStore();
    if (secret != null) {
      await memory.write(AsrSecretBundle(apiKey: secret));
    }
    inner = memory;
  }
  final counted = _CountingBundleStore(inner);
  final seeded = profile ?? _editorProfile(server);
  await store.save(
    AsrProfilesDocument(
      activeProfileId: seeded.id,
      profiles: <AsrProfile>[seeded],
    ),
  );
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
    profileSecretStore: counted,
    pcmPort: 1,
    logSink: (_) {},
  );
  addTearDown(service.dispose);
  return _Harness(
    service: service,
    store: store,
    profilesFile: profilesFile,
    secretStore: counted,
  );
}

Future<TakeIdentityStore> _openIdentityStore() async {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  await store.load();
  return store;
}

RecorderController _controller(
  _FakeBle ble,
  TakeIdentityStore store,
  AsrService asr,
) {
  final fixedNow = DateTime.now();
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    clock: () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  controller.encryptReady = true;
  controller.connected = true;
  controller.phase = AppPhase.ready;
  controller.activeDevice = ScannedDevice(
    id: _deviceId,
    name: 'Recorder $_deviceId',
    rssi: -50,
  );
  addTearDown(controller.dispose);
  return controller;
}

Future<({_Harness harness, RecorderController controller})> _loadedController(
  FakeAsrServer server, {
  AsrProfile? profile,
  AsrSecretBundleStore? secretStore,
  String? secret = _storedSecret,
}) async {
  final harness = await _profileHarness(
    server,
    profile: profile,
    secretStore: secretStore,
    secret: secret,
  );
  final controller = _controller(
    _FakeBle(),
    await _openIdentityStore(),
    harness.service,
  );
  await controller.loadAsrProfiles();
  harness.service.restoreProbeFailure(AsrServiceHealth.failed, _probeDetail);
  return (harness: harness, controller: controller);
}

class _NotificationCounter {
  int count = 0;
}

_NotificationCounter _watchNotifications(RecorderController controller) {
  final counter = _NotificationCounter();
  void listener() => counter.count++;
  controller.addListener(listener);
  addTearDown(() => controller.removeListener(listener));
  return counter;
}

/// Counts credential reads and forwards everything to [inner].
class _CountingBundleStore implements AsrSecretBundleStore {
  _CountingBundleStore(this.inner);

  final AsrSecretBundleStore inner;
  int readCalls = 0;
  int existsCalls = 0;

  @override
  AsrSecretBackend get backend => inner.backend;

  @override
  Future<AsrSecretProbe> probe() => inner.probe();

  @override
  Future<AsrSecretBundle?> read() {
    readCalls++;
    return inner.read();
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) => inner.write(bundle);

  @override
  Future<void> delete() => inner.delete();

  @override
  Future<bool> exists() {
    existsCalls++;
    return inner.exists();
  }
}

/// Returns [first] on the first read and [later] on every following read.
class _RotatingBundleStore implements AsrSecretBundleStore {
  _RotatingBundleStore({required this.first, required this.later});

  final AsrSecretBundle first;
  final AsrSecretBundle later;
  int readCalls = 0;

  @override
  AsrSecretBackend get backend => AsrSecretBackend.memory;

  @override
  Future<AsrSecretProbe> probe() async => const AsrSecretProbe.available();

  @override
  Future<AsrSecretBundle?> read() async {
    readCalls++;
    return readCalls == 1 ? first : later;
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) async => true;

  @override
  Future<void> delete() async {}

  @override
  Future<bool> exists() async => true;
}

/// Holds the chosen read open until the test releases it.
class _GatedBundleStore implements AsrSecretBundleStore {
  _GatedBundleStore(this.bundle);

  final AsrSecretBundle bundle;
  int readCalls = 0;
  int? gateReadNumber;
  final Completer<void> readStarted = Completer<void>();
  final Completer<void> readRelease = Completer<void>();

  @override
  AsrSecretBackend get backend => AsrSecretBackend.memory;

  @override
  Future<AsrSecretProbe> probe() async => const AsrSecretProbe.available();

  @override
  Future<AsrSecretBundle?> read() async {
    final call = ++readCalls;
    if (gateReadNumber == call) {
      if (!readStarted.isCompleted) readStarted.complete();
      await readRelease.future;
    }
    return bundle;
  }

  @override
  Future<bool> write(AsrSecretBundle next) async => true;

  @override
  Future<void> delete() async {}

  @override
  Future<bool> exists() async => true;
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }
}
