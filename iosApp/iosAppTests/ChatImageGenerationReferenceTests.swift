import XCTest
import ImageIO
@testable import iosApp
@preconcurrency import Shared

@MainActor
final class ChatImageGenerationReferenceTests: XCTestCase {
    func testGeneratedPreviewOnlyInRecentVisionRequests() async throws {
        let root = ChatGeneratedImageURL.generatedImageDirectory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        try XCTUnwrap(Data(base64Encoded: png)).write(to: file)
        let uri = IOSImageGenerationRepository.chatImageURLString(filePath: file.path)
        let original = assistantToolCall(input: "{}", output: [UIMessagePart.Image(url: uri, metadata: nil),
            UIMessagePart.Text(text: #"{"files":[{"url":"\#(uri)"}]}"#, metadata: nil)])
        func output(_ message: UIMessage) throws -> [UIMessagePart] {
            try XCTUnwrap((message.parts.first as? UIMessagePart.Tool)?.output)
        }
        let first = userMessage(text: "a", imageURL: "data:image/png;base64,QUJD")
        let second = userMessage(text: "b", imageURL: "data:image/png;base64,REVG")
        let input = #"{"prompt":"edit","reference_images":["all_attached",{"source":"history:2","label":"style"},"latest_generated"]}"#
        let expanded = try ChatImageGenerationReference.enrichToolInput(input, messages: [first,second,original]).get()
        let request = try IOSImageGenerationRepository.shared.toolRequest(from: expanded, modelId: "qwen-image-3.5")
        XCTAssertEqual(request.references.map(\.source), ["data:image/png;base64,REVG","data:image/png;base64,QUJD",uri])
        XCTAssertEqual(request.references[1].label, "style")
        func chatModel(_ inputs: [Modality]) -> Model {
            Model(modelId: "gpt-4o", displayName: "Fixture", id: KotlinUuid.companion.random(),
                  type: .chat, customHeaders: [], customBodies: [], inputModalities: inputs, outputModalities: [.text],
                  abilities: [.tool], tools: [], contextWindowTokens: nil, providerOverwrite: nil)
        }
        let projected = try await OutboundMedia.generatedImages([original], model: chatModel([.text, .image]))
        let preview = try XCTUnwrap(try output(projected[0]).compactMap { $0 as? UIMessagePart.Image }.first)
        XCTAssertTrue(preview.url.hasPrefix("data:image/jpeg;base64,"))
        let bytes = try XCTUnwrap(Data(base64Encoded: String(preview.url.dropFirst("data:image/jpeg;base64,".count))))
        XCTAssertLessThanOrEqual(bytes.count, 512 * 1024)
        let decoder = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
        let plain = try await OutboundMedia.generatedImages([original], model: chatModel([.text]))
        XCTAssertFalse(try output(plain[0]).contains { $0 is UIMessagePart.Image })
        XCTAssertTrue((try output(plain[0]).first as? UIMessagePart.Text)?.text.contains("不支持看图") == true)
        let old = try await OutboundMedia.generatedImages([original,first,second], vision: true)
        XCTAssertFalse(try output(old[0]).contains { $0 is UIMessagePart.Image })
        XCTAssertEqual((try output(original).first as? UIMessagePart.Image)?.url, uri)
    }

    func testDefaultAndExplicitImageModelUseTheSameProviderOverride() throws {
        let mutations = IosSettingsMutations.shared
        let container = mutations.buildBlankOpenAIProvider(name: "Container", apiKey: "unused", baseUrl: "https://a.test/v1")
        let google = mutations.buildGoogleProvider(name: "Override", apiKey: "fixture-b", baseUrl: "https://b.test/v1beta",
            modelName: "Other", modelId: "other")
        let model = Model(modelId: "image-override-test", displayName: "Image", id: KotlinUuid.companion.random(),
            type: .image, customHeaders: [], customBodies: [], inputModalities: [.text], outputModalities: [.image],
            abilities: [], tools: [], contextWindowTokens: nil, providerOverwrite: google)
        container.models = [model]
        let settings = mutations.setImageGenerationModelId(
            settings: mutations.addProvider(settings: IosSettingsDefaults.shared.defaultSeededSettings(), provider: container),
            modelId: model.id.description())
        let selected = try ImageModelChoice.select(model.modelId, from: ImageModelChoice.available(in: settings))
        for choice in [selected, try XCTUnwrap(ImageModelChoice.defaultChoice(in: settings))] {
            XCTAssertTrue(choice.google)
            XCTAssertEqual(choice.baseURL, "https://b.test/v1beta")
            XCTAssertEqual(choice.key, "fixture-b")
        }
        func assertUnavailable() {
            XCTAssertNil(ImageModelChoice.defaultChoice(in: settings))
            XCTAssertFalse(ImageModelChoice.available(in: settings).contains { $0.id == model.modelId })
        }
        google.enabled = false
        assertUnavailable()
        google.enabled = true
        google.vertexAI = true
        assertUnavailable()
        google.vertexAI = false
        google.authMode = .antigravityOauth
        assertUnavailable()
        google.authMode = .apiKey
        google.apiKey = " "
        assertUnavailable()
        google.apiKey = "fixture-b"
        google.baseUrl = "not a URL"
        assertUnavailable()
    }

    func testDisabledImageProviderIsNotExposedAndRejectsAlreadyIssuedCall() async throws {
        let defaults = UserDefaults(suiteName: "DisabledImageProvider-\(UUID().uuidString)")!
        let store = IOSSharedSettingsStore(userDefaults: defaults)
        let chat = store.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Chat", apiKey: "test-key", baseUrl: "https://example.test/v1",
            modelName: "Chat", modelId: "gpt-4o"
        ))
        store.setCurrentChatModelId(try XCTUnwrap(chat.models.first).id.description())
        let imageProvider = store.addProvider(IosSettingsMutations.shared.buildBlankOpenAIProvider(
            name: "Image", apiKey: "test-key", baseUrl: "https://example.test/v1"
        ))
        let updated = store.upsertProviderImageModel(
            providerId: imageProvider.id.description(), modelId: "gpt-image-2", displayName: "Image"
        )
        store.setImageGenerationModelId(try XCTUnwrap(updated?.models.first).id.description())
        defer {
            _ = store.removeProvider(providerId: imageProvider.id.description())
            _ = store.updateProviderApiKey(providerId: chat.id.description(), apiKey: "")
        }
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: store,
            autoGenerateResponses: false
        )
        _ = viewModel.textGenerationParamsForTesting()
        XCTAssertTrue(ImageModelChoice.available(in: store.snapshot).contains { $0.id == "gpt-image-2" })
        XCTAssertTrue(viewModel.toolExposureBridgeForTesting()?.fullToolDeclarations().contains { $0.name == "generate_image" } == true)
        _ = store.updateProviderBasics(providerId: imageProvider.id.description(), name: "Image", enabled: false)
        XCTAssertFalse(ImageModelChoice.available(in: store.snapshot).contains { $0.id == "gpt-image-2" })
        _ = viewModel.textGenerationParamsForTesting()
        XCTAssertFalse(viewModel.toolExposureBridgeForTesting()?.fullToolDeclarations().contains { $0.name == "generate_image" } == true)

        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: store,
            localToolExecutor: nil, searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )
        let message = assistantToolCall(input: #"{"prompt":"cat"}"#)
        let call = try XCTUnwrap(message.parts.compactMap { $0 as? UIMessagePart.Tool }.first)
        let result = await runtime.messagesByExecutingImageToolCall(call, in: [message])
        let output = try XCTUnwrap(result.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Tool }.first)
        XCTAssertTrue(output.output.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined().contains("已停用"))
    }

    func testWantsAttachedImageParsesBooleanAliases() {
        XCTAssertTrue(ChatImageGenerationReference.wantsAttachedImage(
            #"{"prompt":"x","use_attached_image":true}"#
        ))
        XCTAssertTrue(ChatImageGenerationReference.wantsAttachedImage(
            #"{"prompt":"x","use_reference_image":true}"#
        ))
        XCTAssertTrue(ChatImageGenerationReference.wantsAttachedImage(
            #"{"prompt":"x","source_image_url":"attached"}"#
        ))
        XCTAssertFalse(ChatImageGenerationReference.wantsAttachedImage(
            #"{"prompt":"x"}"#
        ))
        XCTAssertFalse(ChatImageGenerationReference.wantsAttachedImage(
            #"{"prompt":"x","use_attached_image":false}"#
        ))
    }

    func testLatestUserAttachedImageURLSkipsAssistantAndOlderUsers() {
        let messages = [
            userMessage(text: "old", imageURL: "data:image/png;base64,OLD"),
            assistantText("ok"),
            userMessage(text: "turn this realistic", imageURL: "data:image/png;base64,NEW"),
            assistantToolCall(input: #"{"prompt":"realistic version","use_attached_image":true}"#)
        ]

        XCTAssertEqual(
            ChatImageGenerationReference.latestUserAttachedImageURL(in: messages),
            "data:image/png;base64,NEW"
        )
    }

    func testEnrichInjectsSourceImageURLFromLatestUserAttachment() throws {
        let messages = [
            userMessage(text: "漫画改写实", imageURL: "data:image/png;base64,QUJD"),
            assistantToolCall(input: #"{"prompt":"photorealistic remake","use_attached_image":true}"#)
        ]

        let enriched = try ChatImageGenerationReference.enrichToolInput(
            #"{"prompt":"photorealistic remake","use_attached_image":true}"#,
            messages: messages
        ).get()
        let object = try jsonObject(enriched)

        XCTAssertEqual(object["prompt"] as? String, "photorealistic remake")
        XCTAssertEqual(object["use_attached_image"] as? Bool, true)
        XCTAssertEqual(object["source_image_url"] as? String, "data:image/png;base64,QUJD")
    }

    func testEnrichKeepsExplicitSourceImageURL() throws {
        let messages = [
            userMessage(text: "ignore me", imageURL: "data:image/png;base64,USER"),
            assistantToolCall(input: #"{"prompt":"edit","source_image_url":"amber-image-generation://image-generation/a.png"}"#)
        ]

        let enriched = try ChatImageGenerationReference.enrichToolInput(
            #"{"prompt":"edit","source_image_url":"amber-image-generation://image-generation/a.png"}"#,
            messages: messages
        ).get()
        let object = try jsonObject(enriched)

        XCTAssertEqual(
            object["source_image_url"] as? String,
            "amber-image-generation://image-generation/a.png"
        )
    }

    func testEnrichFailsWhenAttachedImageRequestedButMissing() {
        let result = ChatImageGenerationReference.enrichToolInput(
            #"{"prompt":"photorealistic","use_attached_image":true}"#,
            messages: [userMessage(text: "no image")]
        )

        XCTAssertEqual(result, .failure(.attachedImageRequestedButMissing))
    }

    func testEnrichIsNoOpWithoutReferenceIntent() throws {
        let messages = [
            userMessage(text: "also has image", imageURL: "data:image/png;base64,QUJD")
        ]
        let input = #"{"prompt":"a cat","count":1}"#
        let enriched = try ChatImageGenerationReference.enrichToolInput(input, messages: messages).get()
        XCTAssertEqual(enriched, input)
    }

    func testImageGenerationRoutingPromptMentionsAttachedReference() {
        let prompt = ChatImageGenerationReference.routingGuidancePrompt
        XCTAssertTrue(prompt.contains("use_attached_image"))
        XCTAssertTrue(prompt.contains("generate_image"))
        XCTAssertTrue(
            prompt.localizedCaseInsensitiveContains("reference")
                || prompt.localizedCaseInsensitiveContains("attached")
        )
    }

    func testExecNestedWhitelistExcludesGenerateImage() {
        XCTAssertTrue(ChatToolRuntime.execNestedToolExclusions.contains("generate_image"))
        let whitelist = ChatToolRuntime.execNestedToolWhitelist(
            visibleToolNames: ["generate_image", "search_web", "exec"]
        )
        XCTAssertFalse(whitelist.contains("generate_image"))
        XCTAssertTrue(whitelist.contains("search_web"))
        XCTAssertFalse(whitelist.contains("exec"))
    }

    private func userMessage(text: String, imageURL: String? = nil) -> UIMessage {
        var parts: [UIMessagePart] = [UIMessagePart.Text(text: text, metadata: nil)]
        if let imageURL {
            parts.append(UIMessagePart.Image(url: imageURL, metadata: nil))
        }
        return UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.user,
            parts: parts,
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    private func assistantText(_ text: String) -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [UIMessagePart.Text(text: text, metadata: nil)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    private func assistantToolCall(input: String, output: [UIMessagePart] = []) -> UIMessage {
        UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [
                UIMessagePart.Tool(
                    toolCallId: "img-\(UUID().uuidString)",
                    toolName: "generate_image",
                    input: input,
                    output: output,
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                )
            ],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    private func jsonObject(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
