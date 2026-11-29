import SwiftUI

struct DesktopCloudMailWatchSheet: View {
    let store: DesktopCloudSelfStore
    let anchor: DesktopCloudMailWatchAnchor
    @Environment(\.dismiss) private var dismiss
    @State private var sender = ""
    @State private var subject = ""
    @State private var hours = 72
    @State private var submitting = false
    @State private var errorText: String?

    private var filter: DesktopCloudMailWatchRequest.Filter? {
        .init(from: sender, subject: subject)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("跟进 Gmail 邮件").font(.title3.bold())
            Text(anchor.preview).lineLimit(3).foregroundStyle(.secondary)
            Form {
                LabeledContent("本机绑定账号", value: store.deviceToolConsent.gmailAccountBinding.isEmpty
                               ? "尚未绑定" : store.deviceToolConsent.gmailAccountBinding)
                if let model = store.remoteConfig?.model, !model.modelId.isEmpty {
                    LabeledContent("云端主模型", value: model.modelId)
                }
                TextField("发件人邮箱", text: $sender, prompt: Text("如 alice@example.com"))
                TextField("主题包含", text: $subject, prompt: Text("如 交付日期"))
                Picker("跟进时长", selection: $hours) {
                    Text("1 小时").tag(1)
                    Text("24 小时").tag(24)
                    Text("3 天").tag(72)
                    Text("7 天").tag(168)
                }
            }
            Text("至少填写一项。匹配全部条件的新来信可由这台 Mac 只读检查，相关摘录交给云端当前主模型，进展会回复到这条消息。你可以在云端设置中撤销跟进。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if store.deviceToolConsent.consentMap["mailWatch"] != true {
                Text("请先在「设置 → 云端」中绑定本机 Gmail 账号，并开启只读和后台跟进。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if store.proactiveSummary?.restraint.heartbeatIntervalMinutes == 0 {
                Text("云端心跳已关闭。请在云端设置中开启心跳，邮件跟进才会运行。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let errorText {
                Text(errorText).font(.callout).foregroundStyle(DesktopTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(submitting)
                Button(submitting ? "正在授权…" : "授权并开始跟进") {
                    guard let filter, !submitting else { return }
                    submitting = true
                    errorText = nil
                    Task {
                        defer { submitting = false }
                        do {
                            try await store.createMailWatch(anchor: anchor, filter: filter, durationHours: hours)
                            dismiss()
                        } catch DesktopCloudError.unreachable {
                            errorText = "未收到云端确认。请先在云端设置中刷新跟进列表，再决定是否重试。"
                        } catch {
                            errorText = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(filter == nil || store.deviceToolConsent.consentMap["mailWatch"] != true ||
                          store.connection != anchor.connection || submitting)
            }
        }
        .padding(22)
        .frame(width: 460)
        .interactiveDismissDisabled(submitting)
    }
}

struct DesktopCloudRevokeMailWatchButton: View {
    let store: DesktopCloudSelfStore
    let watch: DesktopCloudMailWatchSummary
    let connection: DesktopCloudConnection
    @State private var confirming = false
    @State private var revoking = false

    var body: some View {
        Button(revoking ? "正在撤销…" : "撤销") { confirming = true }
            .controlSize(.small)
            .disabled(revoking)
            .confirmationDialog("撤销这项邮件跟进？", isPresented: $confirming, titleVisibility: .visible) {
                Button("撤销跟进", role: .destructive) {
                    revoking = true
                    Task {
                        defer { revoking = false }
                        do {
                            try await store.revokeMailWatch(watch, on: connection)
                        } catch {
                            if store.connection == connection {
                                store.notice = .init(text: error.localizedDescription, isError: true)
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(watch.filterSummary.isEmpty ? watch.accountBinding : watch.filterSummary)
            }
    }
}
