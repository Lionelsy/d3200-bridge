import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

const _zh = Locale('zh');
const _en = Locale('en');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zhL10n = lookupAppLocalizations(_zh);
  final enL10n = lookupAppLocalizations(_en);

  setUp(() => AppL10n.apply(_zh));
  tearDown(() => AppL10n.apply(_zh));

  group('LoginItemReason', () {
    test('parses exactly the five ASCII raw values', () {
      const codes = <String>[
        'requiresApproval',
        'notInApplications',
        'invalidSignature',
        'operationFailed',
        'unavailable',
      ];
      expect(LoginItemReason.values.map((value) => value.name).toList(), codes);
      for (final code in codes) {
        expect(
          LoginItemReason.parse(code),
          LoginItemReason.values.byName(code),
        );
      }
      for (final invalid in <Object?>[
        null,
        0,
        42,
        '',
        'RequiresApproval',
        'REQUIRESAPPROVAL',
        'requires_approval',
        // The macOS 12 reason code was removed with the macOS 14 baseline.
        'macos12',
        'unknown',
        true,
      ]) {
        expect(
          LoginItemReason.parse(invalid),
          isNull,
          reason: 'raw=$invalid must not map to a reason',
        );
      }
    });

    test('Dart enum names match the Swift ASCII raw values', () {
      final source = File('macos/Runner/LoginItemService.swift')
          .readAsStringSync();
      final start = source.indexOf('enum LoginItemReason: String, Equatable {');
      expect(start, greaterThanOrEqualTo(0));
      final end = source.indexOf('\n}', start);
      expect(end, greaterThan(start));
      final swiftCases = RegExp(r'^\s*case (\w+)\s*$', multiLine: true)
          .allMatches(source.substring(start, end))
          .map((match) => match.group(1)!)
          .toList();
      expect(
        swiftCases,
        LoginItemReason.values.map((value) => value.name).toList(),
        reason: 'the wire reason codes must stay byte-identical',
      );
      expect(
        swiftCases,
        isNot(contains('macos12')),
        reason: 'the macOS 12 baseline reason is gone from both sides',
      );
    });
  });

  group('LoginItemState.localizedDetail', () {
    const operationErrorMessage = '系统错误';
    const operationErrorCode = 'SMErrorDomain 3';
    const operationErrorZh = '$operationErrorMessage（$operationErrorCode）';
    const operationErrorEn = '$operationErrorMessage ($operationErrorCode)';

    test('every reason switches between Chinese and English copy', () {
      final cases = <(LoginItemReason, String, String)>[
        (
          LoginItemReason.requiresApproval,
          '已注册，等待系统允许。请在「系统设置 → 通用 → 登录项」中允许本 App。',
          'Registered. Allow this app in System Settings → General → Login Items.',
        ),
        (
          LoginItemReason.notInApplications,
          '请先把 App 移到「应用程序」文件夹，再开启登录时自动启动。',
          'Move the app to the Applications folder before turning on Launch at login.',
        ),
        (
          LoginItemReason.invalidSignature,
          '当前构建为 ad-hoc 签名，系统拒绝注册登录项。'
              '请在「系统设置 → 通用 → 登录项」中手动添加本 App。',
          'This build is ad-hoc signed, so the system refused to register the '
              'login item. Add this app manually in System Settings → General → '
              'Login Items.',
        ),
        (
          LoginItemReason.operationFailed,
          '登录项操作失败：$operationErrorZh',
          'Login item operation failed: $operationErrorEn',
        ),
        (
          LoginItemReason.unavailable,
          '当前环境不支持自动设置登录项。',
          'Automatic login item setup is not available in this environment.',
        ),
      ];
      expect(
        cases.map((entry) => entry.$1).toSet(),
        LoginItemReason.values.toSet(),
        reason: 'every remaining reason code must have a localized case',
      );
      for (final (reason, zh, en) in cases) {
        final state = LoginItemState(
          status: LoginItemStatus.unsupported,
          detail: 'legacy detail $reason',
          reason: reason,
          errorText: reason == LoginItemReason.operationFailed
              ? operationErrorMessage
              : null,
          errorCode: reason == LoginItemReason.operationFailed
              ? operationErrorCode
              : null,
        );
        expect(
          state.localizedDetail(zhL10n),
          zh,
          reason: 'zh localizedDetail for $reason',
        );
        expect(
          state.localizedDetail(enL10n),
          en,
          reason: 'en localizedDetail for $reason',
        );
        if (reason == LoginItemReason.operationFailed) {
          expect(state.localizedDetail(zhL10n), contains('（SMErrorDomain 3）'));
          expect(
            state.localizedDetail(enL10n),
            isNot(contains('（')),
            reason: 'en must format the error code with ASCII parentheses',
          );
          expect(state.localizedDetail(enL10n), contains(' (SMErrorDomain 3)'));
        }
        // The immutable state can render either language from the same
        // instance; the legacy detail is ignored when a reason is present.
        expect(state.localizedDetail(zhL10n), isNot(contains('legacy detail')));
        expect(state.localizedDetail(enL10n), isNot(contains('legacy detail')));
        expect(
          state.localizedDetail(zhL10n),
          isNot(state.localizedDetail(enL10n)),
        );
      }
    });

    test(
      'login item ARB copy is in zh/en parity and English is ASCII clean',
      () {
        Map<String, dynamic> readArb(String path) =>
            jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
        final zhRaw = readArb('lib/l10n/app_zh.arb');
        final enRaw = readArb('lib/l10n/app_en.arb');
        final zhKeys = zhRaw.keys
            .where((key) => key.startsWith('loginItem'))
            .toSet();
        final enKeys = enRaw.keys
            .where((key) => key.startsWith('loginItem'))
            .toSet();
        expect(zhKeys, enKeys, reason: 'zh/en loginItem keys must match');
        expect(zhKeys, isNot(contains('loginItemMacos12')));
        expect(enKeys, isNot(contains('loginItemMacos12')));
        expect(
          zhKeys,
          containsAll(<String>[
            'loginItemRequiresApproval',
            'loginItemNotInApplications',
            'loginItemInvalidSignature',
            'loginItemOperationFailed',
            'loginItemUnavailable',
          ]),
        );

        final cjk = RegExp(
          r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff'
          r'\u3000-\u303f\uff00-\uffef]',
        );
        for (final key in enKeys) {
          final value = enRaw[key] as String;
          expect(value, isNotEmpty, reason: 'en:$key');
          expect(
            cjk.hasMatch(value),
            isFalse,
            reason: 'en:$key contains CJK or full-width punctuation',
          );
          expect(
            value.contains("'"),
            isFalse,
            reason: 'en:$key must use curly quotes, not a straight apostrophe',
          );
        }
      },
    );

    test(
      'operationFailed without errorText falls back to the legacy detail',
      () {
        for (final errorText in const <String?>[null, '', '   ']) {
          final state = LoginItemState(
            status: LoginItemStatus.error,
            detail: '登录项操作失败：旧详情',
            reason: LoginItemReason.operationFailed,
            errorText: errorText,
          );
          expect(
            state.localizedDetail(enL10n),
            '登录项操作失败：旧详情',
            reason: 'errorText=$errorText must not be wrapped twice',
          );
          expect(state.localizedDetail(zhL10n), '登录项操作失败：旧详情');
        }
      },
    );

    test('a state without a reason returns the legacy detail unchanged', () {
      const legacy = '请在系统设置中允许本 App。';
      for (final status in LoginItemStatus.values) {
        const state = LoginItemState(
          status: LoginItemStatus.unsupported,
          detail: legacy,
        );
        final typed = LoginItemState(status: status, detail: legacy);
        expect(typed.reason, isNull);
        expect(typed.errorText, isNull);
        expect(typed.localizedDetail(zhL10n), legacy);
        expect(
          typed.localizedDetail(enL10n),
          legacy,
          reason: 'no reason code means the native side is the only source',
        );
        expect(state.localizedDetail(enL10n), legacy);
      }
      const noDetail = LoginItemState(status: LoginItemStatus.enabled);
      expect(noDetail.reason, isNull);
      expect(noDetail.errorText, isNull);
      expect(noDetail.localizedDetail(zhL10n), isNull);
      expect(noDetail.localizedDetail(enL10n), isNull);
    });
  });

  group('MethodChannelLoginItemService', () {
    const channel = MethodChannel(MethodChannelLoginItemService.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const service = MethodChannelLoginItemService(channel: channel);

    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    test(
      'decodes reason, errorText and errorCode and localizes brackets',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, MethodChannelLoginItemService.statusMethod);
          return <String, Object?>{
            'status': 'error',
            'detail': '登录项操作失败：系统错误（SMErrorDomain 3）',
            'reason': 'operationFailed',
            'errorText': '  系统错误  ',
            'errorCode': '  SMErrorDomain 3  ',
          };
        });

        final state = await service.readStatus();

        expect(state.status, LoginItemStatus.error);
        expect(state.reason, LoginItemReason.operationFailed);
        expect(state.errorText, '系统错误');
        expect(state.errorCode, 'SMErrorDomain 3');
        expect(state.detail, '登录项操作失败：系统错误（SMErrorDomain 3）');
        expect(state.localizedDetail(zhL10n), '登录项操作失败：系统错误（SMErrorDomain 3）');
        expect(
          state.localizedDetail(enL10n),
          'Login item operation failed: 系统错误 (SMErrorDomain 3)',
        );
        expect(state.localizedDetail(enL10n), isNot(contains('（')));
      },
    );

    test(
      'legacy errorText without errorCode stays verbatim in both locales',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          return <String, Object?>{
            'status': 'error',
            'detail': '登录项操作失败：旧详情',
            'reason': 'operationFailed',
            'errorText': '  SMErrorDomain 3  ',
          };
        });

        final state = await service.readStatus();

        expect(state.errorText, 'SMErrorDomain 3');
        expect(state.errorCode, isNull);
        expect(state.localizedDetail(zhL10n), '登录项操作失败：SMErrorDomain 3');
        expect(
          state.localizedDetail(enL10n),
          'Login item operation failed: SMErrorDomain 3',
        );
      },
    );

    test(
      'decodes every reason code and renders it through localizedDetail',
      () async {
        final cases = <(String, LoginItemStatus, String, String)>[
          (
            'requiresApproval',
            LoginItemStatus.requiresApproval,
            zhL10n.loginItemRequiresApproval,
            enL10n.loginItemRequiresApproval,
          ),
          (
            'notInApplications',
            LoginItemStatus.unsupported,
            zhL10n.loginItemNotInApplications,
            enL10n.loginItemNotInApplications,
          ),
          (
            'invalidSignature',
            LoginItemStatus.error,
            zhL10n.loginItemInvalidSignature,
            enL10n.loginItemInvalidSignature,
          ),
          (
            'unavailable',
            LoginItemStatus.unsupported,
            zhL10n.loginItemUnavailable,
            enL10n.loginItemUnavailable,
          ),
        ];
        for (final (raw, status, zh, en) in cases) {
          messenger.setMockMethodCallHandler(channel, (call) async {
            return <String, Object?>{
              'status': status.name,
              'detail': 'legacy detail',
              'reason': raw,
            };
          });

          final state = await service.readStatus();

          expect(state.status, status, reason: 'raw=$raw');
          expect(state.reason, LoginItemReason.values.byName(raw));
          expect(state.localizedDetail(zhL10n), zh, reason: 'zh $raw');
          expect(state.localizedDetail(enL10n), en, reason: 'en $raw');
        }
      },
    );

    test(
      'unknown, mistyped or missing reason keeps the legacy detail',
      () async {
        for (final raw in <Object?>[
          'bogus',
          'macos12',
          'RequiresApproval',
          42,
          true,
          null,
        ]) {
          messenger.setMockMethodCallHandler(channel, (call) async {
            return <String, Object?>{
              'status': 'unsupported',
              'detail': '  legacy detail  ',
              'reason': ?raw,
            };
          });

          final state = await service.readStatus();

          expect(state.reason, isNull, reason: 'raw=$raw');
          expect(state.detail, 'legacy detail');
          expect(state.localizedDetail(zhL10n), 'legacy detail');
          expect(state.localizedDetail(enL10n), 'legacy detail');
        }
      },
    );

    test('a bare status string carries no detail or reason', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        return 'requiresApproval';
      });

      final state = await service.readStatus();

      expect(state.status, LoginItemStatus.requiresApproval);
      expect(state.reason, isNull);
      expect(state.detail, isNull);
      expect(state.errorText, isNull);
      expect(state.localizedDetail(zhL10n), isNull);
      expect(state.localizedDetail(enL10n), isNull);
    });

    test(
      'blank errorText is dropped and does not wrap the legacy detail',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          return <String, Object?>{
            'status': 'error',
            'detail': '登录项操作失败：旧详情',
            'reason': 'operationFailed',
            'errorText': '   ',
          };
        });

        final state = await service.readStatus();

        expect(state.reason, LoginItemReason.operationFailed);
        expect(state.errorText, isNull);
        expect(state.localizedDetail(enL10n), '登录项操作失败：旧详情');
      },
    );

    test(
      'a missing native handler detail follows the active app language',
      () async {
        messenger.setMockMethodCallHandler(channel, null);

        AppL10n.apply(_zh);
        final zhState = await service.readStatus();
        expect(zhState.status, LoginItemStatus.unsupported);
        expect(zhState.reason, isNull);
        expect(zhState.detail, '当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。');
        expect(
          await service.setEnabled(true).then((state) => state.detail),
          '当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。',
        );

        AppL10n.apply(_en);
        final enState = await service.readStatus();
        expect(
          enState.detail,
          'This build does not provide login item control. Add this app '
          'manually in System Settings → General → Login Items.',
        );
        expect(
          await service.setEnabled(true).then((state) => state.detail),
          'This build does not provide login item control. Add this app '
          'manually in System Settings → General → Login Items.',
        );
        // The earlier state keeps its captured language.
        expect(zhState.detail, contains('系统设置'));
      },
    );

    test(
      'a null or unreadable status map yields the localized unavailable detail',
      () async {
        for (final result in <Object?>[null, <String, Object?>{}]) {
          messenger.setMockMethodCallHandler(channel, (call) async => result);

          AppL10n.apply(_zh);
          final zhState = await service.readStatus();
          expect(zhState.status, LoginItemStatus.error);
          expect(zhState.detail, '登录项状态不可用。');

          AppL10n.apply(_en);
          final enState = await service.readStatus();
          expect(enState.status, LoginItemStatus.error);
          expect(enState.detail, 'Login item status is unavailable.');
        }
      },
    );

    test(
      'a platform error is localized for readStatus and setEnabled',
      () async {
        Future<void> expectError(
          PlatformException error, {
          required String zh,
          required String en,
        }) async {
          messenger.setMockMethodCallHandler(
            channel,
            (call) async => throw error,
          );

          AppL10n.apply(_zh);
          final zhState = await service.readStatus();
          expect(zhState.status, LoginItemStatus.error);
          expect(zhState.reason, isNull);
          expect(zhState.detail, zh);

          AppL10n.apply(_en);
          final enState = await service.readStatus();
          expect(enState.status, LoginItemStatus.error);
          expect(enState.detail, en);
        }

        await expectError(
          PlatformException(
            code: 'kSMErrorInvalidSignature',
            message: '  signature invalid  ',
          ),
          zh: 'signature invalid（kSMErrorInvalidSignature）',
          en: 'signature invalid (kSMErrorInvalidSignature)',
        );
        await expectError(
          PlatformException(code: 'kSMErrorOnly', message: 'only message'),
          zh: 'only message（kSMErrorOnly）',
          en: 'only message (kSMErrorOnly)',
        );
        await expectError(
          PlatformException(code: 'onlyCode'),
          zh: '登录项操作失败（onlyCode）',
          en: 'Login item operation failed (onlyCode)',
        );
        await expectError(
          PlatformException(code: ''),
          zh: '登录项操作失败',
          en: 'Login item operation failed',
        );

        messenger.setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'E', message: 'boom');
        });
        AppL10n.apply(_en);
        final setState = await service.setEnabled(true);
        expect(setState.status, LoginItemStatus.error);
        expect(setState.detail, 'boom (E)');
        AppL10n.apply(_zh);
        final setStateZh = await service.setEnabled(false);
        expect(setStateZh.detail, 'boom（E）');
      },
    );
  });
}
