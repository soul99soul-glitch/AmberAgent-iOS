import Foundation

/// Cumulative snapshots can replace the entire prefix. Only completed JSONL batches publish.
enum GenUIStream {
    static func reduce(_ raw: String, id: String, message: String, streaming: Bool, succeeded: Bool,
                       limit: Int, allowLive: Bool) -> GenUIReducerStateDTO? {
        guard raw.utf8.count <= 65536 else { return nil }
        var lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if streaming { _ = lines.popLast() }
        var header: GenUIObject = [:]
        var buckets: [String: GenUIObject] = ["nodes": [:], "data": [:], "computed": [:], "live": [:]]
        var accepted: [GenUIObject] = []
        var sealed = false
        var live = false
        var failed = !succeeded
        for line in lines where !line.allSatisfy(\.isWhitespace) {
            guard line.utf8.count <= 16384, let entry = GenUIJSON.object(String(line)) else { failed = true; break }
            let seq = entry["seq"]?.intValue ?? accepted.count
            if seq >= 0, seq < accepted.count, entry == accepted[seq] { continue }
            guard seq == accepted.count, !sealed else { failed = true; break }
            switch entry["op"]?.stringValue {
            case "open" where accepted.isEmpty:
                header = entry
                live = entry["mode"] == .string("live")
                guard entry["v"] == .int(2), live ? allowLive : (entry["mode"] ?? .string("native")) == .string("native")
                else { failed = true; break }
            case "patch" where !accepted.isEmpty:
                guard let ops = entry["ops"]?.arrayValue, (1...32).contains(ops.count) else { failed = true; break }
                var next = buckets
                for op in ops {
                    guard let patch = op.objectValue, let path = patch["path"]?.stringValue else { failed = true; break }
                    let parts = path.components(separatedBy: "/")
                    guard parts.count == 3, parts[0].isEmpty, GenUIFormula.identifier(parts[2]),
                          next[parts[1]] != nil, (parts[1] == "live") == live,
                          !live || ["html","runtime"].contains(parts[2]) else { failed = true; break }
                    let bucket = parts[1], key = parts[2]
                    let old = next[bucket]?[key], value = patch["value"]
                    switch patch["op"]?.stringValue {
                    case "add" where value != nil && (bucket != "nodes" || old == nil),
                         "replace" where value != nil && old != nil && (bucket != "nodes" ||
                            old?.objectValue?["type"] == value?.objectValue?["type"]):
                        next[bucket]?[key] = value
                    case "remove" where old != nil && !live && path != "/nodes/root":
                        next[bucket]?[key] = nil
                    default: failed = true
                    }
                }
                if !failed { buckets = next }
            case "seal" where !accepted.isEmpty: sealed = true
            default: failed = true
            }
            if failed { break }
            accepted.append(entry)
        }
        let fallback = header["fallback"]?.stringValue ?? "界面暂不可用。"
        var compiler = GenUICompiler()
        compiler.open = streaming && !sealed
        if live {
            header["html"] = buckets["live"]?["html"]
            header["runtime"] = buckets["live"]?["runtime"]
        } else {
            for key in ["nodes","data","computed"] { header[key] = .object(buckets[key] ?? [:]) }
        }
        let publish = succeeded && ((streaming && !live) || (sealed && !failed))
        let snapshot = publish ? compiler.compile(header, id: id, message: message, tool: nil, live: live, limit: limit) : nil
        let complete = sealed && !failed && snapshot != nil
        return GenUIReducerStateDTO(lifecycle: complete ? "SEALED" : streaming ? "OPEN" : "FALLBACK",
            snapshot: snapshot, fallbackText: fallback, nextExpectedSeq: accepted.count, isSealed: complete,
            needsFullRebuild: failed && succeeded)
    }

    /// Cut at a complete property or array entry, never invent a missing value or node.
    static func toolPreview(_ tool: DesktopToolCall, message: String) -> GenUINativeSurface? {
        guard tool.name == GenUINativeSurface.renderNativeToolName, tool.genUiSurfaceJSON == nil,
              tool.status == .running || tool.status == .pending, tool.input.utf8.count <= 65536 else { return nil }
        var closers = [Character]()
        var quoted = false, escaped = false
        var suffix = ""
        var end = tool.input.startIndex
        for i in tool.input.indices {
            let c = tool.input[i]
            if escaped { escaped = false; continue }
            if quoted && c == "\\" { escaped = true; continue }
            if c == "\"" { quoted.toggle(); continue }
            if quoted { continue }
            if c == "{" || c == "[" { closers.append(c == "{" ? "}" : "]") }
            if c == "}" || c == "]" {
                guard closers.popLast() == c else { return nil }
                if closers.count <= 2 { end = tool.input.index(after: i); suffix = String(closers.reversed()) }
            } else if c == "," && closers.count == 1 {
                end = i
                suffix = "}"
            }
            if closers.count > 24 { return nil }
        }
        let prefix = String(tool.input[..<end]) + suffix
        guard var obj = GenUIJSON.object(prefix), obj["nodes"]?.arrayValue != nil else { return nil }
        if obj["data"] == nil { obj["data"] = .object([:]) }
        if obj["fallback"] == nil { obj["fallback"] = .string("正在生成…") }
        var compiler = GenUICompiler()
        compiler.open = true
        return compiler.compile(obj, id: "mac_native_" + tool.id, message: message, tool: tool.id)
    }
}

extension DesktopMessage {
    var genUIFencePrefix: String { "mac_fence_" + id.uuidString.prefix(8).lowercased() }

    /// Split canonical text only. Preserve unrelated metadata and all non-text parts verbatim.
    func publishingGenUIFence(allowLive: Bool) -> DesktopMessage? {
        guard !tools.contains(where: { $0.genUiSurfaceJSON != nil }),
              !parts.contains(where: { $0.genUiSurfaceJSON != nil || $0.tool?.genUiSurfaceJSON != nil }) else { return nil }
        var root: [String: Any]
        if let canonicalJSON {
            guard let json = try? JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8)) as? [String: Any] else { return nil }
            root = json
        } else {
            guard tools.isEmpty, images.isEmpty, videos.isEmpty, audios.isEmpty else { return nil }
            root = ["id": id.uuidString.lowercased(), "role":"assistant", "parts":[["type":"text","text":text]]]
        }
        guard let original = root["parts"] as? [[String: Any]] else { return nil }
        let key = GenUINativeSurface.metadataKey
        var result = [[String: Any]]()
        var published = false
        var index = 0
        for part in original {
            guard (part["metadata"] as? [String: Any])?[key] == nil,
                  !(part["output"] as? [[String: Any]] ?? []).contains(where: { ($0["metadata"] as? [String: Any])?[key] != nil })
            else { return nil }
            guard part["type"] as? String == "text", let raw = part["text"] as? String,
                  GenUIFenceSegmentParser.mayContainGenUIFence(raw) else { result.append(part); continue }
            let segments = GenUIFenceSegmentParser.parse(raw, isStreaming: false,
                surfaceIdPrefix: genUIFencePrefix + "_p\(index)", sourceMessageId: id.uuidString.lowercased())
            index += 1
            for (offset, segment) in segments.enumerated() {
                var entry = offset == 0 ? part : ["type":"text"]
                switch segment {
                case .surface(let surface, _):
                    entry["text"] = surface.fallback
                    if !published, !surface.isLiveMode || allowLive, let json = surface.toJSONString() {
                        var metadata = entry["metadata"] as? [String: Any] ?? [:]
                        metadata[key] = json
                        entry["metadata"] = metadata
                        published = true
                    }
                case .text(let s), .fallbackText(let s): entry["text"] = s
                case .loading: continue
                }
                result.append(entry)
            }
        }
        guard published else { return nil }
        root["parts"] = result
        guard let bytes = try? JSONSerialization.data(withJSONObject: root) else { return nil }
        var copy = self
        let raw = String(decoding: bytes, as: UTF8.self)
        copy.canonicalJSON = raw
        guard let projected = Self.parseCanonicalParts(from: raw, fallbackTools: tools) else { return nil }
        copy.parts = projected
        copy.text = projected.filter { $0.kind == .text }.compactMap(\.text).joined(separator: "\n\n")
        copy.estimatedTokens = nil
        return copy
    }
}

extension DesktopMessage {
    func streamingGenUIBlocks(_ blocks: [DesktopMessageDisplayBlock], active: [DesktopToolCall]) -> [DesktopMessageDisplayBlock] {
        guard state == .streaming, role == .assistant,
              !blocks.contains(where: { if case .genUiSurface = $0 { return true }; return false }) else { return blocks }
        var result = [DesktopMessageDisplayBlock]()
        var published = false
        var index = 0
        for block in blocks {
            guard case .text(let text) = block, GenUIFenceSegmentParser.mayContainGenUIFence(text) else {
                result.append(block)
                continue
            }
            let segments = GenUIFenceSegmentParser.parse(text, isStreaming: true,
                surfaceIdPrefix: genUIFencePrefix + "_p\(index)", sourceMessageId: id.uuidString.lowercased())
            index += 1
            for segment in segments {
                switch segment {
                case .text(let s), .fallbackText(let s): result.append(.text(s))
                case .surface(let surface, _):
                    if !published, !surface.isLiveMode, let raw = surface.toJSONString() {
                        result.append(.genUiSurface(surfaceJSON: raw, fallback: surface.fallback, toolCallID: nil))
                        published = true
                    }
                case .loading: break
                }
            }
        }
        if !published, let surface = active.lazy.compactMap({ tool -> GenUINativeSurface? in
            guard tool.name == GenUINativeSurface.renderNativeToolName else { return nil }
            var candidate = tool
            // Shared clips the display projection at 4,000 chars. Never join unrelated tool inputs.
            if tool.input.hasSuffix("\n…"), let canonicalJSON,
               let root = try? JSONSerialization.jsonObject(with: Data(canonicalJSON.utf8)) as? [String: Any],
               let parts = root["parts"] as? [[String: Any]],
               let match = parts.first(where: { $0["type"] as? String == "tool"
                   && $0["toolCallId"] as? String == tool.id && $0["toolName"] as? String == tool.name }),
               let raw = match["input"] as? String, raw.hasPrefix(tool.input.dropLast(2)) {
                candidate.input = raw
            }
            return GenUIStream.toolPreview(candidate, message: id.uuidString)
        }).first,
           let raw = surface.toJSONString() {
            result.append(.genUiSurface(surfaceJSON: raw, fallback: surface.fallback, toolCallID: surface.sourceToolCallId))
        }
        return result
    }
}
