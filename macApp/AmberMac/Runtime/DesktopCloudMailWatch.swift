import Foundation

struct DesktopCloudMailWatchAnchor: Identifiable {
    let origin: DesktopMessageOriginRef
    let connection: DesktopCloudConnection
    let preview: String
    var id: DesktopMessageOriginRef { origin }

    init?(event: DesktopCloudDialogueEvent, connection: DesktopCloudConnection?) {
        guard let connection, !connection.deviceId.isEmpty, event.isUser,
              let origin = event.origin, origin.isValid, !origin.isLocalLedger else { return nil }
        self.origin = origin
        self.connection = connection
        preview = String(event.text.prefix(80))
    }
}

struct DesktopCloudMailWatchRequest: Encodable, Sendable {
    struct Filter: Encodable, Sendable {
        let from: String?
        let subject: String?
        let summary: String

        init?(from: String, subject: String) {
            let sender = from.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = subject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sender.isEmpty || !title.isEmpty,
                  sender.utf16.count <= 160, title.utf16.count <= 160 else { return nil }
            if !sender.isEmpty {
                let parts = sender.split(separator: "@", omittingEmptySubsequences: false)
                guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
                      !sender.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
            }
            self.from = sender.isEmpty ? nil : sender
            self.subject = title.isEmpty ? nil : title
            summary = [self.from.map { "来自 \($0)" }, self.subject.map { "主题含「\($0)」" }]
                .compactMap { $0 }.joined(separator: "，")
        }
    }

    let conversationId: String
    let originLedgerId: String
    let anchorEventId: String
    let pairedDeviceId: String
    let accountBinding: String
    let filter: Filter
    let durationHours: Int

    @MainActor
    init(anchor: DesktopCloudMailWatchAnchor, connection: DesktopCloudConnection?,
         consent: DesktopDeviceToolConsentStore, verifiedAccount: String, filter: Filter, durationHours: Int) throws {
        guard anchor.connection == connection else { throw DesktopCloudError.server("配对已变更，请重新选择原消息。") }
        guard consent.consentMap["mailWatch"] == true, !verifiedAccount.isEmpty,
              verifiedAccount == consent.gmailAccountBinding.lowercased() else {
            throw DesktopCloudError.server("请在云端设置中确认本机 Gmail 账号，并开启只读与后台跟进授权。")
        }
        guard (1...168).contains(durationHours) else { throw DesktopCloudError.server("邮件跟进时长须在 1 至 168 小时之间。") }
        conversationId = anchor.origin.conversationId
        originLedgerId = anchor.origin.originLedgerId
        anchorEventId = anchor.origin.eventId
        pairedDeviceId = anchor.connection.deviceId
        accountBinding = verifiedAccount
        self.filter = filter
        self.durationHours = durationHours
    }
}

extension DesktopCloudClient {
    func createMailWatch(_ request: DesktopCloudMailWatchRequest) async throws -> DesktopCloudMailWatchSummary {
        struct Response: Decodable { let mailWatch: DesktopCloudMailWatchSummary }
        let response = try await sendRawWithHeaders("POST", "/v2/proactive/mail-watches",
            rawBody: JSONEncoder().encode(request), singleAddress: true)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        let envelope: Response = try decode(response.data)
        return envelope.mailWatch
    }

    func revokeMailWatch(_ id: String) async throws {
        struct Response: Decodable { let revoked: Bool; let id: String }
        guard !id.isEmpty, id != ".", id != "..",
              let segment = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw DesktopCloudError.invalidResponse
        }
        let response: Response = try decode(await send("DELETE", "/v2/proactive/mail-watches/\(segment)"))
        guard response.revoked, response.id == id else { throw DesktopCloudError.invalidResponse }
    }
}
