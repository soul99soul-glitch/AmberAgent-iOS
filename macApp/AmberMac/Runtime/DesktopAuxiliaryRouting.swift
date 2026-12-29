import Foundation

@MainActor enum DesktopAuxiliaryRouting {
    static let maxLocalInlineMediaBytes = OutboundMedia.maxBytes

    static func chatConfiguration(
        settings: DesktopSettings,
        hasImages: Bool,
        pendingMedia: [DesktopMessageAttachment] = []
    ) throws -> DesktopProviderConfiguration? {
        guard let selected = settings.selectedProvider else { return nil }
        let mediaItems = pendingMedia.filter { $0.kind == .video || $0.kind == .audio }
        if !mediaItems.isEmpty {
            let sizes = pendingMedia.filter { $0.kind == .video || $0.kind == .audio || $0.kind == .image }
                .compactMap(\.byteCount).filter { $0 > 0 }
            if let oversize = sizes.first(where: { $0 > maxLocalInlineMediaBytes }) {
                let mb = String(format: "%.1f", Double(oversize) / (1024.0 * 1024.0))
                throw DesktopRuntimeError.message("附件大小超过 15 MB 上限（当前 \(mb) MB），请压缩后再发送。")
            }
            let totalMediaBytes = sizes.reduce(0, +)
            if totalMediaBytes > maxLocalInlineMediaBytes {
                let mb = String(format: "%.1f", Double(totalMediaBytes) / (1024.0 * 1024.0))
                throw DesktopRuntimeError.message("单条消息媒体附件总大小超过 15 MB 上限（当前 \(mb) MB），请减少或压缩后再发送。")
            }
            try validateMediaCapabilities(media: mediaItems, provider: selected)
            if hasImages {
                // Mixed attachment AND rule: if message also contains images, image capability must pass too.
                if let model = selected.selectedModel, !model.supportsImageInput {
                    throw DesktopRuntimeError.message("当前模型未开启图片输入能力，请切换支持多模态的模型，或在模型设置中勾选图片。")
                }
            }
            return selected
        }
        guard hasImages else { return selected }
        if selected.selectedModel?.supportsVision == true || selected.selectedModel?.inputModalities?.contains(.image) == true {
            return selected
        }
        if settings.configuredAuxiliaryModel(for: .vision) != nil, let fallback = settings.configuration(for: .vision) {
            guard fallback.selectedModel?.supportsVision != false else {
                throw DesktopRuntimeError.message("视觉辅助模型被设为仅文本，请在模型设置中修改能力或选择支持图片的模型。")
            }
            return fallback
        }
        guard selected.selectedModel?.supportsVision != false,
              selected.selectedModel?.inputModalities.map({ $0.contains(.image) }) != false else {
            throw DesktopRuntimeError.message("当前模型仅支持文本，请选择支持图片的模型，或在辅助任务中指定视觉模型。")
        }
        return selected
    }

    static func validateMediaCapabilities(
        media: [DesktopMessageAttachment],
        provider: DesktopProviderConfiguration
    ) throws {
        try validateMediaCapabilities(hasVideo: media.contains { $0.kind == .video },
                                      hasAudio: media.contains { $0.kind == .audio }, provider: provider)
    }

    static func canSendAudioDirectly(_ provider: DesktopProviderConfiguration) -> Bool {
        (try? validateMediaCapabilities(hasVideo: false, hasAudio: true, provider: provider)) != nil
    }

    static func canSendVideoDirectly(_ provider: DesktopProviderConfiguration) -> Bool {
        (try? validateMediaCapabilities(hasVideo: true, hasAudio: false, provider: provider)) != nil
    }

    private static func validateMediaCapabilities(hasVideo: Bool, hasAudio: Bool, provider: DesktopProviderConfiguration) throws {
        guard hasVideo || hasAudio else { return }
        guard let model = provider.selectedModel else {
            throw DesktopRuntimeError.message("请先在服务商设置中选择模型。")
        }

        // Layer A — Model declared input modalities
        if hasVideo && !model.supportsVideoInput {
            throw DesktopRuntimeError.message("当前模型未开启视频输入能力，请切换支持视频的模型，或在「编辑模型」中勾选视频。")
        }
        if hasAudio && provider.authMode == .chatgptSiwc {
            throw DesktopRuntimeError.message(OutboundMedia.unsupportedAudio)
        }
        if hasAudio && !model.supportsAudioInput {
            throw DesktopRuntimeError.message("当前模型未开启音频输入能力，请切换支持音频的模型，或在「编辑模型」中勾选音频。")
        }

        // Layer B — Provider protocol transport capability
        switch provider.kind {
        case .claude:
            throw DesktopRuntimeError.message("当前 Claude 协议暂不支持原生视频/音频附件，请切换 Gemini 或支持该能力的模型。")
        case .responses, .gemini:
            break
        case .openAI:
            let wireId = model.modelID.split(separator: "/").last?.lowercased() ?? ""
            if hasVideo, provider.authMode != .codexOAuth, provider.authMode != .chatgptSiwc,
               !wireId.hasPrefix("muse-spark"), URL(string: provider.baseURL)?.host?.lowercased() == "api.openai.com" {
                throw DesktopRuntimeError.message("OpenAI 官方接口暂不支持直接发送视频，请开启 Responses 模式或切换 Gemini。")
            }
        }
    }
}
