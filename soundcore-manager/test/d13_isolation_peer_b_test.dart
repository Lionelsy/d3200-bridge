// D13 isolation peer B.
//
// Mirror image of peer A, with one deliberate difference: this file installs
// **no** explicit root. It relies on `test/flutter_test_config.dart`, which
// creates a unique fallback root for every test file. That is the safety net
// for future suites that forget `installAppTestRoot`; peer A proves the
// explicit seam, peer B proves the automatic one, and running them together
// proves both resolve the same fileId/settings names without touching.
//
// Proof command (fresh TMPDIR, default-isolation check separate):
//
//   tmp=$(mktemp -d)
//   TMPDIR="$tmp" D13_ISOLATION_RUN="d13-$(date +%s)-$$" \
//     flutter test --concurrency=2 \
//     test/d13_isolation_peer_a_test.dart test/d13_isolation_peer_b_test.dart
//   test ! -e "$tmp/AnkerRecorder"

import 'package:flutter_test/flutter_test.dart';

import 'support/d13_isolation_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'peer B keeps its own fileId/settings using only the per-file fallback',
    () async {
      await runD13PeerIsolationScenario(self: d13PeerB, sibling: d13PeerA);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
