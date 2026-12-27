import Foundation
import Observation

// Whole bindings preserve JSON types, including root arrays from device_list.
enum DesktopRecipeJSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), null
    case array([DesktopRecipeJSONValue]), object([String: DesktopRecipeJSONValue])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([Self].self) { self = .array(array) }
        else { self = .object(try value.decode([String: Self].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .string(let x): try value.encode(x)
        case .number(let x): try value.encode(x)
        case .bool(let x): try value.encode(x)
        case .null: try value.encodeNil()
        case .array(let x): try value.encode(x)
        case .object(let x): try value.encode(x)
        }
    }
}

struct DesktopRecipeInputType: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case string, number, boolean, object, array }
    let kind: Kind
    let defaultValue: DesktopRecipeJSONValue?
    var rawValue: String { kind.rawValue }
    static let string = Self(.string)
    static let number = Self(.number)
    static let boolean = Self(.boolean)
    static let object = Self(.object)
    static let array = Self(.array)

    init(_ kind: Kind, defaultValue: DesktopRecipeJSONValue? = nil) {
        self.kind = kind
        self.defaultValue = defaultValue
    }

    private enum CodingKeys: String, CodingKey { case type, `default` }
    init(from decoder: Decoder) throws {
        if let kind = try? decoder.singleValueContainer().decode(Kind.self) {
            self.init(kind)
        } else {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self.init(try fields.decode(Kind.self, forKey: .type),
                defaultValue: try fields.decodeIfPresent(DesktopRecipeJSONValue.self, forKey: .default))
        }
    }

    func encode(to encoder: Encoder) throws {
        if let defaultValue {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(kind, forKey: .type)
            try fields.encode(defaultValue, forKey: .default)
        } else {
            var value = encoder.singleValueContainer()
            try value.encode(kind)
        }
    }

    func accepts(_ value: DesktopRecipeJSONValue) -> Bool {
        switch (kind, value) {
        case (.string, .string), (.number, .number), (.boolean, .bool), (.object, .object), (.array, .array): true
        default: false
        }
    }
}

struct DesktopRecipeStep: Codable, Equatable, Sendable {
    enum ErrorPolicy: String, Codable, Sendable { case stop, `continue` }
    let id: String
    let tool: String
    let arguments: [String: DesktopRecipeJSONValue]
    var timeoutSeconds: Int? = nil
    var when: DesktopRecipeJSONValue? = nil
    var onError: ErrorPolicy? = nil
}

extension DesktopRecipeStep {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        tool = try fields.decode(String.self, forKey: .tool)
        arguments = try fields.decode([String: DesktopRecipeJSONValue].self, forKey: .arguments)
        timeoutSeconds = try fields.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
        // An explicit null is an invalid condition, never an unconditional write.
        when = fields.contains(.when) ? try fields.decode(DesktopRecipeJSONValue.self, forKey: .when) : nil
        onError = try fields.decodeIfPresent(ErrorPolicy.self, forKey: .onError)
    }
}

struct DesktopRecipeManifest: Codable, Equatable, Sendable {
    var schema = "amber.recipe.v1"
    let name: String
    let version: String
    let description: String
    let inputs: [String: DesktopRecipeInputType]
    let steps: [DesktopRecipeStep]
    let outputs: [String: DesktopRecipeJSONValue]

    var allowRemote: Bool? = nil

    var isV2: Bool { schema == "amber.recipe.v2" }

    func validated(registeredTools: Set<String>? = nil) throws {
        guard isV2 || schema == "amber.recipe.v1" else { throw recipeError("schema 须为 amber.recipe.v1 或 amber.recipe.v2。") }
        guard recipeName(name), !version.isEmpty, !version.contains(where: \.isWhitespace),
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw recipeError("name、version 或 description 无效。") }
        let limit = isV2 ? 24 : 8
        guard (1...limit).contains(steps.count) else { throw recipeError("Recipe 必须包含 1–\(limit) 个步骤。") }
        for (key, type) in inputs {
            guard memberName(key) else { throw recipeError("Recipe 输入名无效。") }
            guard isV2 || (type.defaultValue == nil && type.kind != .array && type.kind != .object) else {
                throw recipeError("结构化输入和默认值需要 amber.recipe.v2。")
            }
            if let value = type.defaultValue, !type.accepts(value) { throw recipeError("输入 \(key) 的默认值须为 \(type.rawValue)。") }
        }
        let inputNames = Set(inputs.keys)
        var seen = Set<String>()
        for step in steps {
            guard memberName(step.id), !seen.contains(step.id) else { throw recipeError("步骤 id 无效或重复：\(step.id)。") }
            guard !step.tool.isEmpty, !step.tool.contains(where: \.isWhitespace), !step.tool.contains("${"),
                  isV2 || (!step.tool.hasPrefix("recipe__") && step.when == nil && step.onError == nil) else {
                throw recipeError("步骤 \(step.id) 的工具名无效，或使用了仅 amber.recipe.v2 支持的功能。")
            }
            if let registeredTools, !registeredTools.contains(step.tool) { throw recipeError("步骤 \(step.id) 使用未注册工具：\(step.tool)。") }
            guard (1...600).contains(step.timeoutSeconds ?? 60) else { throw recipeError("步骤 \(step.id) 的 timeoutSeconds 须为 1–600。") }
            if isV2 {
                try DesktopRecipeBindings.validate(.object(step.arguments), inputs: inputNames, steps: seen)
                if let condition = step.when {
                    try DesktopRecipeBindings.validateCondition(condition, inputs: inputNames, steps: seen)
                }
            } else {
                for (key, value) in step.arguments {
                    try checkMalformed(value)
                    if let binding = binding(value) { try checkReference(binding, inputs: inputNames, steps: seen, location: "\(step.id).\(key)") }
                }
            }
            seen.insert(step.id)
        }
        for (name, value) in outputs {
            guard memberName(name) else { throw recipeError("Recipe 输出名无效。") }
            if isV2 {
                try DesktopRecipeBindings.validate(value, inputs: inputNames, steps: seen)
            } else {
                guard let binding = binding(value), case .step = binding else { throw recipeError("输出 \(name) 必须绑定 ${step.<id>.output.<field>}。") }
                try checkReference(binding, inputs: [], steps: seen, location: "outputs.\(name)")
            }
        }
    }

    func resolvedInputs(_ provided: [String: DesktopRecipeJSONValue]) throws -> [String: DesktopRecipeJSONValue] {
        guard Set(provided.keys).isSubset(of: inputs.keys) else { throw recipeError("Recipe 输入包含未声明字段。") }
        var result = provided
        for (key, type) in inputs {
            guard let value = provided[key] ?? type.defaultValue, type.accepts(value) else {
                throw recipeError("输入 \(key) 须为 \(type.rawValue)。")
            }
            result[key] = value
        }
        return result
    }

    func canonicalJSON() throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

struct DesktopInstalledRecipe: Identifiable, Equatable, Sendable {
    var id: String { manifest.name }
    let manifest: DesktopRecipeManifest
    let json: String
    let enabled: Bool
}
struct DesktopRecipeRunResult: Equatable, Sendable {
    let outputs: [String: DesktopRecipeJSONValue]
    let completedSteps: [String]
    let failedStep: String?
    let error: String?
    var skipped: [String] = []
    var errors: [String: String] = [:]
    var failure: DesktopBlockFailure? = nil
    var isFatal: Bool { failure != nil }
    var succeeded: Bool { error == nil }
    var status: String { succeeded ? (errors.isEmpty ? "success" : "partial") : "failed" }

    var jsonValue: DesktopRecipeJSONValue {
        .object([
            "ok": .bool(succeeded), "status": .string(status), "outputs": .object(outputs),
            "completed_steps": .array(completedSteps.map(DesktopRecipeJSONValue.string)),
            "skipped": .array(skipped.map(DesktopRecipeJSONValue.string)),
            "errors": .object(errors.mapValues(DesktopRecipeJSONValue.string)),
            "failed_step": failedStep.map(DesktopRecipeJSONValue.string) ?? .null,
            "error": error.map(DesktopRecipeJSONValue.string) ?? .null
        ])
    }
}

@MainActor @Observable
final class DesktopRecipeStore {
    private(set) var recipes: [DesktopInstalledRecipe] = []
    private(set) var loadError: String?
    @ObservationIgnored let directory: URL
    @ObservationIgnored var registeredTools: Set<String>
    @ObservationIgnored var currentTools: (@MainActor () -> Set<String>)?
    private var availableTools: Set<String> { currentTools?() ?? registeredTools }

    init(directory: URL, registeredTools: Set<String>) {
        self.directory = directory
        self.registeredTools = registeredTools
        do { try reload() } catch { loadError = error.localizedDescription }
    }
    func reload() throws {
        do {
            let root = directory.appendingPathComponent("recipes", isDirectory: true)
            let fm = FileManager.default
            let entries = fm.fileExists(atPath: root.path) ? try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) : []
            let loaded = try entries.filter { !$0.lastPathComponent.hasPrefix(".") }.compactMap { folder -> DesktopInstalledRecipe? in
                let url = folder.appendingPathComponent("recipe.json")
                guard fm.fileExists(atPath: url.path) else { return nil }
                let manifest = try JSONDecoder().decode(DesktopRecipeManifest.self, from: Data(contentsOf: url))
                try manifest.validated()
                guard manifest.name == folder.lastPathComponent else { throw recipeError("Recipe 目录名与 name 不一致。") }
                return DesktopInstalledRecipe(manifest: manifest, json: try manifest.canonicalJSON(), enabled: fm.fileExists(atPath: folder.appendingPathComponent(".enabled").path))
            }
            recipes = loaded.sorted { $0.id < $1.id }; loadError = nil
        } catch {
            let message = "无法读取 Recipe，原文件已保留：\(error.localizedDescription)"
            loadError = message; throw recipeError(message)
        }
    }
    @discardableResult
    func importRecipe(from url: URL) throws -> String {
        try ready()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 1_024 * 1_024 else { throw recipeError("请选择不超过 1 MB 的 recipe.json 文件。") }
        let data = try Data(contentsOf: url)
        guard data.count <= 1_024 * 1_024 else { throw recipeError("Recipe 超过 1 MB。") }
        let manifest = try JSONDecoder().decode(DesktopRecipeManifest.self, from: data)
        try manifest.validated(registeredTools: availableTools)
        let target = try folder(manifest.name)
        guard !FileManager.default.fileExists(atPath: target.path) else { throw recipeError("Recipe 已安装，请编辑现有版本。") }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let json = try manifest.canonicalJSON()
        do { try Data(json.utf8).write(to: target.appendingPathComponent("recipe.json"), options: .atomic) }
        catch { try? FileManager.default.removeItem(at: target); throw error }
        recipes.append(DesktopInstalledRecipe(manifest: manifest, json: json, enabled: false))
        recipes.sort { $0.id < $1.id }
        return manifest.name
    }
    func saveRecipe(name: String, json: String) throws {
        try ready()
        guard json.utf8.count <= 1_024 * 1_024 else { throw recipeError("Recipe 超过 1 MB。") }
        let manifest = try JSONDecoder().decode(DesktopRecipeManifest.self, from: Data(json.utf8))
        try manifest.validated(registeredTools: availableTools)
        guard manifest.name == name, let index = recipes.firstIndex(where: { $0.id == name }) else { throw recipeError("Recipe 不存在或编辑改变了 name。") }
        let canonical = try manifest.canonicalJSON()
        let dir = try folder(name)
        if canonical != recipes[index].json {
            try Data(recipes[index].json.utf8).write(to: dir.appendingPathComponent("previous.json"), options: .atomic)
        }
        try Data(canonical.utf8).write(to: dir.appendingPathComponent("recipe.json"), options: .atomic)
        recipes[index] = DesktopInstalledRecipe(manifest: manifest, json: canonical, enabled: recipes[index].enabled)
    }
    func rollbackRecipe(name: String) throws {
        let previous = try folder(name).appendingPathComponent("previous.json")
        guard FileManager.default.fileExists(atPath: previous.path) else {
            throw recipeError("尚无可回滚的 Recipe 版本。")
        }
        try saveRecipe(name: name, json: String(contentsOf: previous, encoding: .utf8))
    }

    func setEnabled(_ name: String, enabled: Bool) throws {
        try ready()
        guard let index = recipes.firstIndex(where: { $0.id == name }) else { throw recipeError("Recipe 不存在。") }
        if enabled { try recipes[index].manifest.validated(registeredTools: availableTools) }
        let marker = try folder(name).appendingPathComponent(".enabled")
        if enabled { try Data().write(to: marker, options: .atomic) }
        else if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
        let previous = recipes[index]
        recipes[index] = DesktopInstalledRecipe(manifest: previous.manifest, json: previous.json, enabled: enabled)
    }
    func deleteRecipe(name: String) throws {
        try ready()
        guard recipes.contains(where: { $0.id == name }) else { throw recipeError("Recipe 不存在。") }
        try FileManager.default.removeItem(at: try folder(name))
        recipes.removeAll { $0.id == name }
    }

    // The injected dispatcher retains its ordinary approval, tool scope and ledger checks.
    func run(name: String, inputs: [String: DesktopRecipeJSONValue],
        progress: (([DesktopTaskStep]) -> Void)? = nil,
        execute: @escaping @MainActor @Sendable (String, String) async throws -> String) async -> DesktopRecipeRunResult {
        var completed: [String] = [], skipped: [String] = [], errors: [String: String] = [:]
        var active: String?
        var plan = [DesktopTaskStep]()
        do {
            try ready()
            try Task.checkCancellation()
            guard let installed = recipes.first(where: { $0.id == name }), installed.enabled else {
                throw DesktopBlockFailure("Recipe 未安装或尚未启用。")
            }
            let manifest = installed.manifest
            do { try manifest.validated(registeredTools: availableTools) }
            catch { throw DesktopBlockFailure(error.localizedDescription) }
            var bindings = DesktopRecipeBindings(inputs: try manifest.resolvedInputs(inputs))
            if progress != nil {
                plan = manifest.steps.enumerated().map {
                    DesktopTaskStep(stepId: "r\($0.offset + 1)", title: DesktopHumanStatusPhrase.stepTitle($0.element.tool), status: "pending")
                }
            }
            for (index, step) in manifest.steps.enumerated() {
                active = step.id
                if progress != nil { plan[index].status = "running" }
                try Task.checkCancellation()
                if let condition = step.when, try !bindings.matches(condition) {
                    skipped.append(step.id)
                    if let progress { plan[index].status = "skipped"; progress(plan) }
                    bindings.outputs[step.id] = .null
                    continue
                }
                progress?(plan)
                let arguments = try step.arguments.mapValues { value in
                    try manifest.isV2 ? bindings.resolve(value) : resolveLegacy(value, bindings)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let json = String(decoding: try encoder.encode(arguments), as: UTF8.self)
                do {
                    let output = try await invoke(step, json: json, execute: execute)
                    bindings.outputs[step.id] = output
                    completed.append(step.id)
                } catch let error as DesktopRuntimeError where step.onError == .continue {
                    // Only a confirmed, ordinary tool failure can be skipped. Never catch
                    // ambiguous dispatch, missing permissions, timeouts or cancellation here.
                    errors[step.id] = error.localizedDescription
                    bindings.outputs[step.id] = .null
                }
                if let progress {
                    plan[index].status = errors[step.id] == nil ? "done" : "failed"
                    progress(plan)
                }
                try Task.checkCancellation()
            }
            active = nil
            let final = try manifest.outputs.mapValues { value in
                try manifest.isV2 ? bindings.resolve(value) : resolveLegacy(value, bindings)
            }
            return DesktopRecipeRunResult(outputs: final, completedSteps: completed, failedStep: nil, error: nil,
                skipped: skipped, errors: errors)
        } catch {
            if let progress, let index = plan.firstIndex(where: { $0.status == "running" }) {
                plan[index].status = "failed"
                progress(plan)
            }
            let failure: DesktopBlockFailure?
            if error is CancellationError { failure = DesktopBlockFailure("Recipe 已取消。") }
            else if let block = error as? DesktopBlockFailure { failure = block }
            else if error is DesktopMCPOutcomeUnknown { failure = DesktopBlockFailure(error.localizedDescription, kind: .unknown) }
            else { failure = nil }
            return DesktopRecipeRunResult(outputs: [:], completedSteps: completed, failedStep: active,
                error: failure?.localizedDescription ?? error.localizedDescription,
                skipped: skipped, errors: errors, failure: failure)
        }
    }

    private func invoke(_ step: DesktopRecipeStep, json: String,
        execute: @escaping @MainActor @Sendable (String, String) async throws -> String) async throws -> DesktopRecipeJSONValue {
        let output = try await withThrowingTaskGroup(of: String?.self, returning: String.self) { group in
            group.addTask {
                try Task.checkCancellation()
                return try await execute(step.tool, json)
            }
            group.addTask {
                do { try await Task.sleep(for: .seconds(step.timeoutSeconds ?? 60)) }
                catch is CancellationError { return nil }
                throw DesktopBlockFailure("步骤 \(step.id) 超时，已请求取消。", kind: .unknown)
            }
            defer { group.cancelAll() }
            // Cancellation of the timer must not hide an already confirmed primitive result.
            while let result = try await group.next() {
                if let result { return result }
            }
            throw CancellationError()
        }
        let value = (try? JSONDecoder().decode(DesktopRecipeJSONValue.self, from: Data(output.utf8))) ?? .string(output)
        if case .object(let fields) = value {
            let message = "步骤 \(step.id) 的工具返回失败：\(String(output.prefix(500)))"
            try DesktopBlockFailure.checkResult(fields, tool: step.tool, message: message)
            if step.tool == "device_call", fields["status"] == .string("failed") { throw recipeError(message) }
            if fields["ok"] == .bool(false) || fields["isError"] == .bool(true) { throw recipeError(message) }
        }
        return value
    }

    private func ready() throws { if let loadError { throw recipeError(loadError) } }
    private func folder(_ name: String) throws -> URL {
        guard recipeName(name) else { throw recipeError("Recipe name 无效。") }
        return directory.appendingPathComponent("recipes", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }
}

private enum DesktopRecipeBinding { case input(String), step(String, String) }
private func recipeError(_ value: String) -> DesktopRuntimeError { .message(value) }
private func memberName(_ value: String) -> Bool { value.range(of: "^[a-z][a-z0-9_]{0,31}$", options: .regularExpression) == value.startIndex..<value.endIndex }
private func recipeName(_ value: String) -> Bool { value.count >= 2 && memberName(value) }
private func binding(_ value: DesktopRecipeJSONValue) -> DesktopRecipeBinding? {
    guard case .string(let text) = value, text.hasPrefix("${"), text.hasSuffix("}") else { return nil }
    let parts = text.dropFirst(2).dropLast().split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    if parts.count == 2, parts[0] == "input", memberName(parts[1]) { return .input(parts[1]) }
    if parts.count == 4, parts[0] == "step", memberName(parts[1]), parts[2] == "output",
       parts[3].range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) == parts[3].startIndex..<parts[3].endIndex { return .step(parts[1], parts[3]) }
    return nil
}
private func checkMalformed(_ value: DesktopRecipeJSONValue) throws {
    switch value {
    case .string(let text): if text.hasPrefix("${"), binding(value) == nil { throw recipeError("绑定语法无效：\(text)。") }
    case .array(let values): for value in values { try checkMalformed(value) }
    case .object(let values): for value in values.values { try checkMalformed(value) }
    default: break
    }
}
private func checkReference(_ binding: DesktopRecipeBinding, inputs: Set<String>, steps: Set<String>, location: String) throws {
    switch binding {
    case .input(let name): guard inputs.contains(name) else { throw recipeError("\(location) 引用了未声明输入 \(name)。") }
    case .step(let id, _): guard steps.contains(id) else { throw recipeError("\(location) 引用了不存在或尚未完成的步骤 \(id)。") }
    }
}
private func resolveLegacy(_ value: DesktopRecipeJSONValue, _ bindings: DesktopRecipeBindings) throws -> DesktopRecipeJSONValue {
    guard let binding = binding(value) else { return value }
    switch binding {
    case .input(let name):
        guard let value = bindings.inputs[name] else { throw recipeError("缺少输入绑定 \(name)。") }
        return value
    case .step(let id, let field):
        guard case .object(let object) = bindings.outputs[id], let value = object[field] else {
            throw recipeError("步骤 \(id) 输出缺少 JSON 字段 \(field)。")
        }
        return value
    }
}
