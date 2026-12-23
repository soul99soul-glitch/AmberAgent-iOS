import Combine
import SwiftStreamingMarkdown
import UIKit

@MainActor
final class IOSMemoryPressureCoordinator {
    private let observer: AnyCancellable

    init(
        conversationStore: IOSConversationStore,
        sessionStore: IOSWebMountSessionStore,
        notificationCenter: NotificationCenter = .default,
        activeMarkdownMessageIDs: @escaping @MainActor () -> Set<String>
    ) {
        observer = notificationCenter.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { _ in
                Task { @MainActor in
                    ChatStableStreamingMarkdownView.clearMemoryCache(preservingMessageIDs: activeMarkdownMessageIDs())
                    ParagraphUIViewCache.clearRecycledViews()
                    AmberMarkdownAstCache.shared.clearMemoryCache()
                    ChatPreparedMessageIdentityCache.shared.removeAll()
                    NativeTimelineToolFactsCache.clearMemoryCache()
                    chatToolOutputAnalysisCache.clearMemoryCache()
                    IOSToolImageRequestBudget.clearMemoryCache()
                    IOSGenerativeSandboxHTMLCache.shared.clearMemoryCache()
                    IOSGenerativeWidgetSanitizer.clearMemoryCache()
                    AgentNoteMarkdownFormatter.clearMemoryCache()
                    AgentNotesWallBuilder.clearLiveProjectionCache()
                    IOSContextCompactionCoordinator.shared.clearMemoryCache()
                    SubAgentLiveRegistry.shared.handleMemoryWarning()
                    AmberPersonaStore.loadedShared?.clearReferenceImageCache()
                    IOSWidgetPreviewPool.shared.handleMemoryWarning()
                    ChatEpisodeStore.shared.handleMemoryWarning(
                        preservingConversationId: conversationStore.currentConversation?.id.toHexDashString()
                    )
                    sessionStore.reclaimIdleWebViews()
                    await IOSJsCellRegistry.shared.clearMemoryCache()
                    await ChatVideoPosterLoader.shared.clearMemoryCache()
                    await ChatDataImageLoader.shared.clearMemoryCache()
                    await ChatMediaImageLoader.shared.clearMemoryCache()
                    await conversationStore.clearMemoryCache()
                }
            }
    }
}
