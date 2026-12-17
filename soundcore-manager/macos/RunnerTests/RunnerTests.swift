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
}
