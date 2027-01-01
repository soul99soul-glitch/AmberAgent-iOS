import SwiftUI

/// Device-local preference. A historical prompt sample is never a setting.
@Observable
final class ResidentMemoryBudget {
    static let standard = 4_000
    static let presets = [2_000, standard, 8_000]
    static let range = 2_000...12_000
    static let field = "residentBudget"
    private static let valueKey = "amber.memory.residentBudget"
    private static let lockKey = "amber.memory.residentBudgetLocked"

    private let defaults: UserDefaults
    private(set) var value: Int
    var locked: Bool {
        didSet { defaults.set(locked, forKey: Self.lockKey) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let saved = defaults.integer(forKey: Self.valueKey)
        value = Self.range.contains(saved) ? saved : Self.standard
        locked = defaults.bool(forKey: Self.lockKey)
    }

    static func parseCustom(_ input: String) -> Int? {
        guard let value = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(value) else { return nil }
        return value
    }

    func set(_ chars: Int) {
        guard Self.range.contains(chars) else { return }
        defaults.set(chars, forKey: Self.valueKey)
        value = chars
    }

    var config: [String: Any] {
        [Self.field: value, "residentBudgetEffective": value, "residentBudgetLocked": locked,
         "residentBudgetDefault": Self.standard, "residentBudgetPresets": Self.presets,
         "residentBudgetMin": Self.range.lowerBound, "residentBudgetMax": Self.range.upperBound,
         "residentBudgetReset": "default"]
    }

    /// Normalize reset before the existing tool validation and readback checks.
    func validateAgentPatch(_ patch: inout [String: Any]) -> [String: Any]? {
        guard let raw = patch[Self.field] else { return nil }
        if locked {
            return ["ok": false, "status": "locked", "error": "用户已锁定常驻注入预算，助手不能修改或恢复默认。"]
        }
        if raw as? String == "default" {
            patch[Self.field] = Self.standard
        } else if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let chars = raw as? Int, Self.range.contains(chars) {
            patch[Self.field] = chars
        } else {
            return ["ok": false, "status": "invalid_value",
                    "error": "常驻注入预算须为 \(Self.range.lowerBound)–\(Self.range.upperBound) 的整数或 default。"]
        }
        return nil
    }
}

struct ResidentMemoryBudgetControls: View {
    @Bindable var budget: ResidentMemoryBudget
    @State private var custom = ""
    @State private var editing = false

    private var validChars: Int? {
        ResidentMemoryBudget.parseCustom(custom)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("常驻注入预算") {
                Menu {
                    ForEach(ResidentMemoryBudget.presets, id: \.self) { chars in
                        Button(chars == ResidentMemoryBudget.standard ? "\(chars) 字（标准）" : "\(chars) 字") {
                            budget.set(chars)
                        }
                    }
                    Button("自定义…") {
                        custom = String(budget.value)
                        editing = true
                    }
                    Divider()
                    Button("恢复默认") { budget.set(ResidentMemoryBudget.standard) }
                } label: {
                    Text(verbatim: "\(budget.value) 字")
                }
            }
            Toggle("锁定预算，禁止助手修改", isOn: $budget.locked)
                .toggleStyle(.switch)
        }
        .alert("自定义常驻注入预算", isPresented: $editing) {
            TextField("字数", text: $custom)
            Button("取消", role: .cancel) {}
            Button("保存") { if let validChars { budget.set(validChars) } }
                .disabled(validChars == nil)
        } message: {
            Text(verbatim: "请输入 \(ResidentMemoryBudget.range.lowerBound)–\(ResidentMemoryBudget.range.upperBound) 之间的整数。")
        }
    }
}
