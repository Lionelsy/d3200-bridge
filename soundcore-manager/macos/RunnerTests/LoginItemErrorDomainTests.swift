import Foundation
import XCTest
@testable import Soundcore_Manager

/// Pure mapping boundaries of the login-item error and status mappers. No
/// `SystemLoginItemService` instance is created and no system login item is
/// read or changed.
final class LoginItemErrorDomainTests: XCTestCase {
  // MARK: - Helpers

  private func error(
    domain: String = LoginItemErrorMapper.serviceManagementDomain,
    code: Int,
    description: String? = "operation failed"
  ) -> NSError {
    var userInfo: [String: Any] = [:]
    if let description {
      userInfo[NSLocalizedDescriptionKey] = description
    }
    return NSError(domain: domain, code: code, userInfo: userInfo)
  }

  // MARK: - Idempotent codes

  /// The idempotent ServiceManagement codes still map to an error state with
  /// the generic detail (domain and code); they are never reported as success
  /// or "not registered". Callers rely on `isIdempotent` to re-read status
  /// instead of displaying the error.
  func testServiceManagementIdempotentCodesStillMapToAnErrorState() {
    XCTAssertEqual(LoginItemErrorMapper.jobNotFound, 6)
    XCTAssertEqual(LoginItemErrorMapper.alreadyRegistered, 12)

    for code in [
      LoginItemErrorMapper.jobNotFound,
      LoginItemErrorMapper.alreadyRegistered,
    ] {
      let nsError = error(
        domain: LoginItemErrorMapper.serviceManagementDomain,
        code: code,
        description: "idempotent"
      )
      let state = LoginItemErrorMapper.state(for: nsError)

      XCTAssertEqual(state.status, .error, "code \(code)")
      XCTAssertNotEqual(state.status, .enabled, "code \(code)")
      XCTAssertNotEqual(state.status, .notRegistered, "code \(code)")
      let detail = state.detail ?? ""
      XCTAssertTrue(
        detail.contains(LoginItemErrorMapper.serviceManagementDomain),
        "code \(code): detail must name the domain"
      )
      XCTAssertTrue(
        detail.contains("\(code)"),
        "code \(code): detail must name the numeric code"
      )
      XCTAssertTrue(
        LoginItemErrorMapper.isIdempotent(nsError),
        "code \(code) must be reported as idempotent"
      )
    }
  }

  // MARK: - Exact domain match

  /// The ServiceManagement codes are meaningful only in the exact error
  /// domain. Case variants, trailing whitespace and prefixed domains fall
  /// through to the generic error instead of being reported as an invalid
  /// signature or a user denial, and are never idempotent.
  func testTheServiceManagementDomainMustMatchExactly() {
    let domains = [
      "smappserviceerrordomain",
      "SMAppServiceErrorDomain ",
      "com.example.SMAppServiceErrorDomain",
    ]
    let codes = [
      LoginItemErrorMapper.invalidSignature,
      LoginItemErrorMapper.launchDeniedByUser,
      LoginItemErrorMapper.alreadyRegistered,
    ]

    for domain in domains {
      for code in codes {
        let nsError = error(
          domain: domain,
          code: code,
          description: "foreign failure"
        )
        let state = LoginItemErrorMapper.state(for: nsError)

        XCTAssertEqual(state.status, .error, "\(domain) \(code)")
        let detail = state.detail ?? ""
        XCTAssertNotEqual(
          state.detail,
          LoginItemMessage.invalidSignature,
          "\(domain) \(code) must not map to the signature copy"
        )
        XCTAssertNotEqual(
          state.detail,
          LoginItemMessage.requiresApproval,
          "\(domain) \(code) must not map to the approval copy"
        )
        XCTAssertTrue(
          detail.contains(domain),
          "\(domain) \(code): detail must contain the supplied domain"
        )
        XCTAssertTrue(
          detail.contains("\(code)"),
          "\(domain) \(code): detail must contain the numeric code"
        )
        XCTAssertFalse(
          LoginItemErrorMapper.isIdempotent(nsError),
          "\(domain) \(code) must not be idempotent"
        )
      }
    }
  }

  // MARK: - Status detail

  /// Only the approval status carries an explanatory detail; unknown raw
  /// status values map to an error state with no detail.
  func testNonApprovalStatusesCarryNoDetail() {
    for raw in [4, -1, Int.max] {
      let state = LoginItemStateMapper.state(forRawValue: raw)
      XCTAssertEqual(state.status, .error, "raw value \(raw)")
      XCTAssertNil(state.detail, "raw value \(raw) must not carry a detail")
    }

    let approval = LoginItemStateMapper.state(forRawValue: 2)
    XCTAssertEqual(approval.status, .requiresApproval)
    XCTAssertNotNil(approval.detail)
  }
}
