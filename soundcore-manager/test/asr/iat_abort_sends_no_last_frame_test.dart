// A cancelled IAT segment must not send its stream-completion frame.
//
// The adapter feeds audio in slices and yields between them so a cancel stays
// responsive. An abort that is observed during the last yield, after the final
// slice was sent, used to fall through to the normal close, which sends the
// status-2 completion frame. The invariant is "no frame after the abort was
// observed": the request is closed without the completion frame instead.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_iat_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_cloud_fakes.dart';

/// Abort token that aborts itself asynchronously right after the
/// [flipOnCheck]-th read of [isAborted] returned false: the cancel lands while
/// the adapter waits after that read, as a real cancel does between two
/// slices.
class _ScriptedAbort extends AsrRequestAbort {
  _ScriptedAbort(this.flipOnCheck);

  final int flipOnCheck;
  int checks = 0;
  bool flipped = false;

  @override
  bool get isAborted {
    if (super.isAborted) return true;
    checks++;
    if (checks == flipOnCheck) {
      Future<void>.microtask(_flip);
    }
    return false;
  }

  void _flip() {
    flipped = true;
    abort();
  }
}

int _framesWithStatus(FakeCloudWsServer server, int status) {
  var count = 0;
  for (final connection in server.connections) {
    for (final message in connection.messages) {
      if (message is! String) continue;
      try {
        final decoded = jsonDecode(message);
        final data = decoded is Map ? decoded['data'] : null;
        if (data is Map && data['status'] == status) count++;
      } catch (_) {}
    }
  }
  return count;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('an abort observed after the last audio slice sends no completion frame', () async {
    final ws = await FakeCloudWsServer.start((connection) {});
    addTearDown(ws.close);
    final profile = AsrProfile(
      id: 'p_iat',
      label: 'IAT',
      provider: AsrProviderIds.xfyunIat,
      baseUrl: '${ws.wsBase}/v2/iat',
      language: 'zh',
      mode: AsrMode.auto,
      timeoutMs: 15000,
    );
    const secret = AsrSecretBundle(
      appId: 'app-iat',
      apiKey: 'key-iat',
      apiSecret: 'secret-iat',
    );
    const adapter = AsrXfyunIatAdapter();
    const slices = 600;
    final pcm = Uint8List(slices * 32000);
    // The adapter reads the token once before the loop and once per slice at
    // the top of the loop. Flipping after the read of the last slice models a
    // cancel that lands in the yield which follows it; the next read must
    // happen before the segment is completed (the session splits a slice into
    // endpoint-sized audio frames).
    final abort = _ScriptedAbort(slices + 1);
    Object? error;
    try {
      await adapter
          .transcribePcm16k(
            profile,
            secret,
            pcm,
            timeout: const Duration(seconds: 5),
            abort: abort,
          )
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      error = e;
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(error, isA<AsrRequestCancelledException>());
    expect(abort.flipped, isTrue);
    expect(
      _framesWithStatus(ws, 1),
      greaterThan(0),
      reason: 'the audio frames reached the endpoint before the abort',
    );
    expect(
      _framesWithStatus(ws, 2),
      0,
      reason: 'no stream-completion frame may be sent after the abort',
    );
  });

  test('an uncancelled segment still sends its completion frame (control)', () async {
    final ws = await FakeCloudWsServer.start((connection) {});
    addTearDown(ws.close);
    final profile = AsrProfile(
      id: 'p_iat',
      label: 'IAT',
      provider: AsrProviderIds.xfyunIat,
      baseUrl: '${ws.wsBase}/v2/iat',
      language: 'zh',
      mode: AsrMode.auto,
      timeoutMs: 300,
    );
    const secret = AsrSecretBundle(
      appId: 'app-iat',
      apiKey: 'key-iat',
      apiSecret: 'secret-iat',
    );
    const adapter = AsrXfyunIatAdapter();
    final pcm = Uint8List(32000);
    // The fake endpoint answers nothing: the adapter gives up on its own
    // timeout, and how it reports that is not what this control pins.
    try {
      await adapter.transcribePcm16k(
        profile,
        secret,
        pcm,
        timeout: const Duration(seconds: 2),
      );
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 150));
    // The completion frame is repeated until the endpoint answers, so the
    // count is at least one here.
    expect(_framesWithStatus(ws, 1), greaterThan(0));
    expect(
      _framesWithStatus(ws, 2),
      greaterThan(0),
      reason: 'a segment that was not cancelled completes normally',
    );
  });
}
