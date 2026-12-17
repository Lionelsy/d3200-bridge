import 'dart:async';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// Shared play toggle used by the inline player and the detail keyboard.
///
/// The only side effect under test is the SnackBar for a *new* playback
/// failure; playback state itself stays with the controller tests.
void main() {
  const path = '/tmp/1783917051_访谈记录.opus';

  Future<BuildContext> pumpHost(
    WidgetTester tester,
    _ToggleController controller,
  ) async {
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              host = context;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return host;
  }

  testWidgets('forwards the path and optional fileId and stays silent on ok', (
    tester,
  ) async {
    final c = _ToggleController();
    addTearDown(c.dispose);
    final context = await pumpHost(tester, c);

    await toggleLocalPlayback(context, c, path: path, fileId: 42);
    await tester.pumpAndSettle();
    expect(c.played, [path]);
    expect(c.fileIds, [42]);
    expect(c.playingPath, path);
    expect(c.isPlaying, isTrue);
    expect(find.byType(SnackBar), findsNothing);

    await toggleLocalPlayback(context, c, path: path);
    await tester.pumpAndSettle();
    expect(c.fileIds.last, isNull);
    expect(c.isPlaying, isFalse);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('reports a new playback failure in a SnackBar', (tester) async {
    final c = _ToggleController()
      ..onPlay = ((c) {
        c
          ..errorMessage = '找不到录音，请重新下载'
          ..playingPath = null
          ..isPlaying = false;
      });
    addTearDown(c.dispose);
    final context = await pumpHost(tester, c);

    await toggleLocalPlayback(context, c, path: path);
    await tester.pumpAndSettle();
    expect(find.text('找不到录音，请重新下载'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'does not repeat an error that was already present before the tap',
    (tester) async {
      final c = _ToggleController()
        ..errorMessage = '旧错误'
        ..onPlay = ((c) {
          c
            ..errorMessage = '旧错误'
            ..playingPath = null
            ..isPlaying = false;
        });
      addTearDown(c.dispose);
      final context = await pumpHost(tester, c);

      await toggleLocalPlayback(context, c, path: path);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('旧错误'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('does not pop a leftover error when the same track is playing', (
    tester,
  ) async {
    final c = _ToggleController()
      ..errorMessage = '旧错误'
      ..playingPath = path
      ..isPlaying = false
      ..onPlay = ((c) {
        c
          ..errorMessage = '旧错误'
          ..isPlaying = true;
      });
    addTearDown(c.dispose);
    final context = await pumpHost(tester, c);

    await toggleLocalPlayback(context, c, path: path);
    await tester.pumpAndSettle();
    expect(c.playingPath, path);
    expect(c.isPlaying, isTrue);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'does not report a new error while the same track stays playing',
    (tester) async {
      final c = _ToggleController()
        ..playingPath = path
        ..isPlaying = false
        ..onPlay = ((c) {
          c
            ..errorMessage = '找不到录音，请重新下载'
            ..isPlaying = true;
        });
      addTearDown(c.dispose);
      final context = await pumpHost(tester, c);

      await toggleLocalPlayback(context, c, path: path);
      await tester.pumpAndSettle();
      expect(c.playingPath, path);
      expect(c.isPlaying, isTrue);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('skips the SnackBar when the host is gone after await', (
    tester,
  ) async {
    final gate = Completer<void>();
    final c = _ToggleController()
      ..gate = gate
      ..onPlay = ((c) {
        c
          ..errorMessage = '找不到录音，请重新下载'
          ..playingPath = null
          ..isPlaying = false;
      });
    addTearDown(c.dispose);
    final context = await pumpHost(tester, c);

    final future = toggleLocalPlayback(context, c, path: path);
    await tester.pumpWidget(const SizedBox.shrink());
    gate.complete();
    await tester.pump();
    await future;
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

class _ToggleController extends RecorderController {
  _ToggleController() : super(loadPersistedState: false);

  final played = <String>[];
  final fileIds = <int?>[];
  Completer<void>? gate;
  void Function(_ToggleController c)? onPlay;

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    played.add(path);
    fileIds.add(fileId);
    final pending = gate;
    if (pending != null) await pending.future;
    final action = onPlay;
    if (action != null) {
      action(this);
    } else {
      if (playingPath == path) {
        isPlaying = !isPlaying;
      } else {
        playingPath = path;
        isPlaying = true;
        position = Duration.zero;
        duration = const Duration(minutes: 1);
      }
    }
    notifyListeners();
  }
}
