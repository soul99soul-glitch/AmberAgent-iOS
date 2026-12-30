import Foundation
import Observation

enum IOSImageAspectRatio: String, CaseIterable, Codable, Identifiable {
    case square
    case landscape
    case portrait

    case fourThree = "4:3", threeFour = "3:4", threeTwo = "3:2", twoThree = "2:3"
    case fourFive = "4:5", fiveFour = "5:4", wide = "21:9"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .square: "1:1"
        case .landscape: "16:9"
        case .portrait: "9:16"
        default: rawValue
        }
    }

    var renderedAspectRatio: Double {
        let numbers = title.split(separator: ":").compactMap { Double($0) }
        return numbers[0] / numbers[1]
    }

    var apiAspect: IOSImageAspectRatio {
        if renderedAspectRatio > 1.25 { return .threeTwo }
        if renderedAspectRatio < 0.833 { return .twoThree }
        return .square
    }

    var apiSize: String {
        switch apiAspect {
        case .threeTwo: "1536x1024"
        case .twoThree: "1024x1536"
        default: "1024x1024"
        }
    }

    func qwenSize(resolution: String?) -> String {
        let longSide = resolution == nil || resolution == "1K" ? 1024 : 2048
        let ratio = renderedAspectRatio
        let shortSide = Int((Double(longSide) / max(ratio, 1 / ratio) / 8).rounded()) * 8
        return ratio >= 1 ? "\(longSide)x\(shortSide)" : "\(shortSide)x\(longSide)"
    }

    init(toolValue: String?) {
        let key = toolValue?.lowercased().filter { !$0.isWhitespace }
        self = Self.allCases.first { $0.title == key || $0.rawValue == key } ?? .square
    }
}

struct IOSImageReference: Equatable {
    var source: String
    var label: String?

    static func parse(_ value: Any?) throws -> [Self] {
        guard let value else { return [] }
        guard let rows = value as? [Any] else { throw IOSImageGenerationError.invalidImageData }
        return try rows.map { row in
            let object = row as? [String: Any]
            let raw = row as? String ?? object?["source"] as? String ?? object?["url"] as? String
            guard let source = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !source.isEmpty else {
                throw IOSImageGenerationError.invalidImageData
            }
            let label = ["label", "role", "description"].compactMap { object?[$0] as? String }.first
            return Self(source: source, label: label?.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

struct ImageModelChoice {
    var id: String
    var name: String
    var baseURL: String
    var key: String
    var google = false

    static func select(_ requested: String, from choices: [Self]) throws -> Self {
        func short(_ id: String) -> String {
            let leaf = id.components(separatedBy: "/").last ?? id
            let normalized = leaf.lowercased().filter { $0.isLetter || $0.isNumber }
            return normalized.hasPrefix("gemininanobanana") ? String(normalized.dropFirst(6)) : normalized
        }
        let exact = choices.filter { $0.id.caseInsensitiveCompare(requested) == .orderedSame }
        let target = short(requested)
        let matches = exact.isEmpty && !requested.contains("/") ? choices.filter {
            !target.isEmpty && (short($0.id) == target || short($0.name) == target)
        } : exact
        guard matches.count == 1, let selected = matches.first else {
            let available = choices.map(\.id).joined(separator: "、")
            let reason = matches.isEmpty ? "指定的生图模型不可用" : "生图模型名称不唯一"
            throw IOSImageGenerationError.invalidOptions("\(reason)。可用模型：\(available.isEmpty ? "无" : available)。")
        }
        return selected
    }
}

struct IOSImageGenerationRequest: Equatable {
    static func isQwenImage(_ id: String) -> Bool {
        let leaf = id.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "/").last
        return leaf?.lowercased().hasPrefix("qwen-image") == true
    }

    static func isGeminiImage(_ id: String) -> Bool {
        let leaf = id.lowercased().components(separatedBy: "/").last ?? ""
        return leaf.contains("nano-banana") || (leaf.hasPrefix("gemini-") && leaf.contains("-image"))
    }

    static func supportsImageField(model: String, baseURL: String) -> Bool {
        isQwenImage(model) || URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?
            .host?.lowercased().hasSuffix(".aliyuncs.com") == true
    }

    var prompt: String
    var model: String
    var aspectRatio: IOSImageAspectRatio
    var count: Int
    var style: String
    var source: String
    var sourceImageURL: String? = nil

    var referenceImages: [IOSImageReference] = []
    var resolution: String?
    var explicitAspect = true
    var googleNative = false

    var references: [IOSImageReference] {
        var result = referenceImages
        if let url = sourceImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !url.isEmpty, !result.contains(where: { $0.source == url }) {
            result.append(.init(source: url))
        }
        return result
    }

    var labeledPrompt: String {
        let labels = references.enumerated().compactMap { index, ref -> String? in
            guard let label = ref.label, !label.isEmpty else { return nil }
            return "[参考图\(index + 1): \(label)]"
        }
        return (labels + [effectivePrompt]).joined(separator: "\n")
    }

    var effectivePrompt: String {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStyle = style.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStyle.isEmpty else { return trimmedPrompt }
        return "\(trimmedPrompt)\nStyle: \(trimmedStyle)"
    }
}

struct IOSGeneratedImageFile: Codable, Identifiable, Equatable {
    var id: String
    var path: String
    var mimeType: String
}

struct IOSImageGenerationRecord: Codable, Identifiable, Equatable {
    var id: String
    var prompt: String
    var model: String
    var aspectRatio: IOSImageAspectRatio
    var count: Int
    var style: String
    var source: String
    var files: [IOSGeneratedImageFile]
    var createdAt: Int64
    var actualSize: String?
    var actualResolution: String?
    var actualAspectRatio: String?
}

enum IOSImageGenerationError: LocalizedError, Equatable {
    case missingPrompt
    case missingAPIKey
    case missingModel
    case invalidBaseURL
    case bailianWorkspaceRequired
    case invalidOptions(String)
    case invalidResponse
    case httpStatus(Int, String)
    case noImages(String?)
    case invalidImageData

    var errorDescription: String? {
        switch self {
        case .missingPrompt:
            "图片提示词不能为空。"
        case .missingAPIKey:
            "当前服务商没有 API Key，无法调用图片生成。"
        case .missingModel:
            "请先填写图片生成模型。"
        case .invalidBaseURL:
            "当前服务商 API 地址不是有效的 http/https URL。"
        case .bailianWorkspaceRequired:
            "千问生图需要百炼业务空间专属地址。请将服务商的 Base URL 改为 https://{业务空间ID}.{地域}.maas.aliyuncs.com/compatible-mode/v1，并使用该空间的 API Key。"
        case .invalidOptions(let reason): reason
        case .invalidResponse:
            "图片生成服务返回了无法解析的响应。"
        case .httpStatus(let status, let body):
            "图片生成失败：HTTP \(status)。\(body)"
        case .noImages(let reason):
            if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                "图片生成服务没有返回图片：\(reason)"
            } else {
                "图片生成服务没有返回图片。"
            }
        case .invalidImageData:
            "图片数据不是可保存的 base64 或公开 URL。"
        }
    }
}

// 图片生成的独立配置 store 已移除:生图模型改为在「默认模型 → 辅助任务 → 生图模型」
// (Settings.imageGenerationModelId)指定,apiKey/baseURL 从该模型所属 provider 解析。
// 本文件仅保留生成引擎(IOSImageGenerationRepository)共用的请求/记录/错误/比例类型。
