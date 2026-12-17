// Wi-Fi capability service for the batch export's device hotspot.
//
// The app never joins a network behind the user's back: [WifiNetworkService]
// only reports whether an automatic join is provably safe, joins the device
// hotspot on request, and afterwards restores the network the Mac was on. Every
// read is fail-closed — an unreadable current SSID means "do not join" and "do
// not restore", because guessing would strand the Mac on a network without
// internet access.
//
// The native half (`macos/Runner/Wifi/WifiNetworkChannel.swift`) shells out to
// `/usr/sbin/networksetup` through an injectable runner. Tests replace the whole
// platform layer with a fake, so no test starts a real association.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Outcome of one association attempt.
enum WifiJoinResult { joined, notCapable, permissionDenied, failed }

/// What the current SSID read can prove.
enum WifiSsidState { known, notAssociated, unknown }

/// Outcome of one restore attempt.
enum WifiRestoreResult {
  /// Switched back, or already on the recorded network.
  restored,

  /// No network is recorded (nothing to restore).
  noPreviousNetwork,

  /// The Mac is on a third network, or on none: it is left alone.
  notOnDeviceHotspot,

  /// The current SSID cannot be read, so no safe decision exists.
  ssidUnknown,

  /// The switch back was attempted and failed; the record stays retryable.
  failed,
}

/// One capability read.
@immutable
class WifiNetworkStatus {
  const WifiNetworkStatus({
    required this.supported,
    required this.poweredOn,
    required this.ssidState,
    this.ssid,
  });

  /// The conservative initial state: nothing is known, nothing is claimed.
  const WifiNetworkStatus.unknown()
    : supported = false,
      poweredOn = false,
      ssidState = WifiSsidState.unknown,
      ssid = null;

  final bool supported;
  final bool poweredOn;
  final WifiSsidState ssidState;

  /// Only set for [WifiSsidState.known]; a leftover SSID on any other state is
  /// dropped, so callers cannot mistake a stale name for a live association.
  final String? ssid;

  bool get hasKnownSsid =>
      ssidState == WifiSsidState.known && ssid != null && ssid!.isNotEmpty;

  /// Decodes one channel reply. A non-map payload is fully unknown; every
  /// malformed field degrades to a more conservative value instead of throwing.
  static WifiNetworkStatus fromChannel(Object? raw) {
    if (raw is! Map) return const WifiNetworkStatus.unknown();
    final supported = raw['supported'] == true;
    final poweredOn = raw['poweredOn'] == true;
    final rawSsid = raw['ssid'];
    final ssid = rawSsid is String ? rawSsid.trim() : null;
    final rawState = raw['ssidState'];
    WifiSsidState state;
    if (!raw.containsKey('ssidState')) {
      // No usable state: only a non-empty SSID may prove an association.
      state = (ssid != null && ssid.isNotEmpty)
          ? WifiSsidState.known
          : WifiSsidState.unknown;
    } else {
      switch (rawState) {
        case 'known':
          state = WifiSsidState.known;
        case 'notAssociated':
          state = WifiSsidState.notAssociated;
        case 'unknown':
          state = WifiSsidState.unknown;
        default:
          // Present but malformed: never let a leftover SSID prove one.
          state = WifiSsidState.unknown;
      }
    }
    if (state != WifiSsidState.known) {
      return WifiNetworkStatus(
        supported: supported,
        poweredOn: poweredOn,
        ssidState: state,
      );
    }
    if (ssid == null || ssid.isEmpty) {
      // "known" without a name cannot be proven.
      return WifiNetworkStatus(
        supported: supported,
        poweredOn: poweredOn,
        ssidState: WifiSsidState.unknown,
      );
    }
    return WifiNetworkStatus(
      supported: supported,
      poweredOn: poweredOn,
      ssidState: WifiSsidState.known,
      ssid: ssid,
    );
  }
}

/// The platform seam. Tests inject a fake; the production adapter is
/// [MethodChannelWifiNetworkPlatform]. None of these may throw into the
/// service: failures are mapped to the conservative value.
abstract class WifiNetworkPlatform {
  Future<WifiNetworkStatus> capability();

  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  });

  Future<bool> associateSaved({required String ssid});
}

/// `soundcore/wifi` adapter.
///
/// Wire contract (implemented by the macOS Runner):
/// - `capability` → `{supported: bool, poweredOn: bool, ssidState: String,
///   ssid?: String}`;
/// - `joinHidden` → `{ssid: String, password: String}` → one of `joined`,
///   `notCapable`, `permissionDenied`, `failed`;
/// - `associateSaved` → `{ssid: String}` → `bool`.
///
/// A missing handler is reported as "not capable" / unreadable / `false`; bad
/// arguments are a failed association, not a missing feature.
class MethodChannelWifiNetworkPlatform implements WifiNetworkPlatform {
  const MethodChannelWifiNetworkPlatform({MethodChannel? channel})
    : this._(channel);

  const MethodChannelWifiNetworkPlatform._(this._channel);

  static const String channelName = 'soundcore/wifi';
  static const String capabilityMethod = 'capability';
  static const String joinHiddenMethod = 'joinHidden';
  static const String associateSavedMethod = 'associateSaved';

  final MethodChannel? _channel;

  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  Future<WifiNetworkStatus> capability() async {
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        capabilityMethod,
      );
      return WifiNetworkStatus.fromChannel(reply);
    } on MissingPluginException {
      return const WifiNetworkStatus.unknown();
    } catch (error) {
      debugPrint('[Wifi] capability failed');
      return const WifiNetworkStatus.unknown();
    }
  }

  @override
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) async {
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        joinHiddenMethod,
        <String, Object?>{'ssid': ssid, 'password': password},
      );
      switch (reply) {
        case 'joined':
          return WifiJoinResult.joined;
        case 'notCapable':
          return WifiJoinResult.notCapable;
        case 'permissionDenied':
          return WifiJoinResult.permissionDenied;
        case 'failed':
          return WifiJoinResult.failed;
        default:
          return WifiJoinResult.failed;
      }
    } on MissingPluginException {
      return WifiJoinResult.notCapable;
    } catch (error) {
      return WifiJoinResult.failed;
    }
  }

  @override
  Future<bool> associateSaved({required String ssid}) async {
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        associateSavedMethod,
        <String, Object?>{'ssid': ssid},
      );
      return reply == true;
    } on MissingPluginException {
      return false;
    } catch (error) {
      return false;
    }
  }
}

/// Capability gate, join admission and the restore state machine.
///
/// Safety exception: while a platform join call is still in flight — including
/// after the Dart-side wait timed out and the association may still land — a
/// restore never clears the record. The first restore may therefore answer
/// `restored` (the Mac is still on the old network) while [previousSsid] stays
/// set; a later restore then switches back for the late landing. Clearing the
/// record earlier would leave nobody to undo that join. If the timed-out join
/// still lands as `joined` while the record belongs to that attempt, the
/// service itself restores the replaced network once through the same
/// serialized restore chain, so no caller has to issue a second restore.
class WifiNetworkService {
  WifiNetworkService({
    WifiNetworkPlatform? platform,
    Duration capabilityTimeout = const Duration(seconds: 20),
    Duration joinTimeout = const Duration(seconds: 25),
    Duration restoreTimeout = const Duration(seconds: 25),
  }) : this._(
         platform ?? const MethodChannelWifiNetworkPlatform(),
         capabilityTimeout,
         joinTimeout,
         restoreTimeout,
       );

  WifiNetworkService._(
    this._platform,
    this._capabilityTimeout,
    this._joinTimeout,
    this._restoreTimeout,
  );

  static WifiNetworkService? _instance;

  /// The one instance the controller's adapter uses. Never create a second one:
  /// the join record lives in the instance.
  static WifiNetworkService get instance =>
      _instance ??= WifiNetworkService();

  final WifiNetworkPlatform _platform;
  final Duration _capabilityTimeout;
  final Duration _joinTimeout;
  final Duration _restoreTimeout;

  /// "No record" and "the original state was not associated" are different
  /// facts and must stay distinguishable.
  bool _hasJoinRecord = false;

  /// The network to go back to; always non-null on a production record.
  String? _previousSsid;

  /// The SSID this attempt actually associated with (the device hotspot).
  String? _joinTargetSsid;

  /// True from the moment a platform join call is issued until that very
  /// future completes — a Dart-side timeout does not release it.
  bool _joinInFlight = false;

  /// True while one [joinHidden] call owns admission: from the moment it
  /// passes input validation until it returns early or hands over to
  /// [_joinInFlight] when the platform association is issued. This closes the
  /// capability-read window so two overlapping calls cannot both join.
  bool _joinAdmitted = false;

  Future<void> _restoreChain = Future<void>.value();

  /// The network the last join replaced, or `null` when nothing is recorded.
  String? get previousSsid => _previousSsid;

  /// Whether the device hotspot may be joined automatically right now.
  ///
  /// Always reads the platform again: the answer changes when the user toggles
  /// Wi-Fi or associates a network, and a cached "yes" could start an
  /// association from an unprovable state. Never throws.
  Future<bool> get canAutoJoin async {
    try {
      final status = await _platform.capability().timeout(_capabilityTimeout);
      return status.supported &&
          status.poweredOn &&
          status.ssidState != WifiSsidState.unknown;
    } catch (error) {
      return false;
    }
  }

  /// Joins the hidden device hotspot and records the network it replaced.
  ///
  /// Fail-closed admission: invalid credentials, a join already in flight, an
  /// adapter that is not capable, and an unreadable *or* unassociated current
  /// state all refuse without touching the platform. Refusing on
  /// `notAssociated` matters: without a network to restore, the export would
  /// silently leave the Mac on the hotspot with nothing to switch back to.
  ///
  /// A join wait that exceeds the join timeout returns `failed` without
  /// cancelling the platform association. If that association later lands as
  /// `joined` while the record still belongs to this attempt, the service
  /// restores the replaced network automatically, once.
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) async {
    if (!_isValidSsid(ssid) || !_isValidPassword(password)) {
      _logJoin(WifiJoinResult.failed);
      return WifiJoinResult.failed;
    }
    if (_joinAdmitted || _joinInFlight) {
      _logJoin(WifiJoinResult.failed);
      return WifiJoinResult.failed;
    }

    _joinAdmitted = true;
    try {
      final WifiNetworkStatus status;
      try {
        status = await _platform.capability().timeout(_capabilityTimeout);
      } on MissingPluginException {
        _logJoin(WifiJoinResult.notCapable);
        return WifiJoinResult.notCapable;
      } catch (error) {
        _logJoin(WifiJoinResult.failed);
        return WifiJoinResult.failed;
      }

      if (!status.supported || !status.poweredOn) {
        _logJoin(WifiJoinResult.notCapable);
        return WifiJoinResult.notCapable;
      }
      if (status.ssidState != WifiSsidState.known) {
        // `unknown`: nothing is provable. `notAssociated`: nothing to go back to.
        _logJoin(WifiJoinResult.failed);
        return WifiJoinResult.failed;
      }
      final current = status.ssid;
      if (current == null || current.isEmpty) {
        _logJoin(WifiJoinResult.failed);
        return WifiJoinResult.failed;
      }
      if (current == ssid) {
        // Already there: no association and no record change.
        _logJoin(WifiJoinResult.joined);
        return WifiJoinResult.joined;
      }

      // The record is written before the platform call: a synchronous failure
      // leaves the replaced network recorded, which is exactly what a later
      // restore needs.
      _hasJoinRecord = true;
      _previousSsid = current;
      _joinTargetSsid = ssid;

      final Future<WifiJoinResult> wire;
      try {
        wire = _platform.joinHidden(ssid: ssid, password: password);
      } catch (error) {
        _logJoin(WifiJoinResult.failed);
        return WifiJoinResult.failed;
      }

      // Registered before the await, and on the unwrapped future: a timeout
      // only ends this wait, the platform call keeps flying and the restore
      // guard must stay armed until it really completes. When a timed-out wire
      // later lands as `joined` and the record still belongs to this attempt,
      // it restores the replaced network once through the serialized restore
      // chain. `_joinInFlight` is reset by `whenComplete` before that callback
      // runs, so the automatic restore is not held back by the guard.
      var timedOut = false;
      _joinInFlight = true;
      wire
          .whenComplete(() => _joinInFlight = false)
          .then<void>(
            (outcome) {
              if (!timedOut ||
                  outcome != WifiJoinResult.joined ||
                  !_hasJoinRecord ||
                  _joinTargetSsid != ssid ||
                  _previousSsid == null) {
                return;
              }
              unawaited(restorePrevious());
            },
            onError: (Object _) {},
          )
          .ignore();
      _joinAdmitted = false;

      WifiJoinResult result;
      try {
        result = await wire.timeout(
          _joinTimeout,
          onTimeout: () {
            timedOut = true;
            return WifiJoinResult.failed;
          },
        );
      } catch (error) {
        result = WifiJoinResult.failed;
      }
      _logJoin(result);
      return result;
    } finally {
      // Covers every early return before the platform call; once the join is
      // issued, `_joinInFlight` owns the guard instead.
      _joinAdmitted = false;
    }
  }

  /// Switches the Mac back to the network a join replaced.
  ///
  /// Serialized: two restores may overlap (teardown plus a late callback), and
  /// each one re-reads the current network when its turn comes instead of
  /// reusing a queued snapshot. Never throws.
  Future<WifiRestoreResult> restorePrevious() {
    final next = _restoreChain.then((_) => _doRestore());
    _restoreChain = next.then<void>((_) {}, onError: (Object _) {});
    return next.then((result) {
      // Only the outcome: the SSID and the password never reach a log line.
      debugPrint('[Wifi] restore: ${result.name}');
      return result;
    });
  }

  Future<WifiRestoreResult> _doRestore() async {
    try {
      if (!_hasJoinRecord) return WifiRestoreResult.noPreviousNetwork;

      final WifiNetworkStatus status;
      try {
        status = await _platform.capability().timeout(_capabilityTimeout);
      } catch (error) {
        // Unreadable: keep the record so a later attempt can still switch back.
        return WifiRestoreResult.ssidUnknown;
      }
      if (!status.supported) return WifiRestoreResult.ssidUnknown;

      final previous = _previousSsid;
      if (!status.poweredOn) {
        // Wi-Fi is off: nothing can still be using the hotspot.
        return _finish(
          previous == null
              ? WifiRestoreResult.noPreviousNetwork
              : WifiRestoreResult.notOnDeviceHotspot,
        );
      }
      switch (status.ssidState) {
        case WifiSsidState.unknown:
          return WifiRestoreResult.ssidUnknown;
        case WifiSsidState.notAssociated:
          // Nothing is associated, so nothing is using the hotspot.
          if (previous == null) {
            return _finish(WifiRestoreResult.noPreviousNetwork);
          }
          return _finish(WifiRestoreResult.notOnDeviceHotspot);
        case WifiSsidState.known:
          final current = status.ssid;
          if (current == null || current.isEmpty) {
            return WifiRestoreResult.ssidUnknown;
          }
          if (previous == null) {
            // Defensive: a record without a network cannot be restored.
            return _finish(WifiRestoreResult.noPreviousNetwork);
          }
          if (current == previous) return _finish(WifiRestoreResult.restored);
          if (current == _joinTargetSsid) {
            var ok = false;
            try {
              ok = await _platform
                  .associateSaved(ssid: previous)
                  .timeout(_restoreTimeout);
            } catch (error) {
              ok = false;
            }
            if (!ok) {
              // Retryable: the record stays for the next attempt.
              return WifiRestoreResult.failed;
            }
            return _finish(WifiRestoreResult.restored);
          }
          // A third network: the user moved on, so nothing is taken over.
          return _finish(WifiRestoreResult.notOnDeviceHotspot);
      }
    } catch (error) {
      return WifiRestoreResult.ssidUnknown;
    }
  }

  /// Clears the record unless a join can still land.
  WifiRestoreResult _finish(WifiRestoreResult result) {
    if (!_joinInFlight) _clearRecord();
    return result;
  }

  void _clearRecord() {
    _hasJoinRecord = false;
    _previousSsid = null;
    _joinTargetSsid = null;
  }

  void _logJoin(WifiJoinResult result) {
    // Only the outcome: the SSID and the password never reach a log line.
    debugPrint('[Wifi] join: ${result.name}');
  }

  /// 1...32 UTF-8 bytes, no control characters. The byte bound is what the
  /// driver and `networksetup` accept; the character count is meaningless for
  /// non-ASCII names.
  static bool _isValidSsid(String ssid) {
    if (ssid.isEmpty) return false;
    if (_hasControlCharacters(ssid)) return false;
    final length = utf8.encode(ssid).length;
    return length >= 1 && length <= 32;
  }

  /// 0...63 UTF-8 bytes (an empty password means an open hotspot), no control
  /// characters.
  static bool _isValidPassword(String password) {
    if (_hasControlCharacters(password)) return false;
    return utf8.encode(password).length <= 63;
  }

  static bool _hasControlCharacters(String value) => value.runes.any(
    (rune) => rune < 0x20 || rune == 0x7F,
  );
}
