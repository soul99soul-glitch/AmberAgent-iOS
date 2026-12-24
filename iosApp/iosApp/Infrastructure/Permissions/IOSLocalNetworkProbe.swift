import Foundation
import Network
import UIKit

enum IOSLocalNetworkProbe {
    static let key = "amber.localNetwork.probed"
    static let service = "_amberagent._tcp"

    @MainActor
    static func recordAttempt() {
        if UIApplication.shared.applicationState == .active { UserDefaults.standard.set(true, forKey: key) }
    }

    enum Event: Sendable {
        case found, listenerReady, browserReady, denied, failed, timeout
    }

    struct State {
        var listening = false
        var browsing = false

        mutating func receive(_ event: Event) -> IOSSystemPermissionStatus? {
            switch event {
            case .found: return .authorized
            case .denied: return .denied
            case .failed: return .unknown
            case .listenerReady: listening = true
            case .browserReady: browsing = true
            case .timeout: return listening && browsing ? .authorized : .unknown
            }
            return nil
        }
    }

    static func failure(_ error: NWError) -> Event {
        if case .dns(-65570) = error { return .denied } // kDNSServiceErr_PolicyDenied
        return .failed
    }

    @MainActor
    static func check(request: Bool, defaults: UserDefaults = .standard) async -> IOSSystemPermissionStatus {
        guard request || defaults.bool(forKey: key) else { return .notDetermined }
        guard UIApplication.shared.applicationState == .active, !Task.isCancelled,
              let listener = try? NWListener(using: .tcp) else { return .unknown }
        let name = UUID().uuidString
        let browser = NWBrowser(for: .bonjour(type: service, domain: "local."), using: .tcp)
        let (events, sink) = AsyncStream<Event>.makeStream()
        listener.service = NWListener.Service(name: name, type: service)
        listener.newConnectionHandler = { $0.cancel() }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: sink.yield(.listenerReady)
            case .waiting(let error), .failed(let error): sink.yield(failure(error))
            default: break
            }
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .ready: sink.yield(.browserReady)
            case .waiting(let error), .failed(let error): sink.yield(failure(error))
            default: break
            }
        }
        browser.browseResultsChangedHandler = { results, _ in
            if results.contains(where: {
                if case let .service(instance, _, _, _) = $0.endpoint { return instance == name }
                return false
            }) { sink.yield(.found) }
        }
        if request { defaults.set(true, forKey: key) }
        listener.start(queue: .main)
        browser.start(queue: .main)
        let timer = Task {
            // Leave time for the system alert. Ready alone is provisional.
            try await Task.sleep(for: .seconds(request ? 5 : 2))
            for _ in 0..<100 where UIApplication.shared.applicationState == .inactive {
                try await Task.sleep(for: .milliseconds(200))
            }
            sink.yield(UIApplication.shared.applicationState == .active ? .timeout : .failed)
        }
        defer {
            timer.cancel()
            listener.cancel()
            browser.cancel()
            sink.finish()
        }
        var state = State()
        for await event in events {
            if let status = state.receive(event) { return status }
        }
        return .unknown
    }
}
