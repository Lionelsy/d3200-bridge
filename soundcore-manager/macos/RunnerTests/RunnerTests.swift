import Cocoa
import FlutterMacOS
import XCTest
@testable import Soundcore_Manager

class RunnerTests: XCTestCase {

  func testExample() {
    // If you add code to the Runner application, consider adding tests here.
    // See https://developer.apple.com/documentation/xctest for more information about using XCTest.
  }

}

/// App-level identity and first-launch contracts that belong to the built
/// bundle rather than to one screen: the retired custom URL scheme and the
/// ASR key migration order.
final class RunnerBundleContractTests: XCTestCase {

  /// The macOS bundle must not advertise a custom URL scheme. Nothing in the
  /// app handles `application(_:open:)`, so keeping the scheme would only let
  /// the system launch the app for a link it cannot understand.
  func testTheMacOSBundleDeclaresNoCustomURLScheme() throws {
    let plistURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // RunnerTests
      .deletingLastPathComponent() // macos
      .appendingPathComponent("Runner/Info.plist")
    let data = try Data(contentsOf: plistURL)
    let plist = try XCTUnwrap(
      PropertyListSerialization.propertyList(
        from: data,
        options: [],
        format: nil
      ) as? [String: Any],
      "the Runner Info.plist must be a dictionary"
    )

    // Positive control: prove the test read the Runner plist, not another
    // file that happens to be empty or unparsable.
    XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "D3200 Bridge")
    XCTAssertEqual(plist["LSUIElement"] as? Bool, true)
    XCTAssertNil(
      plist["CFBundleURLTypes"],
      "an unused custom URL scheme must not be declared"
    )
    XCTAssertNil(plist["CFBundleURLSchemes"])
  }

  /// ASR API keys moved from the first App identity to the preview identity
  /// and finally to the current service. A user who upgraded across every
  /// generation and changed the key in the middle must get the newest legacy
  /// key, so the migration list is ordered newest first.
  func testAsrKeychainMigratesTheNewestLegacyServiceFirst() {
    let oldest = ["com", "anker", "ankerRecorder", "asr"]
      .joined(separator: ".")
    XCTAssertEqual(
      AsrKeychainChannel.legacyServices,
      ["dev.d3200.bridge.asr", oldest],
      "the newest legacy service must be consulted before the oldest"
    )
    XCTAssertEqual(
      AsrKeychainChannel.service,
      "io.github.lionelsy.d3200bridge.asr"
    )
    XCTAssertEqual(
      Set(AsrKeychainChannel.legacyServices).count,
      AsrKeychainChannel.legacyServices.count,
      "a duplicate entry would read the same item twice"
    )
    XCTAssertFalse(
      AsrKeychainChannel.legacyServices.contains(AsrKeychainChannel.service),
      "the current service is not a legacy source"
    )
  }

  // MARK: - Localization resources

  private func runnerResourceURL(_ relativePath: String) -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // RunnerTests
      .deletingLastPathComponent() // macos
      .appendingPathComponent("Runner")
      .appendingPathComponent(relativePath)
  }

  /// The app bundle advertises both interface localizations so macOS picks
  /// English or Simplified Chinese for the main menu and the usage strings.
  func testTheMacOSBundleDeclaresBothLocalizations() throws {
    let data = try Data(contentsOf: runnerResourceURL("Info.plist"))
    let plist = try XCTUnwrap(
      PropertyListSerialization.propertyList(
        from: data,
        options: [],
        format: nil
      ) as? [String: Any],
      "the Runner Info.plist must be a dictionary"
    )
    let localizations = try XCTUnwrap(
      plist["CFBundleLocalizations"] as? [String],
      "Info.plist must declare CFBundleLocalizations"
    )
    XCTAssertTrue(localizations.contains("en"))
    XCTAssertTrue(localizations.contains("zh-Hans"))
    XCTAssertEqual(Set(localizations), ["en", "zh-Hans"])
  }

  /// The built app bundle must actually ship the Simplified Chinese
  /// localization directory compiled from the localized resources.
  func testTheMainBundleExposesSimplifiedChineseLocalization() {
    XCTAssertTrue(
      Bundle.main.localizations.contains("zh-Hans"),
      "Bundle.main.localizations must contain zh-Hans, got \(Bundle.main.localizations)"
    )
  }

  /// `zh-Hans.lproj/InfoPlist.strings` holds exactly the four usage
  /// descriptions and their Simplified Chinese copy.
  func testZhHansInfoPlistStringsHasExactlyFourKeys() throws {
    let data = try Data(
      contentsOf: runnerResourceURL("zh-Hans.lproj/InfoPlist.strings")
    )
    let table = try XCTUnwrap(
      PropertyListSerialization.propertyList(
        from: data,
        options: [],
        format: nil
      ) as? [String: String],
      "InfoPlist.strings must parse to a string dictionary"
    )
    let expectedKeys: Set<String> = [
      "NSBluetoothAlwaysUsageDescription",
      "NSBluetoothPeripheralUsageDescription",
      "NSLocalNetworkUsageDescription",
      "NSMicrophoneUsageDescription",
    ]
    XCTAssertEqual(table.count, 4)
    XCTAssertEqual(Set(table.keys), expectedKeys)
    for key in expectedKeys {
      XCTAssertFalse(table[key]?.isEmpty ?? true, "\(key) must have copy")
    }
    XCTAssertEqual(
      table["NSBluetoothAlwaysUsageDescription"],
      "D3200 Bridge 使用蓝牙查找并管理你的 soundcore Work 设备。"
    )
    XCTAssertEqual(
      table["NSBluetoothPeripheralUsageDescription"],
      table["NSBluetoothAlwaysUsageDescription"]
    )
    XCTAssertEqual(
      table["NSLocalNetworkUsageDescription"],
      "D3200 Bridge 会直接连接录音豆的 Wi-Fi 热点以导出录音。"
    )
    XCTAssertEqual(
      table["NSMicrophoneUsageDescription"],
      "用于检测虚拟麦克风是否真的在输出声音（readback watchdog）。"
    )
  }
}
