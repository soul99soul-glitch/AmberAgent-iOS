#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
import SwiftUI

struct TinyASRSettings: View {
    private let activity = TinyASRModels.shared.activity

    var body: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "离线转写")
            AmberFormGroup {
                ForEach(TinyASRModels.languages, id: \.self) { language in
                    if language == "en" { Divider().padding(.leading, 16) }
                    let ready = activity.installed?.contains(language) == true
                    HStack {
                        Text(language == "zh" ? "中文" : "英语")
                        Spacer()
                        if activity.pending == language {
                            ProgressView()
                            Button("取消") { activity.cancel() }
                        } else {
                            Button(ready ? "移除" : (language == "zh" ? "下载 35.5 MiB" : "下载 31.9 MiB")) {
                                Task { try? await activity.perform(language, remove: ready, models: .shared) }
                            }
                            .disabled(activity.pending != nil || activity.installed == nil)
                        }
                    }
                    .padding(16)
                }
            }
            Text(activity.failure ?? "云端优先，离线备用。首次另需约 6 MiB 共用文件。")
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 8)
        }
        .task { await activity.refresh(.shared) }
    }
}
#endif
