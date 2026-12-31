#if os(iOS)
import AVFoundation
import SwiftUI

extension VoiceLockFiles {
    func record() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw VoiceLockError("请在系统设置中允许麦克风访问。")
        }
        try Task.checkCancellation()
        try prepare()
        let temp = root.appending(path: "recording.wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        let recorder = try AVAudioRecorder(url: temp, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        try await withAudioSession(.record) {
            guard recorder.record(forDuration: 5) else { throw VoiceLockError("无法开始录音，请重试。") }
            defer { recorder.stop() }
            try await Task.sleep(for: .milliseconds(5100))
        }
        _ = try Self.readSample(temp)
        try Task.checkCancellation()
        guard rename(temp.path, sample.path) == 0 else { throw VoiceLockError("无法保存样音，请重试。") }
    }

    func preview() async throws {
        try await withAudioSession(.playback) {
            let player = try AVAudioPlayer(contentsOf: sample)
            guard player.play() else { throw VoiceLockError("无法播放样音。") }
            defer { player.stop() }
            try await Task.sleep(for: .seconds(player.duration))
        }
    }

    private func withAudioSession(_ category: AVAudioSession.Category, body: () async throws -> Void) async throws {
        try Task.checkCancellation()
        guard await !VoiceCallSession.appSession.isActive else { throw VoiceLockError("请在通话结束后再试。") }
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(category, mode: .default)
        defer {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
        try session.setActive(true)
        try await body()
    }
}

@Observable @MainActor
final class VoiceLockSettings {
    static let shared = VoiceLockSettings(files: .local)
    enum Action: Equatable { case download, record, preview, remove(VoiceLockFiles.Resource) }
    private let files: VoiceLockFiles
    private(set) var status: VoiceLockFiles.Status?
    private(set) var active: Action?
    private(set) var percent = 0
    private(set) var failure: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(files: VoiceLockFiles) { self.files = files }

    func refresh(_ settings: IOSSharedSettingsStore) async {
        let current = await files.status()
        guard !Task.isCancelled else { return }
        status = current
        if !current.ready, settings.voiceSettings.companionNearFieldMode == .voiceLock {
            settings.voiceSettings.companionNearFieldMode = .nearFieldGate
        }
    }

    func cancel() { task?.cancel() }

    @discardableResult
    func start(_ action: Action, settings: IOSSharedSettingsStore) -> Task<Void, Never>? {
        guard active == nil else { return nil }
        active = action
        failure = nil
        percent = 0
        let operation = Task { [self] in
            do {
                switch action {
                case .download:
                    try await files.install { [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.active == .download else { return }
                            self.percent = Int(progress * 100)
                        }
                    }
                case .record: try await files.record()
                case .preview: try await files.preview()
                case .remove(let item): try await files.remove(item)
                }
            } catch {
                if !Task.isCancelled {
                    failure = error is URLError ? "下载失败，请检查网络后重试。" : error.localizedDescription
                }
            }
            // Cancellation of a re-recording must not invalidate a previous enrollment.
            await Task { await refresh(settings) }.value
            active = nil
            task = nil
        }
        task = operation
        return operation
    }
}

struct VoiceLockSettingsRow: View {
    let settings: IOSSharedSettingsStore
    let activity: VoiceLockSettings
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let status = activity.status {
                HStack(spacing: 10) {
                    Text("主人声纹").font(.body).foregroundStyle(AmberTheme.foreground)
                    Spacer(minLength: 0)
                    if let action = activity.active {
                        switch action {
                        case .download: Text("\(activity.percent)%").monospacedDigit()
                        case .record: Text("请连续说话 5 秒")
                        case .preview: Text("试听中")
                        case .remove: ProgressView()
                        }
                        if action == .record || action == .preview || action == .download {
                            Button("取消") { activity.cancel() }
                        }
                    } else {
                        if !status.ready {
                            Button(status.action) { activity.start(status.model ? .record : .download, settings: settings) }
                        } else if selected {
                            Label("已启用", systemImage: "checkmark").foregroundStyle(AmberTheme.muted)
                        } else {
                            Button("启用") { settings.voiceSettings.companionNearFieldMode = .voiceLock }
                        }
                        if status.sample || status.model {
                            Menu {
                                if status.sample {
                                    Button("试听", systemImage: "play") { activity.start(.preview, settings: settings) }
                                    Button("重录 5 秒声纹", systemImage: "mic") { activity.start(.record, settings: settings) }
                                    Button("清除样音", systemImage: "trash", role: .destructive) {
                                        activity.start(.remove(.sample), settings: settings)
                                    }
                                }
                                if status.model {
                                    Button("删除模型", systemImage: "trash", role: .destructive) {
                                        activity.start(.remove(.model), settings: settings)
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(minWidth: 32, minHeight: 44)
                            }
                            .accessibilityLabel("管理主人声纹")
                        }
                    }
                }
                .font(.subheadline).frame(minHeight: 52)
                if let failure = activity.failure {
                    Text(failure).font(.caption).foregroundStyle(AmberTheme.accentRed).padding(.bottom, 10)
                }
            }
        }
        .padding(.horizontal, 16)
        .task { await activity.refresh(settings) }
        .onDisappear {
            if activity.active == .record || activity.active == .preview { activity.cancel() }
        }
    }
}
#endif
