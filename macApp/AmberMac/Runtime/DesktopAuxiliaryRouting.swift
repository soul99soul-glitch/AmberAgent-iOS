import Foundation

@MainActor enum DesktopAuxiliaryRouting {
    static let maxLocalInlineMediaBytes = 15 * 1_024 * 1_024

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
        if let fallback = settings.configuredAuxiliaryModel(for: .vision) {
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
        let hasVideo = media.contains { $0.kind == .video }
        let hasAudio = media.contains { $0.kind == .audio }
        guard hasVideo || hasAudio else { return }
        guard let model = provider.selectedModel else {
            throw DesktopRuntimeError.message("请先在服务商设置中选择模型。")
        }

        // Layer A — Model declared input modalities
        if hasVideo && !model.supportsVideoInput {
            throw DesktopRuntimeError.message("当前模型未开启视频输入能力，请切换支持视频的模型，或在「编辑模型」中勾选视频。")
        }
        if hasAudio && !model.supportsAudioInput {
            throw DesktopRuntimeError.message("当前模型未开启音频输入能力，请切换支持音频的模型，或在「编辑模型」中勾选音频。")
        }

        // Layer B — Provider protocol transport capability
        switch provider.kind {
        case .claude:
            throw DesktopRuntimeError.message("当前 Claude 协议暂不支持原生视频/音频附件，请切换 Gemini 或支持该能力的模型。")
        case .responses:
            throw DesktopRuntimeError.message("当前 OpenAI Responses 协议暂不支持原生视频/音频附件，请关闭 Responses 模式（仅音频）或切换 Gemini 模型。")
        case .openAI:
            let wireId = model.modelID.split(separator: "/").last.map(String.init)?.lowercased() ?? model.modelID.lowercased()
            if provider.authMode == .codexOAuth || provider.authMode == .chatgptSiwc || wireId.hasPrefix("muse-spark") {
                throw DesktopRuntimeError.message("当前 OpenAI Responses 协议暂不支持原生视频/音频附件，请关闭 Responses 模式（仅音频）或切换 Gemini 模型。")
            }
            let host = URL(string: provider.baseURL)?.host?.lowercased() ?? ""
            if host == "api.openai.com" {
                if hasVideo {
                    throw DesktopRuntimeError.message("OpenAI 官方接口暂不支持直接发送视频文件，请切换 Gemini 等支持视频的模型。")
                }
                if hasAudio {
                    let unsupported = media.filter { $0.kind == .audio }.contains { doc in
                        let fmt = normalizedAudioFormat(mimeType: doc.mimeType, name: doc.name)
                        return fmt != "wav" && fmt != "mp3"
                    }
                    if unsupported {
                        throw DesktopRuntimeError.message("OpenAI 官方接口音频仅支持 MP3 / WAV 格式，请转换格式或切换 Gemini 模型。")
                    }
                }
            }
        case .gemini:
            break
        }
    }

    nonisolated static func normalizedAudioFormat(mimeType: String, name: String) -> String {
        let clean = mimeType.split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch clean {
        case "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave": return "wav"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/aac", "audio/x-aac": return "aac"
        case "audio/ogg", "audio/opus", "audio/vorbis": return "ogg"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/webm": return "webm"
        default: break
        }
        switch (name as NSString).pathExtension.lowercased() {
        case "wav", "wave": return "wav"
        case "mp3": return "mp3"
        case "m4a", "mp4": return "m4a"
        case "aac": return "aac"
        case "ogg", "oga", "opus": return "ogg"
        case "flac": return "flac"
        case "webm", "weba": return "webm"
        default: return "mp3"
        }
    }
}
