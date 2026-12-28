import Foundation

extension MacGatewayClient {
    private static let dialogueHeaders = [
        "X-Amber-Dialogue-Version": "1",
        MacGatewayMessageReactionConstants.featuresHeader: MacGatewayMessageReactionConstants.defaultFeaturesHeaderValue,
    ]

    private var deliveryDialogueHeaders: [String: String] {
        var headers = Self.dialogueHeaders
        if supportsCollabDelivery {
            headers[MacGatewayMessageReactionConstants.featuresHeader, default: ""] += "," + IOSCollabDelivery.advertised
        }
        return headers
    }

    private static let dialoguePathAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]")
        return allowed
    }()

    private static func encodeDialoguePathSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: dialoguePathAllowed) ?? segment
    }

    private static func isInvalidRequestResponse(_ response: MacGatewayRawResponse) -> Bool {
        if response.errorCode?.lowercased() == "invalid_request" {
            return true
        }
        guard let body = String(data: response.data, encoding: .utf8)?.lowercased() else {
            return false
        }
        return body.contains("invalid_request") || body.contains("unknown key")
    }

    private func decodeDialogueResponse(_ response: MacGatewayRawResponse) throws -> MacGatewayCloudDialogueReceipt {
        if (200..<300).contains(response.status) {
            return try decode(response.data)
        }
        let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode
        if message == "attachments_not_supported" { throw MacGatewayError.dialogueAttachmentsUnsupported }
        throw Self.mappedHTTPError(from: response)
    }

    private func sendDialogueWithLegacyFallback<Request: Encodable>(
        path: String,
        request: Request,
        legacyRequest: Request?,
        delegation: Bool = false,
        requiresAttachments: Bool = false
    ) async throws -> MacGatewayCloudDialogueReceipt {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let primaryData = try encoder.encode(request)
        let negotiated = delegation && supportsCollabDelivery
        var response = try await requestData("POST", path, bodyData: primaryData,
                                             headers: negotiated ? deliveryDialogueHeaders : Self.dialogueHeaders, slow: true)
        if !negotiated, let legacyRequest,
           response.status == 400,
           Self.isInvalidRequestResponse(response) {
            let legacyData = try encoder.encode(legacyRequest)
            response = try await requestData("POST", path, bodyData: legacyData, headers: Self.dialogueHeaders, slow: true)
        }
        if requiresAttachments, (200..<300).contains(response.status),
           !MacGatewayDialogueFeatureSupport.parse(response.headerValue(MacGatewayMessageReactionConstants.featuresHeader)).attachments {
            throw MacGatewayError.server(macGatewayL("连接未确认附件已接收。草稿已保留，请先核对发送结果。"))
        }
        return try decodeDialogueResponse(response)
    }

    /// `POST /v2/dialogue/messages`
    func postDialogueMessage(_ request: MacGatewayCloudDialogueInputRequest, delegation: Bool = false) async throws -> MacGatewayCloudDialogueReceipt {
        if let validationError = request.validationError {
            throw MacGatewayError.server(validationError)
        }
        if request.attachments?.isEmpty == false { try await requireDialogueAttachments() }
        // An automatic handoff must never fall back to an unscoped cloud conversation.
        let legacyRequest: MacGatewayCloudDialogueInputRequest? = request.conversationId != nil
            && !request.requestId.hasPrefix(IOSChatCloudContinuation.requestPrefix)
            && request.replyTo == nil && (request.attachments ?? []).isEmpty
            ? MacGatewayCloudDialogueInputRequest(requestId: request.requestId, text: request.text, conversationId: nil)
            : nil
        return try await sendDialogueWithLegacyFallback(
            path: "/v2/dialogue/messages",
            request: request,
            legacyRequest: legacyRequest,
            delegation: delegation,
            requiresAttachments: request.attachments?.isEmpty == false
        )
    }

    /// `POST /v2/work-items/{id}/inputs`
    func postWorkItemInput(workItemId: String, _ request: MacGatewayCloudDialogueInputRequest, delegation: Bool = false) async throws -> MacGatewayCloudDialogueReceipt {
        if let validationError = request.validationError {
            throw MacGatewayError.server(validationError)
        }
        if request.attachments?.isEmpty == false { try await requireDialogueAttachments() }
        let encodedId = Self.encodeDialoguePathSegment(workItemId)
        let legacyRequest: MacGatewayCloudDialogueInputRequest? = request.conversationId != nil && request.replyTo == nil && (request.attachments ?? []).isEmpty
            ? MacGatewayCloudDialogueInputRequest(requestId: request.requestId, text: request.text, conversationId: nil)
            : nil
        return try await sendDialogueWithLegacyFallback(
            path: "/v2/work-items/\(encodedId)/inputs",
            request: request,
            legacyRequest: legacyRequest,
            delegation: delegation,
            requiresAttachments: request.attachments?.isEmpty == false
        )
    }

    /// `POST /v2/work-items/{id}/stop`
    func stopWorkItem(
        workItemId: String,
        requestId: String = UUID().uuidString.lowercased(),
        conversationId: String? = nil
    ) async throws -> MacGatewayCloudDialogueReceipt {
        let stopRequest = MacGatewayCloudDialogueStopRequest(
            requestId: requestId,
            conversationId: conversationId
        )
        if let validationError = stopRequest.validationError {
            throw MacGatewayError.server(validationError)
        }
        let encodedId = Self.encodeDialoguePathSegment(workItemId)
        let legacyRequest: MacGatewayCloudDialogueStopRequest? = stopRequest.conversationId != nil
            ? MacGatewayCloudDialogueStopRequest(requestId: stopRequest.requestId, conversationId: nil)
            : nil
        return try await sendDialogueWithLegacyFallback(
            path: "/v2/work-items/\(encodedId)/stop",
            request: stopRequest,
            legacyRequest: legacyRequest
        )
    }

    /// `GET /v2/dialogue/receipts/{requestId}`
    func dialogueReceipt(requestId: String) async throws -> MacGatewayCloudDialogueReceipt {
        guard MacGatewayCloudTaskRequest.isValidRequestId(requestId) else {
            throw MacGatewayError.server(IOSAppLocalization.string("请求 ID 格式无效", defaultValue: "请求 ID 格式无效"))
        }
        let encodedId = Self.encodeDialoguePathSegment(requestId)
        return try decode(await send("GET", "/v2/dialogue/receipts/\(encodedId)", headers: Self.dialogueHeaders))
    }

    /// `GET /v2/dialogue/events?after=0&limit=100`
    func dialogueEvents(after: Int64 = 0, limit: Int = 100) async throws -> MacGatewayCloudDialogueEventsPage {
        try await dialogueEventsWithFeatures(after: after, limit: limit).page
    }

    func requireDialogueAttachments() async throws {
        let response = try await requestData("GET", "/v2/dialogue/events?after=0&limit=1", headers: Self.dialogueHeaders)
        if response.status == 401 { throw MacGatewayError.unauthorized }
        if response.status == 404 { throw MacGatewayError.dialogueAttachmentsUnsupported }
        guard (200..<300).contains(response.status) else {
            throw Self.mappedHTTPError(from: response)
        }
        let support = MacGatewayDialogueFeatureSupport.parse(response.headerValue(MacGatewayMessageReactionConstants.featuresHeader))
        guard support.attachments else { throw MacGatewayError.dialogueAttachmentsUnsupported }
    }

    func dialogueEventsWithFeatures(
        after: Int64 = 0,
        limit: Int = 100,
        conversationId: String? = nil
    ) async throws -> (page: MacGatewayCloudDialogueEventsPage, features: MacGatewayDialogueFeatureSupport) {
        let clampedAfter = max(0, after)
        let clampedLimit = min(max(limit, 1), 100)
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "after", value: String(clampedAfter)),
            URLQueryItem(name: "limit", value: String(clampedLimit)),
        ]
        if let conversationId {
            query.queryItems?.append(URLQueryItem(name: "conversationId", value: conversationId))
        }
        let encodedQuery = (query.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        let response = try await requestData(
            "GET",
            "/v2/dialogue/events?\(encodedQuery)",
            headers: deliveryDialogueHeaders
        )
        let features = MacGatewayDialogueFeatureSupport.parse(
            response.headerValue(MacGatewayMessageReactionConstants.featuresHeader)
        )
        if (200..<300).contains(response.status) {
            let page: MacGatewayCloudDialogueEventsPage = try decode(response.data)
            return (page, features)
        }
        throw Self.mappedHTTPError(from: response)
    }

    /// `PUT /v2/dialogue/messages/{eventId}/reaction` — handles 200 (applied/replayed/unchanged)
    /// and 409 (`reaction_conflict` + authoritative `current` state).
    func putDialogueReaction(
        target: MacGatewayMessageOriginRef,
        requestId: String = UUID().uuidString.lowercased(),
        baseSeq: Int64,
        emoji: String?
    ) async throws -> (result: MacGatewayCloudDialogueReactionResult, features: MacGatewayDialogueFeatureSupport) {
        guard target.isValid, !target.isLocalLedger else {
            throw MacGatewayError.server("invalid_reaction_target")
        }
        guard MacGatewayCloudTaskRequest.isValidRequestId(requestId) else {
            throw MacGatewayError.server(IOSAppLocalization.string("请求 ID 格式无效", defaultValue: "请求 ID 格式无效"))
        }
        let encodedId = Self.encodeDialoguePathSegment(target.eventId)
        let payload = MacGatewayCloudDialogueReactionRequest(
            conversationId: target.conversationId,
            originLedgerId: target.originLedgerId,
            requestId: requestId,
            baseSeq: max(0, baseSeq),
            emoji: emoji
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData = try encoder.encode(payload)
        let response = try await requestData(
            "PUT",
            "/v2/dialogue/messages/\(encodedId)/reaction",
            bodyData: bodyData,
            headers: Self.dialogueHeaders,
            slow: true
        )
        let features = MacGatewayDialogueFeatureSupport.parse(
            response.headerValue(MacGatewayMessageReactionConstants.featuresHeader)
        )
        if response.status == 409,
           let envelope = try? JSONDecoder().decode(MacGatewayCloudDialogueReactionConflictEnvelope.self, from: response.data),
           envelope.error == "reaction_conflict" {
            var converged = envelope.current
            converged.conflict = true
            return (converged, features)
        }
        if (200..<300).contains(response.status) {
            let decoded: MacGatewayCloudDialogueReactionResult = try decode(response.data)
            return (decoded, features)
        }
        throw Self.mappedHTTPError(from: response)
    }
}

// MARK: - Store State, Idempotency & Projection

