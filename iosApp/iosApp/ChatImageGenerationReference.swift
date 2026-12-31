import Foundation
@preconcurrency import Shared

/// Host-side reference-image binding for chat `generate_image`.
enum ChatImageGenerationReference {
    enum EnrichmentError: Equatable, LocalizedError {
        case attachedImageRequestedButMissing
        case invalidReference
        case tooManyReferences
        var errorDescription: String? {
            if self == .tooManyReferences { return "一次最多可引用 16 张图片，请减少后重试。" }
            return self == .invalidReference ? "参考图无效。请引用当前会话中的图片或公开 HTTPS 地址，不要粘贴 Base64。" : "找不到指定的参考图，请检查本会话的附图、生成图或角色参考设置。"
        }
    }

    /// System guidance injected when `generate_image` is available.
    static let routingGuidancePrompt = """
        Image-generation routing guidance for AmberAgent iOS:
        - When the user asks for a photographic, painted, illustrated, poster, wallpaper, concept-art, or character-art image, call `generate_image` exactly once instead of answering with SVG/HTML.
        - Preserve the user's subject, style, aspect-ratio cues, and language. Prefer a detailed prompt with subject, composition, lighting, mood, and visual style.
        - For edits, remakes, or style transfers of a user attachment, call `generate_image` with `use_attached_image=true` to pass the original pixels to the selected image model. Do not rely on a text-only redraw.
        - For multiple references, pass reference_images in order, e.g. [{"source":"attached:1","label":"subject"},{"source":"attached:2","label":"style"}]. Use all_attached for this message, history:1 for the most recent user image, persona only if enabled, latest_generated for a revision. Never paste base64.
        - Set aspect_ratio, resolution or a configured model only when needed. Inspect the returned preview if present. A receipt alone does not show pixels.
        - If an earlier generated chat image URL is already known, you may pass it as `source_image_url` instead.
        - If the request references named fiction/IP, avoid brittle prompt wording like "fan art of <character> from <franchise>". Use an original inspired depiction that keeps the user's requested vibe and recognizable high-level visual cues without asking for an exact copyrighted character, logo, actor, or celebrity likeness.
        - If `generate_image` fails, report the failure honestly and ask whether to retry or adjust the prompt. Do not substitute an SVG/code sketch as if image generation succeeded unless the user explicitly asks for a fallback sketch.
        """

    static func requestedModel(_ input: String) throws -> String? {
        guard let value = jsonObject(input)?["model"] else { return nil }
        guard let id = value as? String else { throw IOSImageGenerationError.invalidOptions("请填写生图模型 ID。") }
        return stringValue(id)
    }

    static let editHint = #"后续改图用 {"reference_images":["latest_generated"]}，latest_generated 指本批末张生成图，指定某张请传 files[].url，latest 指用户附图，改生成图勿同时设 use_attached_image: true。"#

    #if os(iOS)
    /// Only the original typed outputs establish provenance. The repository checks file
    /// availability at read time, so a deleted last image never selects an older one.
    @MainActor static func historyReference(_ tool: UIMessagePart.Tool) -> UIMessagePart.Tool? {
        guard tool.isExecuted, !tool.toolCallId.isEmpty,
              tool.approvalState is ToolApprovalState.Auto || tool.approvalState is ToolApprovalState.Approved else { return nil }
        let output = tool.output
        let urls = output.compactMap { ($0 as? UIMessagePart.Image)?.url }
        guard !urls.isEmpty, urls.allSatisfy({ raw in
            guard raw.hasPrefix(ChatGeneratedImageURL.scheme + "://image-generation/"),
                  let url = URL(string: raw), ["png", "jpg", "webp"].contains(url.pathExtension.lowercased()) else { return false }
            return IOSImageGenerationRepository.chatImageURLString(filePath: url.lastPathComponent) == raw
        }) else { return nil }
        let analysis = ChatToolOutputAnalysis(output: output)
        guard !analysis.indicatesFailure, analysis.imageFailureReason == nil else { return nil }
        if let status = analysis.firstJSONObject?["status"] as? String,
           !["ok", "success", "succeeded", "completed"].contains(status.lowercased()) { return nil }
        let receipt: [String: Any] = [
            "status": "ok", "source": "generate_image", "count": urls.count,
            "files": urls.map { ["url": $0] }, "edit_hint": editHint
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        var parts: [UIMessagePart] = urls.map { UIMessagePart.Image(url: $0, metadata: nil) }
        parts.append(UIMessagePart.Text(text: String(decoding: data, as: UTF8.self), metadata: nil))
        return PromptTranscript.shared.doCopyTool(tool: tool, input: "{}", output: parts)
    }
    #endif

    @MainActor static func result(_ record: IOSImageGenerationRecord, repository: IOSImageGenerationRepository) -> [UIMessagePart] {
        var output: [UIMessagePart] = record.files.map {
            UIMessagePart.Image(url: IOSImageGenerationRepository.chatImageURLString(filePath: $0.path), metadata: nil)
        }
        output.append(UIMessagePart.Text(text: repository.toolResultJSON(record: record), metadata: nil))
        return output
    }

    static func wantsAttachedImage(_ input: String) -> Bool {
        guard let object = jsonObject(input) else { return false }
        if boolValue(object["use_attached_image"]) { return true }
        if boolValue(object["use_reference_image"]) { return true }
        if boolValue(object["use_persona_reference"]) { return true }
        if let source = stringValue(object["source_image_url"])?.lowercased() {
            return source == "attached" || source == "latest" || source == "latest_user_image" || source == "persona"
        }
        return false
    }

    static func latestUserAttachedImageURL(in messages: [UIMessage]) -> String? {
        for message in messages.reversed() where message.role == MessageRole.user {
            let urls = message.parts.compactMap { part -> String? in
                guard let image = part as? UIMessagePart.Image else { return nil }
                let url = image.url.trimmingCharacters(in: .whitespacesAndNewlines)
                return url.isEmpty ? nil : url
            }
            if let url = urls.last {
                return url
            }
        }
        return nil
    }

    @MainActor
    static func enrichToolInput(
        _ input: String,
        messages: [UIMessage],
        personaReferenceURL: String? = nil
    ) -> Result<String, EnrichmentError> {
        guard let object = jsonObject(input) else {
            // Non-JSON prompt-only calls never request attached-image binding.
            return .success(input)
        }

        guard var refs = try? IOSImageReference.parse(object["reference_images"]) else { return .failure(.invalidReference) }
        let legacy = stringValue(object["source_image_url"]) ?? stringValue(object["image_url"])
        if let legacy { refs.append(.init(source: legacy)) }
        if boolValue(object["use_attached_image"]) || boolValue(object["use_reference_image"]) {
            refs.append(.init(source: "attached"))
        } else if boolValue(object["use_persona_reference"]) || (personaReferenceURL != nil && refs.isEmpty) {
            refs.append(.init(source: "persona"))
        }
        guard !refs.isEmpty else { return .success(input) }
        func persona() -> String? {
            if let personaReferenceURL { return personaReferenceURL }
            #if os(iOS)
            if AmberPersonaStore.shared.autoBindReferenceInImageGen { return AmberPersonaStore.shared.primaryReferenceDataURL() }
            #endif
            return nil
        }
        let users = messages.filter { $0.role == .user }
        func images(_ message: UIMessage) -> [String] {
            message.parts.compactMap { ($0 as? UIMessagePart.Image)?.url }
        }
        let current = users.last.map(images) ?? []
        let history = users.flatMap(images)
        let generated = messages.filter { $0.role == .assistant }.flatMap { $0.parts }.compactMap { $0 as? UIMessagePart.Tool }
            .filter { $0.toolName == "generate_image" }.flatMap { $0.output }.compactMap { ($0 as? UIMessagePart.Image)?.url }
        var resolved = [[String:String]]()
        for ref in refs {
            let key = ref.source.lowercased()
            let urls: [String]
            switch key {
            case "attached", "latest", "latest_user_image":
                urls = [history.last ?? persona()].compactMap { $0 }
            case "all_attached": urls = current
            case "persona": urls = [persona()].compactMap { $0 }
            case "latest_generated": urls = Array(generated.suffix(1))
            default:
                if key.hasPrefix("attached:") || key.hasPrefix("history:") {
                    let list = key.hasPrefix("attached:") ? current : Array(history.reversed())
                    guard let n = Int(key.drop(while: { $0 != ":" }).dropFirst()), n > 0, n <= list.count else {
                        return .failure(.attachedImageRequestedButMissing)
                    }
                    urls = [list[n - 1]]
                } else {
                    guard !key.hasPrefix("data:"),
                          key.hasPrefix("https://") || key.hasPrefix("amber-image-generation://") ||
                          key.hasPrefix("file://") || history.contains(ref.source) else { return .failure(.invalidReference) }
                    urls = [ref.source]
                }
            }
            guard !urls.isEmpty else { return .failure(.attachedImageRequestedButMissing) }
            for url in urls {
                if ref.label == nil && resolved.contains(where: { $0["source"] == url }) { continue }
                guard resolved.count < 16 else { return .failure(.tooManyReferences) }
                var row = ["source": url]
                row["label"] = ref.label
                resolved.append(row)
            }
        }
        var enriched = object
        enriched["source_image_url"] = resolved.count == 1 ? resolved[0]["source"] : nil
        enriched["image_url"] = nil
        if object["reference_images"] != nil || resolved.count > 1 { enriched["reference_images"] = resolved }
        guard JSONSerialization.isValidJSONObject(enriched),
              let data = try? JSONSerialization.data(
                withJSONObject: enriched,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: data, encoding: .utf8) else {
            return .failure(.attachedImageRequestedButMissing)
        }
        return .success(text)
    }

    private static func jsonObject(_ input: String) -> [String: Any]? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        default:
            return nil
        }
    }

    private static func boolValue(_ value: Any?) -> Bool {
        switch value {
        case let flag as Bool:
            return flag
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            default:
                return false
            }
        default:
            return false
        }
    }
}


#if os(iOS)
extension ImageModelChoice {
    private static func resolve(_ model: Model, in settings: Settings) -> Self? {
        guard model.type == .image,
              let provider = ChatProviderConfiguration.provider(for: model, providers: settings.providers),
              provider.enabled else { return nil }
        if let google = provider as? ProviderSetting.Google {
            guard google.authMode == .apiKey, !google.vertexAI else { return nil }
        } else {
            guard (provider as? ProviderSetting.OpenAI)?.authMode == .apiKey else { return nil }
        }
        let key = ChatProviderConfiguration.apiKey(of: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = ChatProviderConfiguration.baseURL(of: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ChatProviderConfiguration.issue(baseUrl: base, apiKey: key, modelId: model.modelId) == nil else { return nil }
        return Self(id: model.modelId, name: model.displayName, baseURL: base, key: key,
                    google: provider is ProviderSetting.Google)
    }

    static func defaultChoice(in settings: Settings) -> Self? {
        guard let model = settings.findModelById(uuid: settings.imageGenerationModelId) else { return nil }
        return resolve(model, in: settings)
    }

    static func available(in settings: Settings) -> [Self] {
        settings.providers.flatMap { provider in
            provider.models.compactMap { resolve($0, in: settings) }
        }
    }
}
#endif
