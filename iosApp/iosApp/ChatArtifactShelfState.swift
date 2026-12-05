import Foundation
import Observation

struct ChatArtifactArrival: Equatable {
    let id: String
    let systemImage: String
}

/// Observable reference wrapper around `ChatArtifactShelfState` so updating
/// artifacts on `toolResultAppended` / `assistantStreamClosed` only notifies
/// the trailing dock badge, arrival flight overlay, and open shelf panel —
/// never `ChatView.body` or `ChatTopBarView.body`.
@Observable
@MainActor
final class ChatArtifactShelfBox {
    @ObservationIgnored private var storage = ChatArtifactShelfState()
    private(set) var index = ConversationArtifactIndex(images: [], files: [], webPages: [])
    private(set) var arrival: ChatArtifactArrival?

    func update(
        _ next: ConversationArtifactIndex,
        conversationID: String?,
        isForegroundRunning: Bool,
        allowArrival: Bool
    ) {
        storage.update(
            next,
            conversationID: conversationID,
            isForegroundRunning: isForegroundRunning,
            allowArrival: allowArrival
        )
        if index != storage.index {
            index = storage.index
        }
        if arrival != storage.arrival {
            arrival = storage.arrival
        }
    }
}

struct ChatArtifactShelfState {
    private(set) var index = ConversationArtifactIndex(images: [], files: [], webPages: [])
    private(set) var arrival: ChatArtifactArrival?
    private var conversationID: String?
    private var hasLoaded = false

    mutating func update(
        _ next: ConversationArtifactIndex,
        conversationID: String?,
        isForegroundRunning: Bool,
        allowArrival: Bool
    ) {
        let previousIDs = Set(entries(index).map(\.id))
        if !hasLoaded || self.conversationID != conversationID || !allowArrival {
            arrival = nil
        } else if let added = entries(next).last(where: { !previousIDs.contains($0.id) }) {
            arrival = isForegroundRunning ? added : nil
        }
        index = next
        self.conversationID = conversationID
        hasLoaded = true
    }

    private func entries(_ index: ConversationArtifactIndex) -> [ChatArtifactArrival] {
        index.images.map { .init(id: $0.id, systemImage: "photo") }
            + index.files.map { .init(id: "file:\($0.path)", systemImage: "doc.text") }
            + index.webPageGroups.map { .init(id: $0.id, systemImage: "globe") }
            + index.htmlPages.map { .init(id: "html:\($0.id)", systemImage: $0.systemImage) }
    }
}
