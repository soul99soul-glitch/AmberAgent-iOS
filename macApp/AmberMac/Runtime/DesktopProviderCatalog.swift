import Foundation
import Observation

struct DesktopCatalogModel: Codable, Equatable, Identifiable, Sendable {
    var modelID: String
    var name: String
    var contextWindowTokens: Int?
    var maxOutputTokens: Int? = nil
    var supportsVision: Bool?
    var inputModalities: [String]? = nil
    var metadataLabel: String? = nil
    var supportedReasoningLevels: [String]? = nil
    var supportsToolCall: Bool? = nil
    var id: String { modelID }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? modelID : trimmed
    }

    var isCustomRoutingGroup: Bool {
        DesktopModelRouting.isCustomRoutingGroup(modelID: modelID)
    }

    var isRoutingGroup: Bool {
        DesktopModelRouting.isRoutingGroup(modelID: modelID, metadataLabel: metadataLabel)
    }

    var routingSortBucket: Int {
        if isCustomRoutingGroup { return 0 }
        if DesktopModelRouting.isAutoRoutingGroup(modelID: modelID) { return 1 }
        return 2
    }

    var sourceSubtitle: String? {
        guard let label = metadataLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
            return nil
        }
        let parts = label.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count >= 2, let tail = parts.last, !tail.isEmpty else { return nil }
        if tail.caseInsensitiveCompare("routing group") == .orderedSame {
            return isCustomRoutingGroup ? "自定义路由组" : "自动路由组"
        }
        return tail
    }

    var metadataBadgeSummary: String? {
        var parts: [String] = []
        if let source = sourceSubtitle {
            parts.append(source)
        }
        if let ctx = contextWindowTokens, ctx > 0 {
            parts.append("\(Self.formatTokenCount(ctx)) 上下文")
        }
        if let maxOut = maxOutputTokens, maxOut > 0 {
            parts.append("\(Self.formatTokenCount(maxOut)) 输出")
        }
        if supportsVision == true {
            parts.append("图片")
        }
        if inputModalities?.contains("video") == true { parts.append("视频") }
        if supportsToolCall == true { parts.append("工具") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func sortedForDisplay(_ models: [DesktopCatalogModel]) -> [DesktopCatalogModel] {
        models.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.routingSortBucket != rhs.element.routingSortBucket {
                    return lhs.element.routingSortBucket < rhs.element.routingSortBucket
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            let value = Double(count) / 1_000_000.0
            return value.rounded() == value ? "\(Int(value))M" : String(format: "%.1fM", value)
        }
        if count >= 1_000 {
            return "\(count / 1_000)K"
        }
        return "\(count)"
    }
}

@MainActor protocol DesktopModelCatalog {
    func catalogResult(for configuration: DesktopProviderConfiguration, apiKey: String) async throws -> (models: [DesktopCatalogModel], route: String?)
    func models(for configuration: DesktopProviderConfiguration, apiKey: String) async throws -> [DesktopCatalogModel]
    func testConnection(for configuration: DesktopProviderConfiguration, apiKey: String) async throws
}

extension DesktopModelCatalog {
    func catalogResult(for configuration: DesktopProviderConfiguration, apiKey: String) async throws -> (models: [DesktopCatalogModel], route: String?) {
        (try await models(for: configuration, apiKey: apiKey), nil)
    }
}

enum DesktopModelCatalogMerge {
    static func merge(_ incoming: [DesktopCatalogModel], into existing: [DesktopModelConfiguration]) -> [DesktopModelConfiguration] {
        var known = Set(existing.map(\.modelID))
        return existing + incoming.compactMap { item in
            guard known.insert(item.modelID).inserted else { return nil }
            return DesktopModelConfiguration(
                modelID: item.modelID,
                name: item.name,
                contextWindowTokens: item.contextWindowTokens,
                maxOutputTokens: item.maxOutputTokens,
                supportsVision: item.supportsVision,
                inputModalities: DesktopInputModality.parse(item.inputModalities),
                supportedReasoningLevels: DesktopThinkingPolicy.parseDeclaredLevels(item.supportedReasoningLevels, modelID: item.modelID),
                supportsToolCall: item.supportsToolCall
            )
        }
    }
}

@MainActor @Observable final class DesktopCatalogRequest {
    private(set) var isLoading = false
    private(set) var models: [DesktopCatalogModel] = []
    private(set) var status: String?
    private(set) var failed = false
    private(set) var isTestingConnection = false
    @ObservationIgnored private var token: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        token = nil; task?.cancel(); task = nil
        isLoading = false; models = []; status = nil; failed = false; isTestingConnection = false
    }

    func waitUntilIdle() async { await task?.value }

    func fetch(configuration: DesktopProviderConfiguration, apiKey: String, catalog: any DesktopModelCatalog, testOnly: Bool = false) {
        cancel()
        let request = UUID()
        token = request; isLoading = true; isTestingConnection = testOnly
        task = Task {
            defer { if token == request { isLoading = false; task = nil } }
            do {
                if testOnly {
                    try await catalog.testConnection(for: configuration, apiKey: apiKey)
                    guard token == request else { return }
                    status = "模型已完成最小生成请求。"
                } else {
                    let response = try await catalog.catalogResult(for: configuration, apiKey: apiKey)
                    let result = DesktopCatalogModel.sortedForDisplay(response.models)
                    guard token == request else { return }
                    models = result
                    let groupCount = result.filter(\.isRoutingGroup).count
                    if let route = response.route {
                        status = "已通过\(route)同步 \(result.count) 个模型。"
                    } else if result.isEmpty {
                        status = "服务商未返回模型，可继续手填模型 ID。"
                    } else if groupCount > 0 {
                        status = "已获取 \(result.count) 个模型（含 \(groupCount) 个路由分组），选择添加后保存。"
                    } else {
                        status = "已获取 \(result.count) 个模型，选择添加后保存。"
                    }
                }
            } catch is CancellationError {
            } catch {
                guard token == request else { return }
                failed = true
                let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !key.isEmpty && error.localizedDescription.contains(key) {
                    status = "请求失败，请核对地址与凭证。"
                } else if let siwcError = error as? DesktopSIWCError {
                    status = siwcError.localizedDescription
                } else if let runtimeError = error as? DesktopRuntimeError {
                    status = runtimeError.localizedDescription
                } else {
                    status = "请求失败，请核对网络、协议、API 地址与凭证后重试。"
                }
            }
        }
    }
}

extension DesktopCatalogModel {
    static func magpieModels(_ data: Data) throws -> [DesktopCatalogModel] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["data"] as? [Any] else {
            throw DesktopRuntimeError.message("Magpie 未返回有效的模型列表。")
        }
        var seen = Set<String>()
        return sortedForDisplay(entries.compactMap { entry -> DesktopCatalogModel? in
            guard let row = entry as? [String: Any] else { return nil }
            func text(_ key: String) -> String? {
                guard let value = (row[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty else { return nil }
                return value
            }
            func count(_ key: String) -> Int? {
                guard let value = row[key] as? Int, value > 0, value <= Int32.max else { return nil }
                return value
            }
            guard let id = text("id"), seen.insert(id).inserted else { return nil }
            let label = text("magpie_label")
            let input = (row["modalities"] as? [String: Any])?["input"] as? [String] ?? row["input_modalities"] as? [String]
            let modalities = DesktopInputModality.parse(input)?.map(\.rawValue)
            let rawLevels = row["reasoning_levels"] as? [Any] ?? row["supported_reasoning_levels"] as? [Any]
            var levels = rawLevels?.compactMap { $0 as? String ?? ($0 as? [String: Any])?["effort"] as? String }
            if rawLevels == nil, let reasoning = row["reasoning"] as? Bool {
                levels = reasoning ? ["auto"] : []
            }
            return DesktopCatalogModel(modelID: id, name: text("display_name") ?? label ?? id,
                contextWindowTokens: count("context_length") ?? count("context_window") ?? count("max_input_tokens"),
                maxOutputTokens: count("max_output_tokens"), supportsVision: modalities?.contains("image"),
                inputModalities: modalities, metadataLabel: label, supportedReasoningLevels: levels,
                supportsToolCall: row["tool_call"] as? Bool)
        })
    }
}
