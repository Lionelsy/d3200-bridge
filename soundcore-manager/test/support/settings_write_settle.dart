import 'dart:async';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Waits until every queued [AppSettingsStore] write has really landed.
///
/// A settings write started from a widget test runs inside the test's
/// `FakeAsync` zone: real file I/O only progresses while `runAsync` is
/// active, while the save chain's continuations only run while the fake queue
/// is pumped. Alternating the two advances both halves without a fixed sleep.
Future<void> settleSettingsWrites(
  WidgetTester tester, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  var drained = false;
  unawaited(
    AppSettingsStore.debugDrainPendingWrites().whenComplete(
      () => drained = true,
    ),
  );
  final deadline = DateTime.now().add(timeout);
  while (!drained) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for AppSettingsStore writes to settle');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
}

/// Settles queued settings writes and hands the process-global save chain
/// back to the root zone.
///
/// A save triggered in one widget test belongs to that test's `FakeAsync`
/// zone, so a later test chaining on the completed future would wait forever.
/// Draining and appending one root-zone no-op save keeps later tests able to
/// persist. The re-anchor rewrites the test's settings file with defaults, so
/// call this only after the test's own disk assertions.
Future<void> settleAndReanchorSettingsWrites(WidgetTester tester) async {
  try {
    await settleSettingsWrites(tester);
  } catch (_) {
    // Best effort: never fail a test on the re-anchor itself.
  }
  late Future<void> anchored;
  Zone.root.run(() {
    anchored = AppSettingsStore.save(const AppSettings());
  });
  var settled = false;
  unawaited(
    anchored.whenComplete(() => settled = true),
  );
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!settled && DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}
