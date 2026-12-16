import Foundation

struct TaskCaptureCandidate: Equatable, Sendable {
    let title: String
    let quote: String
    let explicit: Bool
    let isAction: Bool
}
