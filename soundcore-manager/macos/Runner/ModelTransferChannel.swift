import CFNetwork
import FlutterMacOS
import Foundation

/// Errors raised while reading the volume capacity for a path.
enum ModelTransferDiskError: Error, LocalizedError, Equatable {
  case invalidPath
  case capacityUnavailable(String)

  var errorDescription: String? {
    switch self {
    case .invalidPath:
      return "path must be an absolute path without control characters"
    case .capacityUnavailable(let detail):
      return detail
    }
  }
}

/// `soundcore/modelTransfer`: the read-only native side of local model
/// transfers and the sleep-prevention token used while the local
/// transcription engine is running.
///
/// The channel never downloads, opens sockets or writes files. It answers:
///  * `availableDiskBytes` from the volume that holds the requested path;
///  * `systemProxySettings` by parsing `CFNetworkCopySystemProxySettings()`;
///  * `beginActivity` / `endActivity` with `ProcessInfo` activity tokens.
///
/// Proxy auto-configuration (PAC) is deliberately not resolved or enabled:
/// the parser reports explicit HTTP, HTTPS and SOCKS proxies, and a PAC-only
/// configuration is reported as `proxyAutoConfig: true` so the caller can
/// surface the unsupported-proxy hint and fall back to a direct connection.
final class ModelTransferChannel {
  static let channelName = "soundcore/modelTransfer"
  /// Wire key set to `true` when only a PAC script is enabled.
  static let proxyAutoConfigKey = "proxyAutoConfig"

  /// Injectable system calls. Production uses `.live`; RunnerTests inject
  /// fakes so no test depends on the host's proxies, free disk space or
  /// power assertions.
  struct Operations {
    /// Reads the available volume capacity in bytes for an absolute path.
    var availableDiskBytes: (String) throws -> Int64
    /// Returns the raw `CFNetworkCopySystemProxySettings()` dictionary.
    var rawProxySettings: () -> [String: Any]?
    /// Starts a `ProcessInfo` activity and returns its token.
    var beginActivity: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    /// Ends a previously started activity token.
    var endActivity: (NSObjectProtocol) -> Void

    static let live = Operations(
      availableDiskBytes: { path in
        try ModelTransferChannel.availableDiskBytes(forPath: path)
      },
      rawProxySettings: {
        ModelTransferChannel.liveRawProxySettings()
      },
      beginActivity: { options, reason in
        ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
      },
      endActivity: { token in
        ProcessInfo.processInfo.endActivity(token)
      }
    )
  }

  /// A user-initiated activity that also disables idle system sleep, so a
  /// running local transcription engine is not suspended by the system.
  static let activityOptions: ProcessInfo.ActivityOptions = [
    .userInitiated,
    .idleSystemSleepDisabled,
  ]

  private let operations: Operations
  private let activityLock = NSLock()
  private var nextActivityID = 1
  private var activities: [Int: NSObjectProtocol] = [:]
  private var channel: FlutterMethodChannel?

  init(operations: Operations = .live) {
    self.operations = operations
  }

  deinit {
    endAllActivities()
  }

  func install(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
    channel = methodChannel
  }

  private func handle(_ call: FlutterMethodCall, result: FlutterResult) {
    switch call.method {
    case "availableDiskBytes":
      handleAvailableDiskBytes(call.arguments, result: result)
    case "systemProxySettings":
      result(Self.parseSystemProxySettings(operations.rawProxySettings()))
    case "beginActivity":
      handleBeginActivity(call.arguments, result: result)
    case "endActivity":
      handleEndActivity(call.arguments, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Disk capacity

  private func handleAvailableDiskBytes(_ arguments: Any?, result: FlutterResult) {
    guard let path = Self.validatedPath(arguments) else {
      result(FlutterError(
        code: "bad_args",
        message: "availableDiskBytes requires an absolute string path",
        details: nil
      ))
      return
    }
    do {
      let bytes = try operations.availableDiskBytes(path)
      result(Int(max(0, bytes)))
    } catch let error as ModelTransferDiskError {
      if case .invalidPath = error {
        result(FlutterError(
          code: "bad_args",
          message: error.localizedDescription,
          details: nil
        ))
      } else {
        result(FlutterError(
          code: "disk_space_failed",
          message: error.localizedDescription,
          details: nil
        ))
      }
    } catch {
      result(FlutterError(
        code: "disk_space_failed",
        message: error.localizedDescription,
        details: nil
      ))
    }
  }

  /// Validates the `availableDiskBytes` arguments dictionary.
  static func validatedPath(_ arguments: Any?) -> String? {
    guard
      let arguments = arguments as? [String: Any],
      let path = arguments["path"] as? String
    else { return nil }
    return validatedPath(path)
  }

  /// Accepts an absolute path with printable characters only. Relative paths
  /// and control characters (including NUL) are rejected before touching the
  /// file system.
  static func validatedPath(_ path: String) -> String? {
    guard !path.isEmpty, path.hasPrefix("/") else { return nil }
    guard path.unicodeScalars.allSatisfy({ scalar in
      scalar.value >= 0x20 && scalar.value != 0x7F
    }) else { return nil }
    return path
  }

  /// Reads the volume available capacity for `path`, in bytes.
  ///
  /// The path does not have to exist: the nearest existing ancestor directory
  /// decides the volume, which is the state of the model directory before the
  /// first download. An existing ancestor that is not a directory makes the
  /// path unusable and raises `invalidPath`. The method is read-only.
  static func availableDiskBytes(forPath path: String) throws -> Int64 {
    guard let validated = validatedPath(path) else {
      throw ModelTransferDiskError.invalidPath
    }
    let fileManager = FileManager.default
    var probe = URL(fileURLWithPath: validated)
    var isDirectory: ObjCBool = false
    var steppedUp = false
    while !fileManager.fileExists(atPath: probe.path, isDirectory: &isDirectory) {
      let parent = probe.deletingLastPathComponent()
      if parent.path == probe.path {
        throw ModelTransferDiskError.invalidPath
      }
      probe = parent
      steppedUp = true
    }
    if steppedUp, !isDirectory.boolValue {
      throw ModelTransferDiskError.invalidPath
    }

    var lastError: Error?
    do {
      let values = try probe.resourceValues(forKeys: [
        .volumeAvailableCapacityForImportantUsageKey,
        .volumeAvailableCapacityKey,
      ])
      if let important = values.volumeAvailableCapacityForImportantUsage {
        return max(0, important)
      }
      if let available = values.volumeAvailableCapacity {
        return max(0, Int64(available))
      }
    } catch {
      lastError = error
    }
    do {
      let attributes = try fileManager.attributesOfFileSystem(forPath: probe.path)
      if let free = attributes[.systemFreeSize] as? NSNumber {
        return max(0, free.int64Value)
      }
    } catch {
      lastError = error
    }
    throw ModelTransferDiskError.capacityUnavailable(
      lastError?.localizedDescription ?? "unable to read volume capacity"
    )
  }

  // MARK: - System proxy settings

  /// Reads the system proxy dictionary without changing any setting.
  static func liveRawProxySettings() -> [String: Any]? {
    guard let unmanaged = CFNetworkCopySystemProxySettings() else {
      return nil
    }
    let dictionary = unmanaged.takeRetainedValue() as NSDictionary
    return dictionary as? [String: Any] ?? [:]
  }

  /// Pure parser for `CFNetworkCopySystemProxySettings()` dictionaries.
  ///
  /// Only explicitly enabled HTTP, HTTPS and SOCKS proxies with a non-empty
  /// host and a port in `1...65535` are reported. Disabled entries and
  /// malformed ports are omitted. When no manual proxy is usable and
  /// `ProxyAutoConfigEnable` is truthy, the returned map contains
  /// `proxyAutoConfig: true` so the caller can show the PAC hint; the script
  /// itself is never resolved, fetched or applied. The returned map is empty
  /// when no explicit proxy or PAC is configured.
  static func parseSystemProxySettings(_ raw: [String: Any]?) -> [String: Any] {
    guard let raw, !raw.isEmpty else { return [:] }
    var payload: [String: Any] = [:]
    if let http = proxyEndpoint(
      enabled: raw[kCFNetworkProxiesHTTPEnable as String],
      host: raw[kCFNetworkProxiesHTTPProxy as String],
      port: raw[kCFNetworkProxiesHTTPPort as String]
    ) {
      payload["httpProxy"] = http.host
      payload["httpPort"] = http.port
    }
    if let https = proxyEndpoint(
      enabled: raw[kCFNetworkProxiesHTTPSEnable as String],
      host: raw[kCFNetworkProxiesHTTPSProxy as String],
      port: raw[kCFNetworkProxiesHTTPSPort as String]
    ) {
      payload["httpsProxy"] = https.host
      payload["httpsPort"] = https.port
    }
    if let socks = proxyEndpoint(
      enabled: raw[kCFNetworkProxiesSOCKSEnable as String],
      host: raw[kCFNetworkProxiesSOCKSProxy as String],
      port: raw[kCFNetworkProxiesSOCKSPort as String]
    ) {
      payload["socksProxy"] = socks.host
      payload["socksPort"] = socks.port
    }
    if payload.isEmpty,
       boolValue(raw[kCFNetworkProxiesProxyAutoConfigEnable as String]) {
      payload[proxyAutoConfigKey] = true
    }
    return payload
  }

  private static func proxyEndpoint(
    enabled: Any?,
    host: Any?,
    port: Any?
  ) -> (host: String, port: Int)? {
    guard boolValue(enabled), let rawHost = host as? String else { return nil }
    let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
      return nil
    }
    guard let portValue = intValue(port), (1...65535).contains(portValue) else {
      return nil
    }
    return (trimmed, portValue)
  }

  private static func boolValue(_ raw: Any?) -> Bool {
    guard let raw, let number = raw as? NSNumber else { return false }
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
      return number.boolValue
    }
    let double = number.doubleValue
    return double.isFinite && double != 0
  }

  /// Reads an integer argument or proxy port, rejecting booleans, fractional
  /// numbers, strings and non-finite values.
  static func intValue(_ raw: Any?) -> Int? {
    guard let raw, let number = raw as? NSNumber else { return nil }
    if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
    let double = number.doubleValue
    guard double.isFinite, double == double.rounded(),
          double >= Double(Int.min), double <= Double(Int.max)
    else { return nil }
    return number.intValue
  }

  // MARK: - Activity tokens

  private func handleBeginActivity(_ arguments: Any?, result: FlutterResult) {
    guard
      let arguments = arguments as? [String: Any],
      let reason = arguments["reason"] as? String,
      !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      result(FlutterError(
        code: "bad_args",
        message: "beginActivity requires a non-empty string reason",
        details: nil
      ))
      return
    }
    let token = operations.beginActivity(Self.activityOptions, reason)
    activityLock.lock()
    let id = nextActivityID
    nextActivityID += 1
    activities[id] = token
    activityLock.unlock()
    result(id)
  }

  private func handleEndActivity(_ arguments: Any?, result: FlutterResult) {
    guard
      let arguments = arguments as? [String: Any],
      let rawID = arguments["id"],
      let id = Self.intValue(rawID)
    else {
      result(FlutterError(
        code: "bad_args",
        message: "endActivity requires an integer id",
        details: nil
      ))
      return
    }
    activityLock.lock()
    let token = activities.removeValue(forKey: id)
    activityLock.unlock()
    if let token {
      operations.endActivity(token)
    }
    // Unknown ids are ignored: ending is idempotent.
    result(nil)
  }

  private func endAllActivities() {
    activityLock.lock()
    let tokens = Array(activities.values)
    activities.removeAll()
    activityLock.unlock()
    for token in tokens {
      operations.endActivity(token)
    }
  }
}
