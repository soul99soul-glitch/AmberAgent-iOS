import Foundation
import XCTest
@testable import iosApp

final class IOSPolishGuardsTests: XCTestCase {
    func testMappedHTTPErrorUsesHumanReadableChineseFallbacksWithoutRawStatusCodes() {
        let serverError = MacGatewayClient.mappedHTTPError(
            from: MacGatewayClient.MacGatewayRawResponse(status: 503, data: Data())
        )
        if case .server(let message) = serverError {
            XCTAssertFalse(message.contains("HTTP "), "不应向用户暴露原始 HTTP 状态码: \(message)")
            XCTAssertTrue(message.contains("服务暂时不可用"), message)
        } else {
            XCTFail("Expected .server error, got \(serverError)")
        }

        let forbiddenError = MacGatewayClient.mappedHTTPError(
            from: MacGatewayClient.MacGatewayRawResponse(status: 403, data: Data())
        )
        if case .forbidden(let message) = forbiddenError {
            XCTAssertFalse(message.contains("HTTP "), message)
            XCTAssertTrue(message.contains("没有权限"), message)
        } else {
            XCTFail("Expected .forbidden error, got \(forbiddenError)")
        }

        let conflictError = MacGatewayClient.mappedHTTPError(
            from: MacGatewayClient.MacGatewayRawResponse(status: 409, data: Data())
        )
        if case .conflict(let message) = conflictError {
            XCTAssertFalse(message.contains("HTTP "), message)
            XCTAssertTrue(message.contains("更新"), message)
        } else {
            XCTFail("Expected .conflict error, got \(conflictError)")
        }

        let explicit = MacGatewayClient.mappedHTTPError(
            from: MacGatewayClient.MacGatewayRawResponse(
                status: 500,
                data: Data(#"{"error":"云端模型未配置"}"#.utf8)
            )
        )
        if case .server(let message) = explicit {
            XCTAssertEqual(message, "云端模型未配置")
        } else {
            XCTFail("Expected explicit .server error, got \(explicit)")
        }
    }

    func testGeminiProviderErrorsDoNotExposeRawHTTPStatusCodes() {
        let rateLimit = IOSGeminiError.httpStatus(429, "").localizedDescription
        XCTAssertFalse(rateLimit.contains("HTTP "), rateLimit)
        XCTAssertTrue(rateLimit.contains("频繁") || rateLimit.contains("额度"), rateLimit)

        let outage = IOSGeminiError.httpStatus(502, "").localizedDescription
        XCTAssertFalse(outage.contains("HTTP "), outage)
        XCTAssertTrue(outage.contains("暂时不可用"), outage)
    }

    func testSearchRedactorStripsCredentialsFromErrorPayloads() {
        let raw = #"{"error":"invalid api_key=sk-secret-1234567890abcdef and Bearer tok_9876543210"}"#
        let redacted = IOSCredentialRedactor.redactLogText(raw)
        XCTAssertFalse(redacted.contains("sk-secret-1234567890abcdef"), redacted)
        XCTAssertFalse(redacted.contains("tok_9876543210"), redacted)
        XCTAssertTrue(redacted.contains("[REDACTED]"), redacted)
    }
}
