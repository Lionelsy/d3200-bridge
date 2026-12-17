import 'package:anker_recorder/ui/recording_presentation.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('formatRecordedDuration', () {
    test('clamps zero and negative durations to 00:00', () {
      expect(formatRecordedDuration(Duration.zero), '00:00');
      expect(formatRecordedDuration(const Duration(seconds: -1)), '00:00');
      expect(formatRecordedDuration(const Duration(minutes: -5)), '00:00');
      expect(formatRecordedDuration(const Duration(microseconds: -1)), '00:00');
    });

    test('formats under an hour as zero-padded mm:ss', () {
      expect(formatRecordedDuration(const Duration(seconds: 1)), '00:01');
      expect(formatRecordedDuration(const Duration(seconds: 59)), '00:59');
      expect(formatRecordedDuration(const Duration(seconds: 60)), '01:00');
      expect(
        formatRecordedDuration(const Duration(minutes: 2, seconds: 5)),
        '02:05',
      );
      expect(
        formatRecordedDuration(const Duration(minutes: 59, seconds: 59)),
        '59:59',
      );
    });

    test('formats hours as h:mm:ss without padding the hour', () {
      expect(formatRecordedDuration(const Duration(hours: 1)), '1:00:00');
      expect(
        formatRecordedDuration(
          const Duration(hours: 1, minutes: 2, seconds: 3),
        ),
        '1:02:03',
      );
      expect(
        formatRecordedDuration(const Duration(hours: 10, seconds: 5)),
        '10:00:05',
      );
    });

    test('truncates sub-second remainders instead of rounding up', () {
      expect(
        formatRecordedDuration(
          const Duration(minutes: 1, seconds: 5, milliseconds: 999),
        ),
        '01:05',
      );
      expect(
        formatRecordedDuration(const Duration(milliseconds: 1499)),
        '00:01',
      );
    });

    test('matches the library duration formatter for non-negative values', () {
      const samples = [
        Duration.zero,
        Duration(seconds: 1),
        Duration(seconds: 59),
        Duration(seconds: 60),
        Duration(minutes: 2, seconds: 5),
        Duration(minutes: 59, seconds: 59),
        Duration(hours: 1),
        Duration(hours: 1, minutes: 2, seconds: 3),
        Duration(hours: 10, seconds: 5),
        Duration(minutes: 1, seconds: 5, milliseconds: 999),
      ];
      for (final sample in samples) {
        expect(
          formatRecordedDuration(sample),
          FilesBody.formatDuration(sample),
          reason: 'duration copy must stay aligned with the library rows',
        );
      }
    });
  });
}
