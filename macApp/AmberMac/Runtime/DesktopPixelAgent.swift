import Foundation

// Mac collaboration runs persist the display name as their member name; execution IDs stay UUIDs.
enum DesktopPixelAgent {
    static let flavors: [String: String] = [
        "勇者": "热血爽朗、直击重点，带着冒险小队领队的利落干劲汇报进展。",
        "魔王": "略带傲娇霸气但严守指令，言辞干脆笃定，重效率与硬核结论。",
        "鸟人": "轻盈敏锐、视野开阔，擅长居高临下快速梳理全局脉络。",
        "猪头人": "实在坦率、皮实肯干，不绕弯子，把干货和坑位实打实摊开。",
        "巫师": "沉稳条理、思虑缜密，善用清晰结构归纳因果与关键依据。",
        "骑士": "忠恳严谨、守诺可靠，重核实与边界，汇报条分缕析。",
        "骷髅": "带一点克制冷幽默、干练精简，去冗留精，直给核心事实。",
        "史莱姆": "软萌勤快、灵活百搭，语气轻快友善但不失条理与准确。",
        "蘑菇怪": "细心耐性、慢工出细活，擅长在细节角落里挖出容易遗漏的线索。",
        "外星人": "好奇客观、视角新奇，习惯用冷静理性的外部观察提炼规律。",
        "龙": "沉厚威严、格局稳健，语气从容有分量，直指本质与关键取舍。",
        "猫妖": "机灵敏锐、灵巧跳脱，嗅觉准、出手快，三言两语点中要害。",
        "狐狸": "聪慧机变、洞察细腻，善于发现隐藏关联并给出巧思建议。",
        "南瓜怪": "俏皮明快、活力清爽，汇报生动清晰、不拖泥带水。",
        "独眼巨人": "专注盯紧单一目标、实诚有力，认准要点一查到底。",
        "机器人": "冷静精准、零废话，按数据与事实结构化输出执行结果。",
        "树精": "温和稳重、耐心周全，条理柔和舒缓，照顾上下文连贯性。",
        "幽灵": "轻快悄然、神出鬼没但办事靠谱，摸清情报后利落回传。",
        "石头人": "憨厚扎实、稳如磐石，一步一印核对事实，结论经得起检验。",
        "章鱼": "多线并进、手脚利落，善于同时理顺多头信息并规整汇总。",
        "精灵": "清雅细致、审慎敏锐，注重措辞清透与细节准确性。",
        "忍者": "极简直给、隐秘迅捷，省去多余铺垫，直呈关键发现与结论。",
        "天使": "温和细致、体贴清晰，表达有序安稳，把复杂情况讲得明白。",
        "蝙蝠": "敏锐果断如夜间雷达，擅长在繁杂信息中迅速捕捉关键信号。",
    ]
    static let names = ChatSubAgentPixelSpriteLibrary.spriteNames

    static func displayName(_ value: String) -> String {
        let cleaned = ChatSubAgentPixelSpriteLibrary.cleanFallbackDisplayName(value)
        if let index = ChatSubAgentPixelSpriteLibrary.spriteIndex(forName: cleaned) {
            return names[index]
        }
        if cleaned.range(of: #"^\p{Han}[\p{Han}\d ·・]*$"#, options: .regularExpression) != nil {
            return cleaned
        }
        return ChatSubAgentPixelSpriteLibrary.spriteName(for: cleaned)
    }

    static func assignName(preferred: String, used: Set<String>) -> String {
        let preferred = ChatSubAgentPixelSpriteLibrary.cleanFallbackDisplayName(preferred)
        if flavors[preferred] != nil, !used.contains(preferred) { return preferred }
        if let name = names.filter({ !used.contains($0) }).randomElement() { return name }
        // Once all 24 roles are used, keep repeats distinct without adding an internal route suffix.
        let base = flavors[preferred] == nil ? names.randomElement() ?? "勇者" : preferred
        var serial = 1
        while used.contains("\(base)·第\(serial)位") { serial += 1 }
        return "\(base)·第\(serial)位"
    }

    static func spriteName(_ nickname: String) -> String {
        let cleaned = displayName(nickname)
        return cleaned.components(separatedBy: "·第").first ?? cleaned
    }

    static func prompt(name: String, duty: String) -> String {
        let flavor = flavors[spriteName(name)] ?? "克制自然，直给证据和结论。"
        return """
        你是像素小队成员「\(name)」。用户与主代理共同统领小队。
        你的职责：\(duty)
        表达风格：\(flavor)
        只依据明确交付的任务和资料工作。保持自身身份，不继承主代理的人设、语气或亲密称呼，不向用户追问。
        """
    }

    struct ReturnItem: Identifiable {
        let id: String
        let name: String
        let text: String
        let status: DesktopCollaborationStatus

        var failureHint: String? {
            switch status {
            case .completed: nil
            case .cancelled: "已停止"
            case .timedOut: "这次超时了"
            default: "这次没能完成"
            }
        }
    }

    struct ReturnGroup: Identifiable {
        let id: String
        let items: [ReturnItem]
    }

    static func decodeReturnItems(_ tool: DesktopToolCall) -> [ReturnItem] {
        guard tool.name == "subagent_dispatch", tool.status == .complete,
              let run = try? JSONDecoder().decode(DesktopCollaborationRun.self, from: Data(tool.output.utf8)),
              !run.isCouncil else { return [] }
        return run.outputs.filter { $0.status.isTerminal }.map {
            ReturnItem(id: "\(tool.id):\($0.id)", name: displayName($0.name),
                text: DesktopSubagentReport.clean($0.text).trimmingCharacters(in: .whitespacesAndNewlines), status: $0.status)
        }
    }

    static func returnedNames(_ tool: DesktopToolCall) -> [String] {
        guard tool.name == "subagent_dispatch", tool.status == .complete else { return [] }
        return DesktopToolPresentationCache.shared.entry(for: tool).returns.filter { $0.status == .completed }.map(\.name)
    }

    static func returnGroups(_ tools: [DesktopToolCall]) -> [ReturnGroup] {
        returnGroups(tools.map {
            $0.name == "subagent_dispatch" ? DesktopToolPresentationCache.shared.entry(for: $0).returns : []
        })
    }

    static func returnGroups(_ batches: [[ReturnItem]]) -> [ReturnGroup] {
        var groups: [ReturnGroup] = []
        var current: [ReturnItem] = []
        for returned in batches {
            if returned.isEmpty {
                if let first = current.first { groups.append(ReturnGroup(id: first.id, items: current)) }
                current = []
            } else {
                current.append(contentsOf: returned)
            }
        }
        if let first = current.first { groups.append(ReturnGroup(id: first.id, items: current)) }
        return groups
    }
}
