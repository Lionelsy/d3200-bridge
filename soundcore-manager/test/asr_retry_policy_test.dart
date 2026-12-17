// Retry policy semantics for ASR transport failures: classification, backoff,
// Retry-After handling, cancellation and permanent failures.
//
// Pure unit tests with an injected sleep; nothing touches the network or disk.

import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AsrTransportException classification', () {
    test('auth is never retryable; http is retryable only for 408/429/5xx', () {
      expect(
        const AsrTransportException(
          AsrTransportFailure.auth,
          'bad key',
          statusCode: 401,
        ).isRetryable,
        isFalse,
      );
      for (final status in [408, 429, 500, 502, 503]) {
        expect(
          AsrTransportException(
            AsrTransportFailure.http,
            'HTTP $status',
            statusCode: status,
          ).isRetryable,
          isTrue,
          reason: 'HTTP $status should be retryable',
        );
      }
      for (final status in [400, 401, 403, 404, 302, 301]) {
        expect(
          AsrTransportException(
            AsrTransportFailure.http,
            'HTTP $status',
            statusCode: status,
          ).isRetryable,
          isFalse,
          reason: 'HTTP $status should not be retryable',
        );
      }
      expect(
        const AsrTransportException(
          AsrTransportFailure.http,
          'HTTP without code',
        ).isRetryable,
        isFalse,
      );
    });

    test('network is retryable unless permanent; timeout is retryable', () {
      expect(
        const AsrTransportException(
          AsrTransportFailure.network,
          'connection reset',
        ).isRetryable,
        isTrue,
      );
      expect(
        const AsrTransportException(
          AsrTransportFailure.network,
          'TLS handshake failed',
          permanent: true,
        ).isRetryable,
        isFalse,
      );
      expect(
        const AsrTransportException(
          AsrTransportFailure.timeout,
          'ASR 批量请求超时',
        ).isRetryable,
        isTrue,
      );
    });

    test('retryAfter and permanent fields are optional and preserved', () {
      const error = AsrTransportException(
        AsrTransportFailure.http,
        'ASR 批量请求返回 HTTP 429',
        statusCode: 429,
        retryAfter: Duration(seconds: 1),
      );
      expect(error.statusCode, 429);
      expect(error.retryAfter, const Duration(seconds: 1));
      expect(error.permanent, isFalse);
      expect(error.toString(), contains('http'));
      expect(error.toString(), contains('429'));
    });
  });

  group('AsrRetryPolicy.parseRetryAfter', () {
    test('parses non-negative seconds', () {
      expect(
        AsrRetryPolicy.parseRetryAfter('2'),
        const Duration(seconds: 2),
      );
      expect(AsrRetryPolicy.parseRetryAfter('0'), Duration.zero);
      expect(AsrRetryPolicy.parseRetryAfter('-1'), isNull);
      expect(AsrRetryPolicy.parseRetryAfter('abc'), isNull);
      expect(AsrRetryPolicy.parseRetryAfter(''), isNull);
      expect(AsrRetryPolicy.parseRetryAfter(null), isNull);
    });

    test('parses HTTP dates relative to the injected clock and clamps past', () {
      final now = DateTime.utc(2015, 10, 21, 7, 27, 55);
      expect(
        AsrRetryPolicy.parseRetryAfter(
          'Wed, 21 Oct 2015 07:28:00 GMT',
          now: () => now,
        ),
        const Duration(seconds: 5),
      );
      expect(
        AsrRetryPolicy.parseRetryAfter(
          'Wed, 21 Oct 2015 07:28:00 GMT',
          now: () => DateTime.utc(2015, 10, 21, 7, 29, 0),
        ),
        Duration.zero,
      );
    });
  });

  group('AsrRetryPolicy.run', () {
    test('first success makes one attempt and never sleeps', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final result = await AsrRetryPolicy().run<String>(() async {
        attempts++;
        return 'ok';
      }, sleep: (delay) async => sleeps.add(delay));
      expect(result, 'ok');
      expect(attempts, 1);
      expect(sleeps, isEmpty);
    });

    test('500 then success retries once with base delay', () async {
      final sleeps = <Duration>[];
      final events = <String>[];
      var attempts = 0;
      final policy = AsrRetryPolicy(
        maxAttempts: 3,
        baseDelay: const Duration(milliseconds: 10),
        maxDelay: const Duration(seconds: 1),
      );
      final result = await policy.run<String>(
        () async {
          attempts++;
          events.add('attempt:$attempts');
          if (attempts == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 500',
              statusCode: 500,
            );
          }
          return 'recovered';
        },
        onRetry: (error, nextAttempt, delay) {
          events.add('retry:${error.kind.name}:$nextAttempt:${delay.inMilliseconds}');
        },
        sleep: (delay) async {
          events.add('sleep:${delay.inMilliseconds}');
          sleeps.add(delay);
        },
      );
      expect(result, 'recovered');
      expect(attempts, 2);
      expect(sleeps, [const Duration(milliseconds: 10)]);
      expect(events, [
        'attempt:1',
        'retry:http:2:10',
        'sleep:10',
        'attempt:2',
      ]);
    });

    test('Retry-After replaces exponential delay', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final policy = AsrRetryPolicy(
        maxAttempts: 3,
        baseDelay: const Duration(milliseconds: 10),
        maxDelay: const Duration(seconds: 4),
      );
      final text = await policy.run<String>(
        () async {
          attempts++;
          if (attempts == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration(seconds: 1),
            );
          }
          return 'ok';
        },
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(text, 'ok');
      expect(attempts, 2);
      expect(sleeps, [const Duration(seconds: 1)]);
    });

    test('Retry-After above maxRetryAfter fails immediately without sleeping', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      const error = AsrTransportException(
        AsrTransportFailure.http,
        'HTTP 429',
        statusCode: 429,
        retryAfter: Duration(seconds: 60),
      );
      final policy = AsrRetryPolicy(maxRetryAfter: const Duration(seconds: 10));
      await expectLater(
        policy.run<String>(() async {
          attempts++;
          throw error;
        }, sleep: (delay) async => sleeps.add(delay)),
        throwsA(
          isA<AsrTransportException>()
              .having((e) => e.statusCode, 'statusCode', 429)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                const Duration(seconds: 60),
              ),
        ),
      );
      expect(attempts, 1);
      expect(sleeps, isEmpty);
    });

    test('Retry-After equal to maxRetryAfter is still honored', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final policy = AsrRetryPolicy();
      final text = await policy.run<String>(
        () async {
          attempts++;
          if (attempts == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration(seconds: 10),
            );
          }
          return 'ok';
        },
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(text, 'ok');
      expect(attempts, 2);
      expect(sleeps, [const Duration(seconds: 10)]);
    });

    test('default attempts exhaust at three and preserve the last error', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final errors = <AsrTransportException>[
        const AsrTransportException(
          AsrTransportFailure.http,
          'first',
          statusCode: 500,
        ),
        const AsrTransportException(
          AsrTransportFailure.http,
          'second',
          statusCode: 503,
        ),
        const AsrTransportException(
          AsrTransportFailure.http,
          'third',
          statusCode: 502,
          retryAfter: Duration(milliseconds: 3),
        ),
      ];
      await expectLater(
        AsrRetryPolicy().run<String>(() async {
          final error = errors[attempts];
          attempts++;
          throw error;
        }, sleep: (delay) async => sleeps.add(delay)),
        throwsA(
          isA<AsrTransportException>()
              .having((e) => e.message, 'message', 'third')
              .having((e) => e.statusCode, 'statusCode', 502)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                const Duration(milliseconds: 3),
              ),
        ),
      );
      expect(attempts, 3);
      expect(sleeps, [
        const Duration(milliseconds: 300),
        const Duration(milliseconds: 600),
      ]);
    });

    test('exponential delays are capped at maxDelay', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final policy = AsrRetryPolicy(
        maxAttempts: 4,
        baseDelay: const Duration(milliseconds: 100),
        maxDelay: const Duration(milliseconds: 250),
      );
      final text = await policy.run<String>(
        () async {
          attempts++;
          if (attempts <= 3) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 500',
              statusCode: 500,
            );
          }
          return 'ok';
        },
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(text, 'ok');
      expect(attempts, 4);
      expect(sleeps, [
        const Duration(milliseconds: 100),
        const Duration(milliseconds: 200),
        const Duration(milliseconds: 250),
      ]);
    });

    test('auth, 400, 403 and redirect responses are not retried', () async {
      final errors = <AsrTransportException>[
        const AsrTransportException(
          AsrTransportFailure.auth,
          'auth',
          statusCode: 401,
        ),
        const AsrTransportException(
          AsrTransportFailure.http,
          'bad request',
          statusCode: 400,
        ),
        const AsrTransportException(
          AsrTransportFailure.auth,
          'forbidden',
          statusCode: 403,
        ),
        const AsrTransportException(
          AsrTransportFailure.http,
          'redirect',
          statusCode: 302,
        ),
      ];
      for (final error in errors) {
        var attempts = 0;
        final sleeps = <Duration>[];
        await expectLater(
          AsrRetryPolicy().run<String>(() async {
            attempts++;
            throw error;
          }, sleep: (delay) async => sleeps.add(delay)),
          throwsA(same(error)),
        );
        expect(attempts, 1, reason: '${error.kind}/${error.statusCode}');
        expect(sleeps, isEmpty);
      }
    });

    test('network and timeout are retried; permanent network is not', () async {
      for (final error in const [
        AsrTransportException(AsrTransportFailure.network, 'connection reset'),
        AsrTransportException(AsrTransportFailure.timeout, 'timeout'),
      ]) {
        var attempts = 0;
        final text = await AsrRetryPolicy(
          baseDelay: const Duration(milliseconds: 1),
          maxDelay: const Duration(milliseconds: 2),
        ).run<String>(() async {
          attempts++;
          if (attempts == 1) throw error;
          return 'ok';
        }, sleep: (delay) async {});
        expect(text, 'ok');
        expect(attempts, 2, reason: '${error.kind} should be retried');
      }

      var permanentAttempts = 0;
      const permanent = AsrTransportException(
        AsrTransportFailure.network,
        'TLS handshake failed',
        permanent: true,
      );
      await expectLater(
        AsrRetryPolicy().run<String>(() async {
          permanentAttempts++;
          throw permanent;
        }, sleep: (delay) async {}),
        throwsA(same(permanent)),
      );
      expect(permanentAttempts, 1);
    });

    test('non-transport exceptions are rethrown without retry', () async {
      var attempts = 0;
      final sleeps = <Duration>[];
      final error = StateError('unexpected');
      await expectLater(
        AsrRetryPolicy().run<String>(() async {
          attempts++;
          throw error;
        }, sleep: (delay) async => sleeps.add(delay)),
        throwsA(same(error)),
      );
      expect(attempts, 1);
      expect(sleeps, isEmpty);
    });

    test('shouldStop before the first attempt cancels with zero calls', () async {
      var attempts = 0;
      await expectLater(
        AsrRetryPolicy().run<String>(
          () async {
            attempts++;
            return 'never';
          },
          shouldStop: () => true,
          sleep: (delay) async {},
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(attempts, 0);
    });

    test('shouldStop flipped during backoff prevents the next attempt', () async {
      var attempts = 0;
      var stopped = false;
      final sleeps = <Duration>[];
      await expectLater(
        AsrRetryPolicy().run<String>(
          () async {
            attempts++;
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 500',
              statusCode: 500,
            );
          },
          shouldStop: () => stopped,
          sleep: (delay) async {
            sleeps.add(delay);
            stopped = true;
          },
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(attempts, 1);
      expect(sleeps, [const Duration(milliseconds: 300)]);
    });

    test('custom isRetryable overrides the default classification', () async {
      var attempts = 0;
      final text = await AsrRetryPolicy(
        baseDelay: const Duration(milliseconds: 1),
      ).run<String>(
        () async {
          attempts++;
          if (attempts == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'bad request',
              statusCode: 400,
            );
          }
          return 'ok';
        },
        isRetryable: (_) => true,
        sleep: (delay) async {},
      );
      expect(text, 'ok');
      expect(attempts, 2);

      var blockedAttempts = 0;
      const serverError = AsrTransportException(
        AsrTransportFailure.http,
        'HTTP 500',
        statusCode: 500,
      );
      await expectLater(
        AsrRetryPolicy().run<String>(
          () async {
            blockedAttempts++;
            throw serverError;
          },
          isRetryable: (_) => false,
          sleep: (delay) async {},
        ),
        throwsA(same(serverError)),
      );
      expect(blockedAttempts, 1);
    });
  });
}
