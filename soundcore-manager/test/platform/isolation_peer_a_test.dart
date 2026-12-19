// Isolation peer A.
//
// The two peer files use the same file id, the same settings keys and the same
// file-key entry, but different bytes. Peer A installs an explicit root with
// `installAppTestRoot`; peer B installs nothing and relies on
// `test/flutter_test_config.dart`'s per-file fallback root. Run alone, each one
// proves all of its artifacts resolve under its own root. Run together with the
// rendezvous token, each one also proves the other process's values survived
// under a different root:
//
//   tmp=$(mktemp -d)
//   TMPDIR="$tmp" ISOLATION_JOIN_TOKEN="isolation-$(date +%s)-$$" \
//     flutter test --concurrency=2 \
//     test/platform/isolation_peer_a_test.dart test/platform/isolation_peer_b_test.dart
//   test ! -e "$tmp/AnkerRecorder"
//
// Before per-file isolation both files fell back to `$TMPDIR/AnkerRecorder`, so the later
// writer overwrote `exports/1700000102.opus` and `app_settings.json`.

import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/isolation_harness.dart';

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_isolation_peer_a_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  test(
    'peer A keeps its own fileId/settings while peer B writes the same names',
    () async {
      await runPeerIsolationScenario(
        testRoot: _testRoot,
        self: isolationPeerA,
        sibling: isolationPeerB,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
