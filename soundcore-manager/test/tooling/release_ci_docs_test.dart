// Regression tests for the release CI documentation contract.
//
// The release workflow gates on a successful macOS CI run for the frozen
// source SHA, and the verification guide documents the macOS app compile CI
// job together with the driver-script checks of the verification script. Both
// guides must also state that the new job and gate have not run on GitHub
// runners.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _releasingDocPath = '../docs/RELEASING.md';
const String _verificationDocPath = '../docs/contributing/verification.md';

// The sentence saying the new CI job and gate have not run on GitHub runners,
// written with Unicode escapes so this source file stays ASCII.
const String _notRunOnRunners =
    '\u5c1a\u672a\u5728 GitHub runner \u4e0a\u5b9e\u9645\u8fd0\u884c';

String _readDoc(String path) => File(path).readAsStringSync();

void main() {
  test('docs/RELEASING.md documents the ci-gate release job', () {
    expect(
      _readDoc(_releasingDocPath),
      contains('ci-gate'),
      reason:
          'docs/RELEASING.md must document the ci-gate job that verifies '
          'macOS CI on the frozen commit',
    );
  });

  test('docs/RELEASING.md references the verify-ci-runs.sh gate script', () {
    expect(
      _readDoc(_releasingDocPath),
      contains('verify-ci-runs.sh'),
      reason:
          'docs/RELEASING.md must reference the verify-ci-runs.sh gate script '
          'run by the ci-gate job',
    );
  });

  test('docs/RELEASING.md names the macOS app compile CI job', () {
    expect(
      _readDoc(_releasingDocPath),
      contains('macOS app compile'),
      reason: 'docs/RELEASING.md must name the macOS app compile CI job',
    );
  });

  test('docs/RELEASING.md shows how to dispatch macOS CI with '
      'gh workflow run ci.yml', () {
    expect(
      _readDoc(_releasingDocPath),
      contains('gh workflow run ci.yml'),
      reason:
          'docs/RELEASING.md must show how to dispatch the macOS CI workflow '
          'on the frozen commit',
    );
  });

  test('docs/RELEASING.md states the new CI job and gate have not run on '
      'GitHub runners', () {
    expect(
      _readDoc(_releasingDocPath),
      contains(_notRunOnRunners),
      reason:
          'docs/RELEASING.md must state that the new CI job and gate have not '
          'run on GitHub runners',
    );
  });

  test('docs/contributing/verification.md documents the ci-gate release job', () {
    expect(
      _readDoc(_verificationDocPath),
      contains('ci-gate'),
      reason:
          'docs/contributing/verification.md must document the ci-gate job of '
          'the release workflow',
    );
  });

  test('docs/contributing/verification.md references the verify-ci-runs.sh '
      'gate script', () {
    expect(
      _readDoc(_verificationDocPath),
      contains('verify-ci-runs.sh'),
      reason:
          'docs/contributing/verification.md must reference the '
          'verify-ci-runs.sh gate script',
    );
  });

  test(
    'docs/contributing/verification.md names the macOS app compile CI job',
    () {
      expect(
        _readDoc(_verificationDocPath),
        contains('macOS app compile'),
        reason:
            'docs/contributing/verification.md must name the macOS app compile '
            'CI job',
      );
    },
  );

  test('docs/contributing/verification.md documents the --driver-scripts '
      'verification mode', () {
    expect(
      _readDoc(_verificationDocPath),
      contains('--driver-scripts'),
      reason:
          'docs/contributing/verification.md must document the '
          '--driver-scripts mode of packaging/verify.sh',
    );
  });

  test('docs/contributing/verification.md lists driver-scripts/preinstall', () {
    expect(
      _readDoc(_verificationDocPath),
      contains('driver-scripts/preinstall'),
      reason:
          'docs/contributing/verification.md must list '
          'driver-scripts/preinstall',
    );
  });

  test(
    'docs/contributing/verification.md lists driver-scripts/postinstall',
    () {
      expect(
        _readDoc(_verificationDocPath),
        contains('driver-scripts/postinstall'),
        reason:
            'docs/contributing/verification.md must list '
            'driver-scripts/postinstall',
      );
    },
  );

  test('docs/contributing/verification.md states the new CI job and gate have '
      'not run on GitHub runners', () {
    expect(
      _readDoc(_verificationDocPath),
      contains(_notRunOnRunners),
      reason:
          'docs/contributing/verification.md must state that the new CI job '
          'and gate have not run on GitHub runners',
    );
  });
}
