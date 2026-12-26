// Wi-Fi capability service for the batch export's device hotspot.
//
// The app never joins a network behind the user's back: [WifiNetworkService]
// only reports whether an automatic join is provably safe, joins the device
// hotspot on request, leaves the hotspot after the export, and restores the
// network the Mac was on. Every read is fail-closed — an unreadable current
// state means "do not join" and "do not restore", because guessing would strand
// the Mac on a network without internet access.
//
// The native half (`macos/Runner/Wifi/WifiNetworkChannel.swift`) uses CoreWLAN
// with a `/usr/sbin/networksetup` fallback. Tests replace the whole platform
// layer with a fake, so no test starts a real association or disassociation.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'wifi_hotspot_session.dart';

export 'wifi_hotspot_session.dart';

/// Outcome of one association attempt.
enum WifiJoinResult {
  joined,
  notCapable,
  wifiOff,
  permissionDenied,
  adminRequired,
  notFound,
  failed,
}

/// What the current SSID read can prove.
enum WifiSsidState { known, unnamed, notAssociated, unknown }

/// Outcome of one restore attempt (procedure R).
enum WifiRestoreResult {
  /// Switched back, or already on the recorded network.
  restored,

  /// The Mac is cleanly disconnected (S3 / no original association).
  left,

  /// No network is recorded (nothing to restore).
  noPreviousNetwork,

  /// The Mac is on a third network, or on none: it is left alone.
  notOnDeviceHotspot,

  /// The current SSID cannot be read, so no safe decision exists.
  ssidUnknown,

  /// The switch back was attempted and failed; the record stays retryable.
  failed,
}

/// Outcome of the leave procedure L (disconnect the device hotspot).
enum WifiLeaveResult {
  /// Disconnected from the device hotspot (or it was already gone).
  left,

  /// The Mac is still associated with the hotspot after all retries.
  stillOnHotspot,

  /// The platform cannot disassociate.
  notCapable,

  /// The disconnect could not be confirmed.
  failed,
}

/// Native `disassociate` reply. `stillAssociated` is the post-call readback.
@immutable
class WifiDisassociateResult {
  const WifiDisassociateResult({
    required this.ok,
    required this.stillAssociated,
  });

  static const WifiDisassociateResult failed = WifiDisassociateResult(
    ok: false,
    stillAssociated: true,
  );

  final bool ok;
  final bool stillAssociated;

  static WifiDisassociateResult fromChannel(Object? raw) {
    if (raw is! Map) return failed;
    final ok = raw['ok'] == true;
    final still = raw['stillAssociated'];
    // A missing or malformed readback is treated as still associated so the
    // caller keeps retrying instead of trusting an unproven disconnect.
    final stillAssociated = still is bool ? still : true;
    return WifiDisassociateResult(ok: ok, stillAssociated: stillAssociated);
  }
}

/// One capability read (v2 wire contract).
@immutable
class WifiNetworkStatus {
  const WifiNetworkStatus({
    required this.supported,
    required this.poweredOn,
    required this.ssidState,
    this.ssid,
    bool? associated,
    bool? canDisassociate,
    this.interfaceName,
    this.adminRequiredForAssociation = false,
    this.backend = 'none',
  }) : associated =
           associated ??
           (ssidState == WifiSsidState.known ||
               ssidState == WifiSsidState.unnamed),
       canDisassociate = canDisassociate ?? supported;

  /// The conservative initial state: nothing is known, nothing is claimed.
  const WifiNetworkStatus.unknown()
    : supported = false,
      poweredOn = false,
      ssidState = WifiSsidState.unknown,
      ssid = null,
      associated = false,
      canDisassociate = false,
      interfaceName = null,
      adminRequiredForAssociation = false,
      backend = 'none';

  final bool supported;
  final bool poweredOn;
  final WifiSsidState ssidState;

  /// Only set for [WifiSsidState.known]; a leftover SSID on any other state is
  /// dropped, so callers cannot mistake a stale name for a live association.
  final String? ssid;

  /// CoreWLAN association state, independent of whether the SSID is readable.
  final bool associated;

  /// Whether the native layer can issue `disassociate()`.
  final bool canDisassociate;

  final String? interfaceName;
  final bool adminRequiredForAssociation;

  /// `corewlan`, `networksetup` or `none`.
  final String backend;

  bool get hasKnownSsid =>
      ssidState == WifiSsidState.known && ssid != null && ssid!.isNotEmpty;

  /// Decodes one channel reply. A non-map payload is fully unknown; every
  /// malformed field degrades to a more conservative value instead of throwing.
  static WifiNetworkStatus fromChannel(Object? raw) {
    if (raw is! Map) return const WifiNetworkStatus.unknown();
    final supported = raw['supported'] == true;
    final poweredOn = raw['poweredOn'] == true;
    final rawAdmin = raw['adminRequiredForAssociation'];
    final adminRequired = rawAdmin == true;
    final rawBackend = raw['backend'];
    final backend = rawBackend == 'corewlan' || rawBackend == 'networksetup'
        ? rawBackend as String
        : 'none';
    final rawInterface = raw['interfaceName'];
    final interfaceName = rawInterface is String && rawInterface.trim().isNotEmpty
        ? rawInterface.trim()
        : null;
    final rawSsid = raw['ssid'];
    final ssid = rawSsid is String ? rawSsid.trim() : null;

    final hasExplicitAssociated = raw.containsKey('associated');
    final bool? explicitAssociated = raw['associated'] is bool
        ? raw['associated'] as bool
        : null;
    final hasExplicitCanDisassociate = raw.containsKey('canDisassociate');
    final bool? explicitCanDisassociate = raw['canDisassociate'] is bool
        ? raw['canDisassociate'] as bool
        : null;

    // Missing v2 fields default conservatively: no disassociation claim and no
    // association claim unless the state itself proves one.
    final canDisassociate = hasExplicitCanDisassociate
        ? (explicitCanDisassociate ?? false)
        : false;

    final rawState = raw['ssidState'];
    WifiSsidState state;
    if (!raw.containsKey('ssidState')) {
      // Legacy payload: only a non-empty SSID may prove an association.
      state = (ssid != null && ssid.isNotEmpty)
          ? WifiSsidState.known
          : WifiSsidState.unknown;
    } else {
      switch (rawState) {
        case 'known':
          state = WifiSsidState.known;
        case 'unnamed':
          state = WifiSsidState.unnamed;
        case 'notAssociated':
          state = WifiSsidState.notAssociated;
        case 'unknown':
          state = WifiSsidState.unknown;
        default:
          // Present but malformed: never let a leftover SSID prove one.
          state = WifiSsidState.unknown;
      }
    }

    bool? associatedFor(WifiSsidState candidate) {
      if (hasExplicitAssociated) {
        if (explicitAssociated == null) return false;
        return explicitAssociated;
      }
      return switch (candidate) {
        WifiSsidState.known || WifiSsidState.unnamed => true,
        WifiSsidState.notAssociated || WifiSsidState.unknown => false,
      };
    }

    if (state == WifiSsidState.unknown) {
      return WifiNetworkStatus(
        supported: supported,
        poweredOn: poweredOn,
        ssidState: WifiSsidState.unknown,
        associated: false,
        canDisassociate: canDisassociate,
        interfaceName: interfaceName,
        adminRequiredForAssociation: adminRequired,
        backend: backend,
      );
    }

    final associated = associatedFor(state)!;
    if (state == WifiSsidState.known) {
      if (ssid == null || ssid.isEmpty || !associated) {
        // "known" without a name or without association cannot be proven.
        return WifiNetworkStatus(
          supported: supported,
          poweredOn: poweredOn,
          ssidState: WifiSsidState.unknown,
          associated: false,
          canDisassociate: canDisassociate,
          interfaceName: interfaceName,
          adminRequiredForAssociation: adminRequired,
          backend: backend,
        );
      }
      return WifiNetworkStatus(
        supported: supported,
        poweredOn: poweredOn,
        ssidState: WifiSsidState.known,
        ssid: ssid,
        associated: true,
        canDisassociate: canDisassociate,
        interfaceName: interfaceName,
        adminRequiredForAssociation: adminRequired,
        backend: backend,
      );
    }
    if (state == WifiSsidState.unnamed) {
      if (!associated) {
        return WifiNetworkStatus(
          supported: supported,
          poweredOn: poweredOn,
          ssidState: WifiSsidState.unknown,
          associated: false,
          canDisassociate: canDisassociate,
          interfaceName: interfaceName,
          adminRequiredForAssociation: adminRequired,
          backend: backend,
        );
      }
      return WifiNetworkStatus(
        supported: supported,
        poweredOn: poweredOn,
        ssidState: WifiSsidState.unnamed,
        associated: true,
        canDisassociate: canDisassociate,
        interfaceName: interfaceName,
        adminRequiredForAssociation: adminRequired,
        backend: backend,
      );
    }
    // notAssociated: an explicit associated=true contradicts the state.
    if (associated) {
      return WifiNetworkStatus(
        supported: supported,
        poweredOn: poweredOn,
        ssidState: WifiSsidState.unknown,
        associated: false,
        canDisassociate: canDisassociate,
        interfaceName: interfaceName,
        adminRequiredForAssociation: adminRequired,
        backend: backend,
      );
    }
    return WifiNetworkStatus(
      supported: supported,
      poweredOn: poweredOn,
      ssidState: WifiSsidState.notAssociated,
      associated: false,
      canDisassociate: canDisassociate,
      interfaceName: interfaceName,
      adminRequiredForAssociation: adminRequired,
      backend: backend,
    );
  }
}

/// Result of the prepare stage: capability classification and admission.
@immutable
class WifiPrepareResult {
  const WifiPrepareResult({
    required this.admitted,
    required this.status,
    required this.previous,
    this.adminRequiredForAssociation = false,
  });

  const WifiPrepareResult.unknown()
    : admitted = false,
      status = const WifiNetworkStatus.unknown(),
      previous = const WifiPreviousNetwork.unknown(),
      adminRequiredForAssociation = false;

  final bool admitted;
  final WifiNetworkStatus status;
  final WifiPreviousNetwork previous;
  final bool adminRequiredForAssociation;
}

/// Outcome of crash-journal recovery at startup.
enum WifiRecoveryOutcome {
  /// No journal exists.
  none,

  /// The journal was corrupt and the subnet probe did not prove the Mac is off
  /// the device hotspot: one fail-safe disassociate was issued, then cleared.
  corruptDisconnected,

  /// The journal existed (or was corrupt) and the subnet probe proved the Mac
  /// is not on the device hotspot; no platform call was made and the journal
  /// was cleared.
  notOnHotspot,

  /// The probe could not determine the subnet; the journal was kept.
  unknown,

  /// L + R ran and the original network was restored.
  restored,

  /// L + R ran and the Mac is cleanly disconnected (S3).
  left,

  /// L + R ran but the Mac may still be on the hotspot or needs attention.
  attention,
}

@immutable
class WifiRecoveryResult {
  const WifiRecoveryResult(
    this.outcome, {
    this.leaveResult,
    this.restoreResult,
  });

  final WifiRecoveryOutcome outcome;
  final WifiLeaveResult? leaveResult;
  final WifiRestoreResult? restoreResult;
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

  Future<WifiDisassociateResult> disassociate();
}

/// `soundcore/wifi` adapter.
///
/// Wire contract (implemented by the macOS Runner):
/// - `capability` → `{supported, poweredOn, interfaceName, associated,
///   ssidState, ssid?, adminRequiredForAssociation, canDisassociate, backend}`;
/// - `joinHidden` → `{ssid, password}` → one of `joined`, `notCapable`,
///   `wifiOff`, `permissionDenied`, `adminRequired`, `notFound`, `failed`;
/// - `associateSaved` → `{ssid}` → `bool`;
/// - `disassociate` → `{ok, stillAssociated}`.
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
  static const String disassociateMethod = 'disassociate';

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
        case 'wifiOff':
          return WifiJoinResult.wifiOff;
        case 'permissionDenied':
          return WifiJoinResult.permissionDenied;
        case 'adminRequired':
          return WifiJoinResult.adminRequired;
        case 'notFound':
          return WifiJoinResult.notFound;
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

  @override
  Future<WifiDisassociateResult> disassociate() async {
    try {
      final reply = await _effectiveChannel.invokeMethod<Object?>(
        disassociateMethod,
      );
      return WifiDisassociateResult.fromChannel(reply);
    } on MissingPluginException {
      return WifiDisassociateResult.failed;
    } catch (error) {
      return WifiDisassociateResult.failed;
    }
  }
}

/// Capability gate, join admission, leave (L) and restore (R) state machines.
///
/// Safety exception: while a platform join call is still in flight — including
/// after the Dart-side wait timed out and the association may still land — a
/// restore never clears the record. The first restore may therefore answer
/// `restored` (the Mac is still on the old network) while [previousSsid] stays
/// set; a later restore then switches back for the late landing. If the
/// timed-out join still lands as `joined` while the record belongs to that
/// attempt, the service itself runs L then R once through the serialized chain,
/// so no caller has to issue a second restore.
class WifiNetworkService {
  WifiNetworkService({
    WifiNetworkPlatform? platform,
    Duration capabilityTimeout = const Duration(seconds: 20),
    // Must stay above the native joinHidden total deadline (20 s) so a join
    // that lands late is observed by the platform layer before Dart gives up.
    Duration joinTimeout = const Duration(seconds: 25),
    Duration restoreTimeout = const Duration(seconds: 25),
    Duration confirmTimeout = const Duration(seconds: 8),
    Duration confirmInterval = const Duration(milliseconds: 500),
    Duration leaveConfirmTimeout = const Duration(seconds: 6),
    Duration leavePollInterval = const Duration(milliseconds: 500),
    Duration leaveRetryDelay = const Duration(seconds: 1),
    int leaveAttempts = 4,
    Duration restoreWait = const Duration(seconds: 8),
    Duration restorePollInterval = const Duration(milliseconds: 500),
    WifiHotspotSessionJournalStore? hotspotJournal,
  }) : this._(
         platform ?? const MethodChannelWifiNetworkPlatform(),
         capabilityTimeout,
         joinTimeout,
         restoreTimeout,
         confirmTimeout,
         confirmInterval,
         leaveConfirmTimeout,
         leavePollInterval,
         leaveRetryDelay,
         leaveAttempts,
         restoreWait,
         restorePollInterval,
         hotspotJournal ?? WifiHotspotSessionJournalStore(),
       );

  WifiNetworkService._(
    this._platform,
    this._capabilityTimeout,
    this._joinTimeout,
    this._restoreTimeout,
    this._confirmTimeout,
    this._confirmInterval,
    this._leaveConfirmTimeout,
    this._leavePollInterval,
    this._leaveRetryDelay,
    this._leaveAttempts,
    this._restoreWait,
    this._restorePollInterval,
    this._hotspotJournal,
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
  final Duration _confirmTimeout;
  final Duration _confirmInterval;
  final Duration _leaveConfirmTimeout;
  final Duration _leavePollInterval;
  final Duration _leaveRetryDelay;
  final int _leaveAttempts;
  final Duration _restoreWait;
  final Duration _restorePollInterval;
  final WifiHotspotSessionJournalStore _hotspotJournal;

  /// "No record" and "the original state was not associated" are different
  /// facts and must stay distinguishable.
  bool _hasJoinRecord = false;

  /// The network to go back to; always non-null on a production record.
  String? _previousSsid;

  /// Structured previous-network snapshot (S1/S2/S3/unknown).
  WifiPreviousNetwork? _previous;

  /// The SSID this attempt actually associated with (the device hotspot).
  String? _joinTargetSsid;

  /// Device IP from the 1A05 reply, used for subnet probes and the journal.
  String? _deviceIp;

  DateTime? _sessionStartedAt;

  /// True while the journal for this session was written by prepare.
  bool _sessionPrepared = false;

  /// True from the moment a platform join call is issued until that very
  /// future completes — a Dart-side timeout does not release it.
  bool _joinInFlight = false;

  /// True while one [joinHidden] call owns admission: from the moment it
  /// passes input validation until it returns early or hands over to
  /// [_joinInFlight] when the platform association is issued. This closes the
  /// capability-read window so two overlapping calls cannot both join.
  bool _joinAdmitted = false;

  Future<void> _maintenanceChain = Future<void>.value();

  /// The network the last join replaced, or `null` when nothing is recorded.
  String? get previousSsid => _previousSsid;

  /// The structured previous network snapshot, if a session is recorded.
  WifiPreviousNetwork? get previousNetwork => _previous;

  String? get targetSsid => _joinTargetSsid;
  String? get deviceIp => _deviceIp;

  static bool _admittedStatus(WifiNetworkStatus status) =>
      status.supported &&
      status.poweredOn &&
      status.canDisassociate &&
      status.ssidState != WifiSsidState.unknown;

  /// One fail-closed capability read for UI status copy (Settings row).
  Future<WifiNetworkStatus> readStatus() async {
    try {
      return await _platform.capability().timeout(_capabilityTimeout);
    } catch (_) {
      return const WifiNetworkStatus.unknown();
    }
  }

  /// Whether the device hotspot may be joined automatically right now.
  ///
  /// Always reads the platform again: the answer changes when the user toggles
  /// Wi-Fi or associates a network, and a cached "yes" could start an
  /// association from an unprovable state. Never throws.
  Future<bool> get canAutoJoin async {
    try {
      final status = await _platform.capability().timeout(_capabilityTimeout);
      return _admittedStatus(status);
    } catch (error) {
      return false;
    }
  }

  /// Classifies the current network as S1/S2/S3 and writes the session journal.
  ///
  /// Safe to call in manual mode too: the previous network must be snapshotted
  /// before the user manually joins the hotspot. Never throws.
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
    bool writeJournal = true,
  }) async {
    if (!_isValidSsid(targetSsid) || !_isValidDeviceIp(deviceIp)) {
      debugPrint('[Wifi] prepare: invalid arguments');
      return const WifiPrepareResult.unknown();
    }
    WifiNetworkStatus status;
    try {
      status = await _platform.capability().timeout(_capabilityTimeout);
    } on MissingPluginException {
      status = const WifiNetworkStatus.unknown();
    } catch (error) {
      status = const WifiNetworkStatus.unknown();
    }

    final WifiPreviousNetwork previous;
    if (!status.supported || status.ssidState == WifiSsidState.unknown) {
      // An unreadable state is never "no previous network", even if the
      // powered flag also defaulted to false on a read error.
      previous = const WifiPreviousNetwork.unknown();
    } else if (!status.poweredOn) {
      previous = const WifiPreviousNetwork.none();
    } else {
      switch (status.ssidState) {
        case WifiSsidState.known:
          final ssid = status.ssid;
          previous = (ssid != null && ssid.isNotEmpty)
              ? WifiPreviousNetwork.named(ssid)
              : const WifiPreviousNetwork.unknown();
        case WifiSsidState.unnamed:
          previous = status.associated
              ? const WifiPreviousNetwork.unnamed()
              : const WifiPreviousNetwork.unknown();
        case WifiSsidState.notAssociated:
          previous = const WifiPreviousNetwork.none();
        case WifiSsidState.unknown:
          previous = const WifiPreviousNetwork.unknown();
      }
    }
    final admitted = _admittedStatus(status);

    _hasJoinRecord = true;
    _previous = previous;
    _previousSsid = previous.kind == WifiPreviousKind.named
        ? previous.ssid
        : null;
    _joinTargetSsid = targetSsid;
    _deviceIp = deviceIp;
    _sessionStartedAt = DateTime.now().toUtc();
    _sessionPrepared = true;

    if (writeJournal) {
      await _writeJournal('prepare');
    }
    final result = WifiPrepareResult(
      admitted: admitted,
      status: status,
      previous: previous,
      adminRequiredForAssociation: status.adminRequiredForAssociation,
    );
    debugPrint(
      '[Wifi] prepare: admitted=${result.admitted} '
      'previous=${previous.kind.name}',
    );
    return result;
  }

  /// Joins the hidden device hotspot and records the network it replaced.
  ///
  /// Fail-closed admission: invalid credentials, a join already in flight, an
  /// adapter that is not capable, Wi-Fi off, an unreadable state, or no
  /// disassociation primitive all refuse without touching the platform.
  /// `notAssociated` (S3) is admitted when the native layer can disassociate:
  /// the Mac returns to "not associated" when the hotspot goes away.
  ///
  /// [confirmOnHotspot] is the subnet probe used to confirm that the join
  /// actually took (the native association can report failure or time out
  /// while the subnet already proves the hotspot is reachable).
  ///
  /// A join wait that exceeds the join timeout returns `failed` without
  /// cancelling the platform association. If that association later lands as
  /// `joined` while the record still belongs to this attempt, the service
  /// runs L then R automatically, once.
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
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

      if (!status.supported) {
        _logJoin(WifiJoinResult.notCapable);
        return WifiJoinResult.notCapable;
      }
      if (status.ssidState == WifiSsidState.unknown) {
        // Checked before `!poweredOn`: a read error (or `<redacted>` CLI
        // output) can report poweredOn=false while still being associated.
        _logJoin(WifiJoinResult.failed);
        return WifiJoinResult.failed;
      }
      if (!status.poweredOn) {
        _logJoin(WifiJoinResult.wifiOff);
        return WifiJoinResult.wifiOff;
      }
      if (!status.canDisassociate) {
        _logJoin(WifiJoinResult.notCapable);
        return WifiJoinResult.notCapable;
      }
      if (status.adminRequiredForAssociation) {
        _logJoin(WifiJoinResult.adminRequired);
        return WifiJoinResult.adminRequired;
      }
      final current = status.ssid;
      if (status.hasKnownSsid && current == ssid) {
        // Already there: no association and no record change.
        _logJoin(WifiJoinResult.joined);
        return WifiJoinResult.joined;
      }

      // The record is written before the platform call: a synchronous failure
      // leaves the replaced network recorded, which is exactly what a later
      // restore needs. When retrying inside an already-prepared session for
      // the same hotspot, keep the original pre-export snapshot instead of
      // replacing it with a disturbed `notAssociated`/`unnamed` state.
      final preservePreparedPrevious =
          _sessionPrepared &&
          _hasJoinRecord &&
          _joinTargetSsid == ssid &&
          _previous != null &&
          _previous!.kind != WifiPreviousKind.unknown;
      if (!preservePreparedPrevious) {
        final previous = _classifyPrevious(status);
        _hasJoinRecord = true;
        _previous = previous;
        _previousSsid = previous.kind == WifiPreviousKind.named
            ? previous.ssid
            : null;
      }
      _joinTargetSsid = ssid;
      // Direct test callers do not run prepareSession; keep any existing
      // deviceIp/session flag from a prepare, otherwise the record still works
      // for restore (subnet probes are then unavailable unless supplied).
      if (!_sessionPrepared) {
        _deviceIp = null;
        _sessionStartedAt = DateTime.now().toUtc();
      } else {
        await _writeJournal('join');
      }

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
      // it runs L then R once through the serialized chain. `_joinInFlight` is
      // reset by `whenComplete` before that callback runs, so the automatic
      // cleanup is not held back by the guard.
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
                  _previous == null) {
                return;
              }
              unawaited(_runLateJoinCleanup());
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

      // If the native association reported failure but the subnet already
      // proves the hotspot, treat it as joined. A Dart-side timeout is never
      // upgraded to `joined`: the abandoned platform call may still land, and
      // its late completion owns the single automatic cleanup below; returning
      // `joined` here would make the export orchestration run a second one.
      if (!timedOut &&
          (result == WifiJoinResult.failed ||
              result == WifiJoinResult.notFound) &&
          confirmOnHotspot != null &&
          await _confirmHotspot(confirmOnHotspot)) {
        result = WifiJoinResult.joined;
      } else if (!timedOut &&
          result == WifiJoinResult.joined &&
          confirmOnHotspot != null) {
        final confirmed = await _confirmHotspot(confirmOnHotspot);
        if (!confirmed) {
          result = WifiJoinResult.failed;
        }
      }
      _logJoin(result);
      return result;
    } finally {
      // Covers every early return before the platform call; once the join is
      // issued, `_joinInFlight` owns the guard instead.
      _joinAdmitted = false;
    }
  }

  WifiPreviousNetwork _classifyPrevious(WifiNetworkStatus status) {
    if (!status.supported || status.ssidState == WifiSsidState.unknown) {
      return const WifiPreviousNetwork.unknown();
    }
    if (!status.poweredOn) {
      return const WifiPreviousNetwork.none();
    }
    switch (status.ssidState) {
      case WifiSsidState.known:
        final ssid = status.ssid;
        return (ssid != null && ssid.isNotEmpty)
            ? WifiPreviousNetwork.named(ssid)
            : const WifiPreviousNetwork.unknown();
      case WifiSsidState.unnamed:
        return status.associated
            ? const WifiPreviousNetwork.unnamed()
            : const WifiPreviousNetwork.unknown();
      case WifiSsidState.notAssociated:
        return const WifiPreviousNetwork.none();
      case WifiSsidState.unknown:
        return const WifiPreviousNetwork.unknown();
    }
  }

  Future<void> _runLateJoinCleanup() async {
    try {
      await leave();
      await restorePrevious();
    } catch (_) {
      // Outcomes are logged by leave/restore; never throw into the wire
      // callback.
    }
  }

  Future<bool> _confirmHotspot(Future<bool> Function() probe) async {
    final deadline = DateTime.now().add(_confirmTimeout);
    while (true) {
      var ok = false;
      try {
        ok = await probe();
      } catch (_) {
        ok = false;
      }
      if (ok) return true;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return false;
      final wait = remaining < _confirmInterval ? remaining : _confirmInterval;
      await Future<void>.delayed(wait);
    }
  }

  /// Disconnects the Mac from the device hotspot (procedure L steps 3–5).
  ///
  /// Never touches the recorded previous network and never throws. The device
  /// hotspot should already have been closed over BLE before this runs; the
  /// retry loop absorbs macOS re-associating with a still-broadcasting hotspot.
  /// [isOnHotspot] is the subnet probe; when omitted the service compares the
  /// local IPv4 subnets with the device IP from the session journal.
  Future<WifiLeaveResult> leave({
    Future<bool> Function()? isOnHotspot,
  }) {
    final next = _maintenanceChain.then((_) => _doLeave(isOnHotspot));
    _maintenanceChain = next.then<void>((_) {}, onError: (Object _) {});
    return next.then((result) {
      // Only the outcome: the SSID and the password never reach a log line.
      debugPrint('[Wifi] leave: ${result.name}');
      return result;
    });
  }

  Future<WifiLeaveResult> _doLeave(
    Future<bool> Function()? isOnHotspot,
  ) async {
    try {
      if (!_hasJoinRecord && !_sessionPrepared) {
        return WifiLeaveResult.left;
      }
      if (_sessionPrepared) {
        await _writeJournal('leaving');
      }
      final maxAttempts = _leaveAttempts < 1 ? 1 : _leaveAttempts;
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(_leaveRetryDelay);
        }
        WifiNetworkStatus? status;
        try {
          status = await _platform.capability().timeout(_capabilityTimeout);
        } catch (_) {
          status = null;
        }
        final onProbe = await _probeOrNull(isOnHotspot, _deviceIp);

        if (status != null) {
          if (!status.supported) {
            return WifiLeaveResult.notCapable;
          }
          // Do not treat `!poweredOn` as proof of leaving: a read error and a
          // genuinely powered-off adapter are indistinguishable without an
          // explicit `notAssociated` state, which `_needsDisconnect` checks.
        }

        final needDisconnect = _needsDisconnect(
          status,
          onProbe: onProbe,
        );
        if (!needDisconnect) {
          return WifiLeaveResult.left;
        }
        if (status != null && !status.canDisassociate) {
          return WifiLeaveResult.notCapable;
        }

        var disposed = false;
        var stillAssociated = true;
        var disassociateCalled = false;
        try {
          final result = await _platform
              .disassociate()
              .timeout(_restoreTimeout);
          disassociateCalled = true;
          disposed = result.ok;
          stillAssociated = result.stillAssociated;
        } catch (_) {
          disassociateCalled = true;
          disposed = false;
        }

        final confirmed = await _confirmLeft(
          isOnHotspot,
          trustDisconnected:
              disassociateCalled && disposed && !stillAssociated,
        );
        if (confirmed) return WifiLeaveResult.left;
      }
      final finalProbe = await _probeOrNull(isOnHotspot, _deviceIp);
      WifiNetworkStatus? finalStatus;
      try {
        finalStatus = await _platform.capability().timeout(_capabilityTimeout);
      } catch (_) {
        finalStatus = null;
      }
      final stillOnHotspot =
          finalProbe == true ||
          (finalStatus != null &&
              finalStatus.hasKnownSsid &&
              _joinTargetSsid != null &&
              finalStatus.ssid == _joinTargetSsid);
      if (!stillOnHotspot) {
        final target = _joinTargetSsid;
        final provenLeft =
            finalProbe == false ||
            (finalStatus != null &&
                finalStatus.supported &&
                finalStatus.ssidState != WifiSsidState.unknown &&
                (finalStatus.ssidState == WifiSsidState.notAssociated ||
                    (target != null &&
                        finalStatus.hasKnownSsid &&
                        finalStatus.ssid != target)));
        if (provenLeft) return WifiLeaveResult.left;
      }
      if (_sessionPrepared) {
        await _writeJournal('attention');
      }
      return stillOnHotspot
          ? WifiLeaveResult.stillOnHotspot
          : WifiLeaveResult.failed;
    } catch (_) {
      return WifiLeaveResult.failed;
    }
  }

  bool _needsDisconnect(
    WifiNetworkStatus? status, {
    required bool? onProbe,
  }) {
    if (onProbe == true) return true;
    if (status == null) {
      // No capability read: rely on the subnet probe. If the probe is also
      // unavailable, the native disassociate is idempotent, so try once.
      return true;
    }
    if (status.ssidState == WifiSsidState.unknown) {
      // Fail-safe BEFORE `!associated`: read errors and `<redacted>` CLI
      // output may report associated=false while the Mac is still on the
      // hotspot. Disassociate is idempotent when the platform allows it.
      return true;
    }
    if (status.ssidState == WifiSsidState.notAssociated ||
        !status.associated) {
      return false;
    }
    if (status.hasKnownSsid) {
      final target = _joinTargetSsid;
      if (target != null && status.ssid != target) {
        // A third network: user moved on; don't take it over.
        return false;
      }
      return true;
    }
    // Unnamed + associated: without location permission every association is
    // unnamed, so the subnet probe is the only way to tell the user's own
    // network from the device hotspot. A false probe is proof we are not on
    // the hotspot; an unknown probe fails safe toward the idempotent call.
    return onProbe != false;
  }

  Future<bool> _confirmLeft(
    Future<bool> Function()? isOnHotspot, {
    required bool trustDisconnected,
  }) async {
    final deadline = DateTime.now().add(_leaveConfirmTimeout);
    while (true) {
      final onProbe = await _probeOrNull(isOnHotspot, _deviceIp);
      if (onProbe == false) return true;
      WifiNetworkStatus? status;
      try {
        status = await _platform.capability().timeout(_capabilityTimeout);
      } catch (_) {
        status = null;
      }
      if (status != null && status.supported) {
        if (status.ssidState == WifiSsidState.unknown) {
          // Unreadable state is not proof of leaving; keep polling for an
          // explicit state or a false subnet probe.
        } else if (status.ssidState == WifiSsidState.notAssociated) {
          return true;
        } else if (status.hasKnownSsid) {
          final target = _joinTargetSsid;
          if (target != null && status.ssid != target) return true;
        } else if (!status.associated) {
          // Unnamed/unassociated is not a provable state; fall through.
        }
      }
      if ((status == null ||
              (status.supported &&
                  status.ssidState != WifiSsidState.unknown)) &&
          onProbe != true &&
          trustDisconnected) {
        // Native readback said disconnected and the capability read does not
        // contradict it (or is unavailable), and the subnet does not prove
        // otherwise.
        return true;
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return false;
      final wait = remaining < _leavePollInterval
          ? remaining
          : _leavePollInterval;
      await Future<void>.delayed(wait);
    }
  }

  /// Restores the network a join replaced (procedure R).
  ///
  /// Serialized with [leave]: two restores may overlap (teardown plus a late
  /// callback), and each one re-reads the current network when its turn comes
  /// instead of reusing a queued snapshot. Never throws.
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) {
    final next = _maintenanceChain.then(
      (_) => _doRestore(isOnHotspot),
    );
    _maintenanceChain = next.then<void>((_) {}, onError: (Object _) {});
    return next.then((result) {
      // Only the outcome: the SSID and the password never reach a log line.
      debugPrint('[Wifi] restore: ${result.name}');
      return result;
    });
  }

  Future<WifiRestoreResult> _doRestore(
    Future<bool> Function()? isOnHotspot,
  ) async {
    try {
      if (!_hasJoinRecord) return WifiRestoreResult.noPreviousNetwork;
      final previous = _previous ?? const WifiPreviousNetwork.unknown();
      final target = _joinTargetSsid;
      final deviceIp = _deviceIp;

      if (previous.kind == WifiPreviousKind.unknown) {
        if (_sessionPrepared) await _writeJournal('attention');
        return WifiRestoreResult.ssidUnknown;
      }

      if (_sessionPrepared) {
        await _writeJournal('restoring');
      }

      WifiNetworkStatus status;
      try {
        status = await _platform.capability().timeout(_capabilityTimeout);
      } catch (_) {
        return WifiRestoreResult.ssidUnknown;
      }
      if (!status.supported) return WifiRestoreResult.ssidUnknown;
      if (status.ssidState == WifiSsidState.unknown) {
        // A read error must never clear the record/journal; keep them for a
        // retry with an explicit state.
        return WifiRestoreResult.ssidUnknown;
      }
      if (!status.poweredOn) {
        if (previous.kind == WifiPreviousKind.none) {
          return await _finishRestore(WifiRestoreResult.left);
        }
        return await _finishRestore(WifiRestoreResult.notOnDeviceHotspot);
      }

      if (previous.kind == WifiPreviousKind.none) {
        // S3: confirm !associated and not on the hotspot subnet.
        final onProbe = await _probeOrNull(isOnHotspot, deviceIp);
        if (onProbe == true) return WifiRestoreResult.failed;
        if (!status.associated) {
          return await _finishRestore(WifiRestoreResult.left);
        }
        if (status.hasKnownSsid) {
          if (target != null && status.ssid == target) {
            return WifiRestoreResult.failed;
          }
          if (onProbe != true) {
            return await _finishRestore(WifiRestoreResult.left);
          }
        }
        if (onProbe == false) {
          return await _finishRestore(WifiRestoreResult.left);
        }
        return WifiRestoreResult.failed;
      }

      // S1/S2: wait for the system to reconnect on its own.
      final deadline = DateTime.now().add(_restoreWait);
      var current = status;
      while (true) {
        if (!current.supported) return WifiRestoreResult.ssidUnknown;
        if (current.ssidState == WifiSsidState.unknown) {
          return WifiRestoreResult.ssidUnknown;
        }
        if (!current.poweredOn) {
          return await _finishRestore(WifiRestoreResult.notOnDeviceHotspot);
        }
        final onProbe = await _probeOrNull(isOnHotspot, deviceIp);
        if (previous.kind == WifiPreviousKind.unnamed) {
          if (!current.associated) {
            // Still waiting for a reconnect.
          } else if (onProbe == false) {
            return await _finishRestore(WifiRestoreResult.restored);
          } else if (current.hasKnownSsid &&
              target != null &&
              current.ssid != target &&
              onProbe != true) {
            return await _finishRestore(WifiRestoreResult.restored);
          }
        } else {
          final prevSsid = previous.ssid;
          if (prevSsid != null) {
            if (current.associated &&
                current.hasKnownSsid &&
                current.ssid == prevSsid &&
                onProbe != true) {
              return await _finishRestore(WifiRestoreResult.restored);
            }
            if (current.associated &&
                current.hasKnownSsid &&
                current.ssid != target &&
                current.ssid != prevSsid &&
                onProbe != true) {
              return await _finishRestore(WifiRestoreResult.notOnDeviceHotspot);
            }
          }
        }
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final wait = remaining < _restorePollInterval
            ? remaining
            : _restorePollInterval;
        await Future<void>.delayed(wait);
        try {
          current = await _platform.capability().timeout(_capabilityTimeout);
        } catch (_) {
          return WifiRestoreResult.ssidUnknown;
        }
      }

      if (previous.kind == WifiPreviousKind.named && previous.ssid != null) {
        final prevSsid = previous.ssid!;
        var ok = false;
        try {
          ok = await _platform
              .associateSaved(ssid: prevSsid)
              .timeout(_restoreTimeout);
        } catch (_) {
          ok = false;
        }
        if (!ok) return WifiRestoreResult.failed;
        WifiNetworkStatus after;
        try {
          after = await _platform.capability().timeout(_capabilityTimeout);
        } catch (_) {
          return WifiRestoreResult.failed;
        }
        if (!after.supported || !after.poweredOn) {
          return WifiRestoreResult.failed;
        }
        final onAfter = await _probeOrNull(isOnHotspot, deviceIp);
        if (after.hasKnownSsid &&
            after.ssid == prevSsid &&
            onAfter != true) {
          return await _finishRestore(WifiRestoreResult.restored);
        }
        return WifiRestoreResult.failed;
      }
      return WifiRestoreResult.failed;
    } catch (_) {
      return WifiRestoreResult.ssidUnknown;
    }
  }

  /// Clears the record unless a join can still land.
  Future<WifiRestoreResult> _finishRestore(WifiRestoreResult result) async {
    if (!_joinInFlight) {
      // Clear while `_sessionPrepared` is still true; `_clearRecord` resets it.
      await _clearJournalForFinishedSession();
      _clearRecord();
    }
    return result;
  }

  void _clearRecord() {
    _hasJoinRecord = false;
    _previous = null;
    _previousSsid = null;
    _joinTargetSsid = null;
    _deviceIp = null;
    _sessionStartedAt = null;
    _sessionPrepared = false;
  }

  /// Clears the in-memory session and the journal without any platform call.
  ///
  /// Used when a prepared session never joined the hotspot (for example the
  /// user cancelled during the startup delay).
  Future<void> clearHotspotSession() async {
    final hadJournal = _sessionPrepared;
    _clearRecord();
    if (hadJournal) {
      await _hotspotJournal.clear();
      await _hotspotJournal.clearTempSibling();
    }
  }

  /// Fast shutdown hook: disconnect now if still associated with the hotspot.
  ///
  /// Keeps the journal so the next launch can recover. Bounded well inside the
  /// shutdown reserve budget; never throws.
  Future<void> disassociateForShutdown({
    Future<bool> Function()? isOnHotspot,
  }) async {
    if (!_hasJoinRecord && !_sessionPrepared) return;
    if (!_hasJoinRecord) return;
    Future<void> disconnect() async {
      await _platform.disassociate().timeout(
        const Duration(milliseconds: 500),
      );
    }

    try {
      final status = await _platform.capability().timeout(
        const Duration(milliseconds: 400),
      );
      if (!status.supported || !status.canDisassociate) return;
      if (status.ssidState == WifiSsidState.notAssociated) return;
      final target = _joinTargetSsid;
      if (status.hasKnownSsid) {
        if (target != null && status.ssid != target) return;
        await disconnect();
        return;
      }
      if (status.ssidState == WifiSsidState.unknown) {
        // Fail-safe: an unreadable state may still be the device hotspot.
        await disconnect();
        return;
      }
      if (status.ssidState == WifiSsidState.unnamed) {
        if (!status.associated) return;
        // Without a readable SSID only the subnet probe can prove the Mac is
        // on the device hotspot; never disassociate the user's own network.
        final onProbe = await _probeOrNull(isOnHotspot, _deviceIp);
        if (onProbe != true) return;
        await disconnect();
        return;
      }
    } catch (_) {
      // Shutdown must proceed even if the Wi-Fi hook fails.
    }
  }

  /// Startup recovery for an interrupted hotspot session journal.
  ///
  /// - Missing journal: no platform call.
  /// - Corrupt journal + subnet probe false: no platform call, clear.
  /// - Corrupt journal + probe true/unavailable: one fail-safe
  ///   `disassociate()`, then clear.
  /// - Valid journal + subnet probe false: no platform call, clear.
  /// - Valid journal + subnet probe true: L then R, then clear (R clears).
  /// - Probe unavailable: keep the journal and do nothing.
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async {
    final load = await _hotspotJournal.load();
    switch (load.state) {
      case WifiHotspotJournalState.missing:
        return const WifiRecoveryResult(WifiRecoveryOutcome.none);
      case WifiHotspotJournalState.corrupt:
        final onProbe = await _probeOrNull(isOnHotspot, null);
        if (onProbe == false) {
          // The corrupt file has no device IP, but an injected/known subnet
          // probe can still prove the Mac is not on the hotspot. Delete it
          // without touching the user's network or claiming a disconnect.
          await _hotspotJournal.clear();
          await _hotspotJournal.clearTempSibling();
          debugPrint('[Wifi] recovery: notOnHotspot');
          return const WifiRecoveryResult(
            WifiRecoveryOutcome.notOnHotspot,
          );
        }
        try {
          await _platform.disassociate().timeout(_restoreTimeout);
        } catch (_) {
          // Fail-safe attempt only.
        }
        await _hotspotJournal.clear();
        await _hotspotJournal.clearTempSibling();
        debugPrint('[Wifi] recovery: corruptDisconnected');
        return const WifiRecoveryResult(
          WifiRecoveryOutcome.corruptDisconnected,
        );
      case WifiHotspotJournalState.valid:
        final record = load.record!;
        _hasJoinRecord = true;
        _previous = record.previous;
        _previousSsid = record.previous.kind == WifiPreviousKind.named
            ? record.previous.ssid
            : null;
        _joinTargetSsid = record.targetSsid;
        _deviceIp = record.deviceIp;
        _sessionStartedAt = record.startedAt;
        _sessionPrepared = true;
        final onProbe = await _probeOrNull(
          isOnHotspot,
          record.deviceIp,
        );
        if (onProbe == false) {
          _clearRecord();
          await _hotspotJournal.clear();
          await _hotspotJournal.clearTempSibling();
          debugPrint('[Wifi] recovery: notOnHotspot');
          return const WifiRecoveryResult(
            WifiRecoveryOutcome.notOnHotspot,
          );
        }
        if (onProbe == null) {
          debugPrint('[Wifi] recovery: unknown');
          return const WifiRecoveryResult(WifiRecoveryOutcome.unknown);
        }
        final leaveResult = await leave(isOnHotspot: isOnHotspot);
        if (leaveResult != WifiLeaveResult.left) {
          // The Mac may still be on the device hotspot. Do not start R while
          // L failed: restoring a saved network would fight the hotspot and
          // could clear the journal needed for attention recovery.
          debugPrint('[Wifi] recovery: attention');
          return WifiRecoveryResult(
            WifiRecoveryOutcome.attention,
            leaveResult: leaveResult,
          );
        }
        final restoreResult = await restorePrevious(
          isOnHotspot: isOnHotspot,
        );
        final outcome = switch (restoreResult) {
          WifiRestoreResult.restored => WifiRecoveryOutcome.restored,
          WifiRestoreResult.left ||
          WifiRestoreResult.notOnDeviceHotspot ||
          WifiRestoreResult.noPreviousNetwork => WifiRecoveryOutcome.left,
          WifiRestoreResult.failed ||
          WifiRestoreResult.ssidUnknown => WifiRecoveryOutcome.attention,
        };
        debugPrint('[Wifi] recovery: ${outcome.name}');
        return WifiRecoveryResult(
          outcome,
          leaveResult: leaveResult,
          restoreResult: restoreResult,
        );
    }
  }

  Future<void> _writeJournal(String phase) async {
    if (!_sessionPrepared) return;
    final target = _joinTargetSsid;
    final ip = _deviceIp;
    if (target == null || ip == null) return;
    final record = WifiHotspotSessionRecord(
      targetSsid: target,
      deviceIp: ip,
      previous: _previous ?? const WifiPreviousNetwork.unknown(),
      phase: phase,
      startedAt: _sessionStartedAt ?? DateTime.now().toUtc(),
    );
    try {
      await _hotspotJournal.write(record);
    } catch (_) {
      // Journal failures must never block the export or cleanup.
    }
  }

  Future<void> _clearJournalForFinishedSession() async {
    if (!_sessionPrepared) return;
    await _hotspotJournal.clear();
    await _hotspotJournal.clearTempSibling();
  }

  /// Runs the subnet probe (or the service's default probe) without throwing.
  ///
  /// `null` means the subnet could not be determined.
  Future<bool?> _probeOrNull(
    Future<bool> Function()? probe,
    String? deviceIp,
  ) async {
    if (probe != null) {
      try {
        return await probe();
      } catch (_) {
        return null;
      }
    }
    if (deviceIp == null || deviceIp.isEmpty) return null;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final addrs = <String>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          addrs.add(addr.address);
        }
      }
      return sharesIpv4Subnet(deviceIp, addrs);
    } catch (_) {
      return null;
    }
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

  static bool _isValidDeviceIp(String ip) {
    if (ip.isEmpty) return false;
    if (_hasControlCharacters(ip)) return false;
    return InternetAddress.tryParse(ip) != null;
  }

  static bool _hasControlCharacters(String value) => value.runes.any(
    (rune) => rune < 0x20 || rune == 0x7F,
  );
}

/// True when any local IPv4 address shares the device hotspot's /24 subnet.
///
/// The device SoftAP always hands out addresses on one /24; comparing the
/// first three octets is what the export layer already uses to decide whether
/// the Mac is still on the hotspot subnet. Exposed for reuse and tests.
bool sharesIpv4Subnet(String deviceIp, Iterable<String> localAddresses) {
  final device = _ipv4Octets(deviceIp);
  if (device == null) return false;
  for (final raw in localAddresses) {
    final local = _ipv4Octets(raw);
    if (local == null) continue;
    if (local[0] == device[0] &&
        local[1] == device[1] &&
        local[2] == device[2]) {
      return true;
    }
  }
  return false;
}

List<int>? _ipv4Octets(String ip) {
  final parts = ip.split('.');
  if (parts.length != 4) return null;
  final octets = <int>[];
  for (final part in parts) {
    if (part.isEmpty || part.length > 3) return null;
    final value = int.tryParse(part);
    if (value == null || value < 0 || value > 255) return null;
    octets.add(value);
  }
  return octets;
}
