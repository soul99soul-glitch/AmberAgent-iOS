import Foundation
@preconcurrency import WebKit

// MARK: - MCP Apps SEP-1865 Script Injection (Two-World Isolation: page <-> defaultClient)

enum GenUIMCPAppsBridgeScript {
    static let handlerName = "amberMcpAppsBridge"
    static let protocolVersion = "2026-01-26"
    static let maxInboundPayloadBytes = 32 * 1024
    static let maxExportedStateBytes = 16 * 1024
    static let maxModelContextBytes = 8 * 1024

    /// Runs strictly in `WKContentWorld.defaultClient` at document start.
    /// Bridges structured `postMessage` frames from page world to the native
    /// `WKScriptMessageHandlerWithReply` without ever exposing WebKit internals to page JS (§3.3).
    @MainActor
    static func defaultClientRelayUserScript(channelToken: String) -> WKUserScript {
        let safeToken = jsStringLiteral(channelToken)
        let source = """
        (function() {
          'use strict';
          const TOKEN = \(safeToken);
          const HANDLER = '\(handlerName)';
          let fullscreen = false;
          let inlineFocus = null;
          document.addEventListener('focusin', event => {
            if (!fullscreen && document.body?.dataset.amberDisplayMode !== 'fullscreen' && event.target instanceof HTMLElement) {
              inlineFocus = event.target;
            }
          });
          window.__amberTrackLiveFullscreen = function(value) { fullscreen = value; };
          window.__amberRestoreLiveInlineFocus = function() {
            if (!fullscreen && inlineFocus?.isConnected) inlineFocus.focus({ preventScroll: true });
          };
          window.addEventListener('message', function(ev) {
            if (ev.source !== window) return;
            const d = ev.data;
            if (!d || typeof d !== 'object') return;
            if (d.__amberBridgeDir !== 'page->host' || d.__amberToken !== TOKEN) return;
            const payload = d.payload;
            if (!payload || typeof payload !== 'object') return;
            const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[HANDLER];
            if (!bridge || typeof bridge.postMessage !== 'function') return;
            const reqId = payload.id;
            bridge.postMessage(payload).then(function(reply) {
              if (reply && typeof reply === 'object') {
                window.postMessage({ __amberBridgeDir: 'host->page', __amberToken: TOKEN, payload: reply }, '*');
              }
            }, function(err) {
              if (reqId !== undefined && reqId !== null) {
                window.postMessage({
                  __amberBridgeDir: 'host->page',
                  __amberToken: TOKEN,
                  payload: { jsonrpc: '2.0', id: reqId, error: { code: -32603, message: String(err && err.message || err || 'bridge error') } }
                }, '*');
              }
            });
          }, false);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }

    /// Runs in page world with host cryptographic nonce.
    /// Exposes standard JSON-RPC 2.0 `window.amberMcpApps` transport, 120ms coalesced `ResizeObserver`,
    /// bounded `exportState`/`restoreState` hooks, and live CSS-token theme hot-swap without reload.
    static func pageWorldBootstrapHTML(nonce: String, channelToken: String, displayMode: String) -> String {
        let safeToken = jsStringLiteral(channelToken)
        let safeMode = jsStringLiteral(displayMode)
        return """
        <script nonce="\(nonce)">
        (function() {
          'use strict';
          const TOKEN = \(safeToken);
          let nextRpcId = 1;
          const pending = new Map();
          const listeners = new Set();
          let cleanup = null;
          let closed = false;

          function sendRaw(payload) {
            window.postMessage({ __amberBridgeDir: 'page->host', __amberToken: TOKEN, payload: payload }, '*');
          }

          window.addEventListener('message', function(ev) {
            if (ev.source !== window) return;
            const d = ev.data;
            if (!d || typeof d !== 'object') return;
            if (d.__amberBridgeDir !== 'host->page' || d.__amberToken !== TOKEN) return;
            const msg = d.payload;
            if (!msg || typeof msg !== 'object') return;
            if (msg.id !== undefined && msg.id !== null && pending.has(msg.id)) {
              const entry = pending.get(msg.id);
              pending.delete(msg.id);
              if (msg.error) entry.reject(msg.error);
              else entry.resolve(msg.result);
              return;
            }
            if (msg.method) {
              listeners.forEach(function(fn) { try { fn(msg); } catch (_) {} });
            }
          }, false);

          const api = {
            request: function(method, params) {
              return new Promise(function(resolve, reject) {
                if (closed) { reject({ code: -32002, message: 'document closed' }); return; }
                const id = nextRpcId++;
                pending.set(id, { resolve: resolve, reject: reject });
                sendRaw({ jsonrpc: '2.0', id: id, method: method, params: params || {} });
              });
            },
            notify: function(method, params) {
              if (!closed) sendRaw({ jsonrpc: '2.0', method: method, params: params || {} });
            },
            onNotification: function(fn) {
              if (typeof fn === 'function') listeners.add(fn);
              return function() { listeners.delete(fn); };
            },
            requestDisplayMode: function(mode) {
              return api.request('ui/request-display-mode', { mode: mode });
            },
            updateModelContext: function(contextObj) {
              return api.request('ui/update-model-context', { content: contextObj });
            },
            sendMessage: function(text) {
              return api.request('ui/message', { role: 'user', content: { type: 'text', text: String(text || '') } });
            }
          };
          Object.defineProperty(window, 'amberMcpApps', { value: api, writable: false, configurable: false });

          window.__amberHostReceiveNotification = function(msg) {
            if (!msg || typeof msg !== 'object') return;
            if (msg.method === 'ui/resource-teardown') {
              closed = true;
              if (cleanup) cleanup();
              pending.forEach(function(entry) { entry.reject({ code: -32002, message: 'document closed' }); });
              pending.clear();
              listeners.forEach(function(fn) { try { fn(msg); } catch (_) {} });
              listeners.clear();
              return;
            }
            if (msg.method === 'ui/notifications/host-context-changed' && msg.params) {
              if (msg.params.styles && typeof msg.params.styles === 'object') {
                window.__amberApplyThemeTokens(msg.params.styles);
              }
              if (msg.params.displayMode && document.body) {
                document.body.setAttribute('data-amber-display-mode', String(msg.params.displayMode));
              }
            }
            window.postMessage({ __amberBridgeDir: 'host->page', __amberToken: TOKEN, payload: msg }, '*');
          };

          window.__amberApplyThemeTokens = function(tokens) {
            if (!tokens || typeof tokens !== 'object') return;
            const root = document.documentElement;
            if (!root) return;
            const style = root.style;
            const theme = tokens.theme || (tokens.isDark === 'true' ? 'dark' : 'light');
            root.setAttribute('data-theme', theme);
            style.colorScheme = theme;
            Object.keys(tokens).forEach(function(k) {
              if (k.startsWith('--')) {
                style.setProperty(k, String(tokens[k]));
              }
            });
            try {
              window.dispatchEvent(new CustomEvent('amber:theme-change', { detail: { theme: theme, tokens: tokens } }));
            } catch (_) {}
          };

          window.__amberLiveExportState = function() {
            try {
              if (typeof window.exportState === 'function') {
                const custom = window.exportState();
                return JSON.stringify(custom === undefined ? null : custom);
              }
              const state = {};
              const inputs = document.querySelectorAll('input, select, textarea');
              for (let i = 0; i < inputs.length && i < 64; i++) {
                const el = inputs[i];
                const key = el.id || el.name || ('input_' + i);
                if (el.type === 'checkbox' || el.type === 'radio') state[key] = !!el.checked;
                else if (el.type === 'range' || el.type === 'number') state[key] = Number(el.value);
                else state[key] = String(el.value || '').slice(0, 512);
              }
              return Object.keys(state).length ? JSON.stringify({ __inputs: state }) : '';
            } catch (_) {
              return '';
            }
          };

          window.__amberLiveRestoreState = function(rawJson) {
            if (!rawJson || typeof rawJson !== 'string') return false;
            try {
              const parsed = JSON.parse(rawJson);
              if (typeof window.restoreState === 'function') {
                window.restoreState(parsed);
                return true;
              }
              if (parsed && parsed.__inputs && typeof parsed.__inputs === 'object') {
                const map = parsed.__inputs;
                const inputs = document.querySelectorAll('input, select, textarea');
                for (let i = 0; i < inputs.length && i < 64; i++) {
                  const el = inputs[i];
                  const key = el.id || el.name || ('input_' + i);
                  if (!(key in map)) continue;
                  if (el.type === 'checkbox' || el.type === 'radio') el.checked = !!map[key];
                  else el.value = String(map[key]);
                  el.dispatchEvent(new Event('input', { bubbles: true }));
                  el.dispatchEvent(new Event('change', { bubbles: true }));
                }
                return true;
              }
              return false;
            } catch (_) {
              return false;
            }
          };

          function initLifecycle() {
            if (document.body && !document.body.getAttribute('data-amber-display-mode')) {
              document.body.setAttribute('data-amber-display-mode', \(safeMode));
            }
            api.request('ui/initialize', {
              protocolVersion: '\(protocolVersion)',
              appInfo: { name: 'amber-live-widget', version: '2.0.0' },
              appCapabilities: { availableDisplayModes: ['inline', 'fullscreen'] }
            }).then(function() {
              api.notify('ui/notifications/initialized', {});
            }, function() {});

            let resizeTimer = null;
            let lastSentH = -1;
            function measureAndSend() {
              resizeTimer = null;
              const body = document.body;
              const doc = document.documentElement;
              if (!body || !doc) return;
              const rect = body.getBoundingClientRect();
              const h = Math.ceil(Math.max(rect.height || 0, body.scrollHeight || 0));
              if (!Number.isFinite(h) || h <= 0) return;
              if (Math.abs(h - lastSentH) > 2) {
                lastSentH = h;
                api.notify('ui/notifications/size-changed', {
                  width: Math.ceil(rect.width || doc.clientWidth || 0),
                  height: h
                });
              }
            }
            function scheduleMeasure() {
              if (resizeTimer !== null) clearTimeout(resizeTimer);
              resizeTimer = setTimeout(measureAndSend, 120);
            }
            let resizeObserver;
            if (typeof ResizeObserver === 'function' && document.body) {
              try {
                resizeObserver = new ResizeObserver(scheduleMeasure);
                resizeObserver.observe(document.body);
              } catch (_) {}
            }
            let stateSyncTimer = null;
            function scheduleStateSync() {
              if (stateSyncTimer !== null) clearTimeout(stateSyncTimer);
              stateSyncTimer = setTimeout(function() {
                stateSyncTimer = null;
                const raw = window.__amberLiveExportState ? window.__amberLiveExportState() : '';
                if (raw && raw.length <= \(maxExportedStateBytes)) {
                  api.notify('amber/live-state-sync', { stateJson: raw });
                }
              }, 180);
            }
            document.addEventListener('change', scheduleStateSync, true);
            document.addEventListener('pointerup', scheduleStateSync, true);
            cleanup = function() {
              if (resizeObserver) resizeObserver.disconnect();
              clearTimeout(resizeTimer);
              clearTimeout(stateSyncTimer);
              document.removeEventListener('change', scheduleStateSync, true);
              document.removeEventListener('pointerup', scheduleStateSync, true);
            };
            scheduleMeasure();
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', initLifecycle, { once: true });
          } else {
            initLifecycle();
          }
        })();
        </script>
        """
    }

    static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

// MARK: - MCP Apps SEP-1865 Host Bridge Controller (§3.3)

enum GenUIMCPDisplayMode: String, Equatable, Sendable {
    case inline
    case fullscreen
}

struct GenUIMCPHostContext: Equatable, Sendable {
    var theme: GenUILiveThemeTokens
    var viewportWidth: CGFloat
    var safeAreaTop: CGFloat
    var safeAreaBottom: CGFloat
    var displayMode: GenUIMCPDisplayMode
    var platform: String
    var surfaceID: String
    var revision: Int

    func toDictionary() -> [String: Any] {
        [
            "theme": theme.colorScheme,
            "styles": theme.tokenDictionary(),
            "viewport": [
                "width": Int(viewportWidth.rounded()),
            ],
            "safeAreaInsets": [
                "top": Int(safeAreaTop.rounded()),
                "bottom": Int(safeAreaBottom.rounded()),
            ],
            "displayMode": displayMode.rawValue,
            "platform": platform,
            "surfaceId": surfaceID,
            "revision": revision,
        ]
    }
}

struct GenUIMCPPendingMessageConfirmation: Identifiable, Equatable, Sendable {
    let id = UUID()
    let surfaceID: String
    let revision: Int
    let text: String
    let stagedModelContext: [String: GenUIJSONValue]
}

/// Host-side SEP-1865 JSON-RPC 2.0 dispatcher bound strictly to one WebView and one host-owned document generation.
/// Never trusts page-reported generation; enforces frame/origin/capability/size/request-ID invariants.
@MainActor
final class GenUIMCPAppsBridgeController: NSObject, WKScriptMessageHandlerWithReply {
    struct Callbacks {
        var onInitialized: (@MainActor () -> Void)?
        var onSizeChanged: (@MainActor (_ height: CGFloat, _ hostGeneration: Int) -> Void)?
        var onRequestDisplayMode: (@MainActor (_ requested: GenUIMCPDisplayMode) -> GenUIMCPDisplayMode)?
        var onUpdateModelContext: (@MainActor (_ filteredContext: [String: GenUIJSONValue]) -> Void)?
        var onMessageRequested: (@MainActor (_ confirmation: GenUIMCPPendingMessageConfirmation) -> Bool)?
        var onLiveStateSynced: (@MainActor (_ stateJSON: String) -> Void)?
    }

    let sessionID: String
    let surfaceID: String
    let revision: Int
    let expectedOriginHost: String
    private(set) var activeGeneration: Int = 0
    private(set) var initializedGeneration: Int?
    private(set) var hostContext: GenUIMCPHostContext
    private(set) var stagedModelContext: [String: GenUIJSONValue] = [:]
    var callbacks = Callbacks()

    private weak var boundWebView: WKWebView?
    private var boundGeneration: Int = 0
    private var didNegotiate = false
    private var acceptsBusinessMessages = true
    private var handledRequestIDs: Set<String> = []
    private var queuedOutboundNotifications: [(method: String, params: [String: Any])] = []

    init(
        sessionID: String,
        surfaceID: String,
        revision: Int,
        hostContext: GenUIMCPHostContext,
        expectedOriginHost: String = "live"
    ) {
        self.sessionID = sessionID
        self.surfaceID = surfaceID
        self.revision = revision
        self.hostContext = hostContext
        self.expectedOriginHost = expectedOriginHost
        super.init()
    }

    /// Starts a fresh host-bound document generation; invalidates all earlier generations and pending queues.
    @discardableResult
    func beginGeneration(for webView: WKWebView) -> Int {
        activeGeneration += 1
        boundWebView = webView
        boundGeneration = activeGeneration
        resetDocumentState()
        return activeGeneration
    }

    func invalidateCurrentGeneration() {
        activeGeneration += 1
        boundWebView = nil
        resetDocumentState()
    }

    private func resetDocumentState() {
        initializedGeneration = nil
        didNegotiate = false
        acceptsBusinessMessages = true
        handledRequestIDs.removeAll()
        stagedModelContext.removeAll()
        queuedOutboundNotifications.removeAll()
    }

    var isInitializedForActiveGeneration: Bool {
        initializedGeneration == activeGeneration && boundGeneration == activeGeneration
    }

    func stopAcceptingBusinessMessages() {
        acceptsBusinessMessages = false
    }

    // MARK: - WKScriptMessageHandlerWithReply (Registered ONLY in .defaultClient)

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        let senderGeneration = boundGeneration
        guard let webView = boundWebView,
              message.webView === webView,
              message.frameInfo.isMainFrame else {
            return (Self.rpcError(id: nil, code: -32001, message: "untrusted webview or subframe"), nil)
        }
        let originURL = message.frameInfo.request.url ?? webView.url
        guard Self.isControlledOrigin(originURL, expectedHost: expectedOriginHost) else {
            return (Self.rpcError(id: nil, code: -32001, message: "untrusted document origin"), nil)
        }
        guard let dict = message.body as? [String: Any] else {
            return (Self.rpcError(id: nil, code: -32600, message: "invalid json-rpc payload"), nil)
        }
        let response = handleInboundMessage(dict, fromGeneration: senderGeneration)
        return (response, nil)
    }

    /// Pure host-side JSON-RPC 2.0 handler (directly testable without spinning a real WKWebView).
    func handleInboundMessage(_ body: [String: Any], fromGeneration generation: Int) -> [String: Any]? {
        let rawID = body["id"]
        let isRequest = rawID != nil
        let requestIDKey: String?
        if let stringID = rawID as? String {
            requestIDKey = "string:\(stringID)"
        } else if let numberID = rawID as? NSNumber,
                  CFGetTypeID(numberID) != CFBooleanGetTypeID(),
                  numberID.doubleValue.isFinite {
            requestIDKey = "number:\(numberID)"
        } else {
            requestIDKey = nil
        }

        // Stale document generation: discard business side effects & settle pending Promise cleanly (§3.3)
        guard generation == activeGeneration else {
            return isRequest
                ? Self.rpcError(id: rawID, code: -32002, message: "stale document generation")
                : nil
        }

        // Enforce payload size cap (32 KiB)
        guard let serialized = try? JSONSerialization.data(withJSONObject: body),
              serialized.count <= GenUIMCPAppsBridgeScript.maxInboundPayloadBytes else {
            return isRequest
                ? Self.rpcError(id: rawID, code: -32602, message: "payload exceeds 32 KiB limit")
                : nil
        }

        guard (body["jsonrpc"] as? String) == "2.0",
              let method = body["method"] as? String,
              !method.isEmpty else {
            return isRequest
                ? Self.rpcError(id: rawID, code: -32600, message: "invalid json-rpc 2.0 envelope")
                : nil
        }

        // Enforce at-most-once completion per request ID within the active generation (§3.3)
        if isRequest {
            guard let requestIDKey else {
                return Self.rpcError(id: nil, code: -32600, message: "invalid request id")
            }
            guard handledRequestIDs.insert(requestIDKey).inserted else {
                return Self.rpcError(id: rawID, code: -32600, message: "duplicate request id")
            }
        }

        guard body["params"] == nil || body["params"] is [String: Any] else {
            return isRequest ? Self.rpcError(id: rawID, code: -32602, message: "params must be an object") : nil
        }
        let params = (body["params"] as? [String: Any]) ?? [:]

        switch method {
        case "ui/notifications/size-changed", "ui/request-display-mode", "ui/update-model-context",
             "ui/message", "amber/live-state-sync":
            guard isInitializedForActiveGeneration, acceptsBusinessMessages else {
                return isRequest ? Self.rpcError(id: rawID, code: -32001, message: "document is not initialized") : nil
            }
        default:
            break
        }

        switch method {
        case "ui/initialize":
            guard isRequest else { return nil }
            guard !didNegotiate, params["protocolVersion"] as? String == GenUIMCPAppsBridgeScript.protocolVersion else {
                return Self.rpcError(id: rawID, code: -32602, message: "unexpected initialization or protocol version")
            }
            didNegotiate = true
            let negotiatedCapabilities: [String: Any] = [
                "availableDisplayModes": ["inline", "fullscreen"],
                "updateModelContext": true,
                "message": true,
                // `tools/call` is explicitly NOT declared and NOT granted (§3.3)
            ]
            return Self.rpcResult(id: rawID, result: [
                "protocolVersion": GenUIMCPAppsBridgeScript.protocolVersion,
                "hostInfo": [
                    "name": "Amber",
                    "version": "2.0.0",
                ],
                "hostCapabilities": negotiatedCapabilities,
                "hostContext": hostContext.toDictionary(),
            ])

        case "ui/notifications/initialized":
            guard !isRequest else {
                return Self.rpcError(id: rawID, code: -32600, message: "initialized must be a notification")
            }
            guard didNegotiate, !isInitializedForActiveGeneration else { return nil }
            initializedGeneration = generation
            flushQueuedNotifications()
            callbacks.onInitialized?()
            return nil

        case "ui/notifications/size-changed":
            guard !isRequest else {
                return Self.rpcError(id: rawID, code: -32600, message: "size-changed must be a notification")
            }
            guard let rawHeight = (params["height"] as? NSNumber)?.doubleValue,
                  rawHeight.isFinite, rawHeight > 0 else {
                return nil
            }
            callbacks.onSizeChanged?(CGFloat(rawHeight), generation)
            return nil

        case "ui/request-display-mode":
            guard isRequest else { return nil }
            guard let rawMode = params["mode"] as? String,
                  let requested = GenUIMCPDisplayMode(rawValue: rawMode) else {
                return Self.rpcError(id: rawID, code: -32602, message: "display mode must be 'inline' or 'fullscreen'")
            }
            let actual = callbacks.onRequestDisplayMode?(requested) ?? hostContext.displayMode
            return Self.rpcResult(id: rawID, result: ["mode": actual.rawValue])

        case "ui/update-model-context":
            guard isRequest else { return nil }
            guard let rawContent = params["content"], let filtered = Self.filterModelContext(rawContent) else {
                return isRequest
                    ? Self.rpcError(id: rawID, code: -32602, message: "invalid or oversized model context")
                    : nil
            }
            stagedModelContext = filtered
            callbacks.onUpdateModelContext?(filtered)
            return isRequest ? Self.rpcResult(id: rawID, result: ["accepted": true]) : nil

        case "ui/message":
            guard isRequest else { return nil }
            guard let text = Self.extractUserMessageText(from: params), !text.isEmpty else {
                return isRequest
                    ? Self.rpcError(id: rawID, code: -32602, message: "ui/message requires non-empty text content")
                    : nil
            }
            let confirmation = GenUIMCPPendingMessageConfirmation(
                surfaceID: surfaceID,
                revision: revision,
                text: text,
                stagedModelContext: stagedModelContext
            )
            guard callbacks.onMessageRequested?(confirmation) == true else {
                return Self.rpcError(id: rawID, code: -32001, message: "native confirmation is unavailable")
            }
            return Self.rpcResult(id: rawID, result: ["status": "pending_user_confirmation"])

        case "amber/live-state-sync":
            if let stateJson = params["stateJson"] as? String,
               !stateJson.isEmpty,
               stateJson.utf8.count <= GenUIMCPAppsBridgeScript.maxExportedStateBytes,
               let data = stateJson.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                callbacks.onLiveStateSynced?(stateJson)
            }
            return nil

        case "tools/call":
            // Explicitly denied by policy: live widgets cannot call host/AI/file/system tools (§3.3)
            return isRequest
                ? Self.rpcError(id: rawID, code: -32001, message: "tools/call is disabled by host capability policy")
                : nil

        default:
            return isRequest
                ? Self.rpcError(id: rawID, code: -32601, message: "method not found: \(method)")
                : nil
        }
    }

    // MARK: - Host -> View Notifications (Gated on `ui/notifications/initialized`)

    func sendToolInputPartial(_ partial: [String: Any]) {
        enqueueOrSendNotification(method: "ui/notifications/tool-input-partial", params: partial)
    }

    func sendToolInput(_ input: [String: Any]) {
        enqueueOrSendNotification(method: "ui/notifications/tool-input", params: input)
    }

    func sendToolResult(_ sanitizedResult: [String: Any]) {
        enqueueOrSendNotification(method: "ui/notifications/tool-result", params: sanitizedResult)
    }

    func updateHostContext(_ next: GenUIMCPHostContext) {
        let themeChanged = hostContext.theme != next.theme
        let changed = hostContext != next
        hostContext = next
        guard changed else { return }
        if themeChanged, let webView = boundWebView {
            // Apply CSS tokens immediately even before initialized completes so first frame matches theme
            let tokens = next.theme.tokenDictionary()
            webView.callAsyncJavaScript(
                "window.__amberApplyThemeTokens && window.__amberApplyThemeTokens(tokens);",
                arguments: ["tokens": tokens],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }
        enqueueOrSendNotification(method: "ui/notifications/host-context-changed", params: next.toDictionary())
    }

    func sendResourceTeardown() {
        guard isInitializedForActiveGeneration, let webView = boundWebView else { return }
        deliverNotification(method: "ui/resource-teardown", params: ["surfaceId": surfaceID], in: webView)
    }

    func finishResourceTeardown() async {
        _ = await evaluateStateHook(
            "window.__amberHostReceiveNotification && window.__amberHostReceiveNotification(msg);",
            arguments: ["msg": ["jsonrpc": "2.0", "method": "ui/resource-teardown", "params": ["surfaceId": surfaceID]]],
            timeoutNanoseconds: 100_000_000
        )
    }

    // MARK: - Bounded State Export / Restore (≤ 16 KiB JSON, short timeout on suspend)

    func exportState(timeoutNanoseconds: UInt64 = 350_000_000) async -> String? {
        let value = await evaluateStateHook(
            "return window.__amberLiveExportState ? window.__amberLiveExportState() : '';",
            arguments: [:],
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard let raw = value, !raw.isEmpty,
              raw.utf8.count <= GenUIMCPAppsBridgeScript.maxExportedStateBytes,
              (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) != nil else { return nil }
        return raw
    }

    func restoreState(_ stateJSON: String) async {
        guard !stateJSON.isEmpty, stateJSON.utf8.count <= GenUIMCPAppsBridgeScript.maxExportedStateBytes else { return }
        _ = await evaluateStateHook(
            "return window.__amberLiveRestoreState && window.__amberLiveRestoreState(stateJson);",
            arguments: ["stateJson": stateJSON],
            timeoutNanoseconds: 350_000_000
        )
    }

    private func evaluateStateHook(
        _ script: String,
        arguments: [String: Any],
        timeoutNanoseconds: UInt64
    ) async -> String? {
        guard isInitializedForActiveGeneration, let webView = boundWebView else { return nil }
        let expectedGen = activeGeneration
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            var settled = false
            func finish(_ value: String?) {
                guard !settled else { return }
                settled = true
                continuation.resume(returning: value)
            }
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                finish(nil)
            }
            webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { [weak self] result in
                guard self?.activeGeneration == expectedGen else {
                    finish(nil)
                    timeoutTask.cancel()
                    return
                }
                finish((try? result.get()) as? String)
                timeoutTask.cancel()
            }
        }
    }

    // MARK: - Helpers

    private func enqueueOrSendNotification(method: String, params: [String: Any]) {
        guard isInitializedForActiveGeneration, let webView = boundWebView else {
            if queuedOutboundNotifications.count >= 16 {
                queuedOutboundNotifications.removeFirst()
            }
            queuedOutboundNotifications.append((method, params))
            return
        }
        deliverNotification(method: method, params: params, in: webView)
    }

    private func flushQueuedNotifications() {
        guard let webView = boundWebView, !queuedOutboundNotifications.isEmpty else { return }
        let pending = queuedOutboundNotifications
        queuedOutboundNotifications.removeAll()
        for item in pending {
            deliverNotification(method: item.method, params: item.params, in: webView)
        }
    }

    private func deliverNotification(method: String, params: [String: Any], in webView: WKWebView) {
        let msg: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ]
        // Pass structured object via WebKit arguments — never interpolate untrusted strings into JS!
        webView.callAsyncJavaScript(
            "window.__amberHostReceiveNotification && window.__amberHostReceiveNotification(msg);",
            arguments: ["msg": msg],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    static func isControlledOrigin(_ url: URL?, expectedHost: String) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == GenUILiveSandbox.liveScheme
            && url.host?.lowercased() == expectedHost.lowercased()
    }

    static func filterModelContext(_ raw: Any) -> [String: GenUIJSONValue]? {
        let forbidden: Set<String> = ["__proto__", "constructor", "prototype", "token", "cookie", "dom", "html", "secret", "password"]
        guard let dict = raw as? [String: Any] else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              data.count <= GenUIMCPAppsBridgeScript.maxModelContextBytes else { return nil }
        var filtered: [String: GenUIJSONValue] = [:]
        for (key, value) in dict {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 48, !forbidden.contains(trimmed.lowercased()) else { continue }
            if let s = value as? String {
                filtered[trimmed] = .string(String(s.prefix(512)))
            } else if let n = value as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    filtered[trimmed] = .bool(n.boolValue)
                } else if n.doubleValue.isFinite {
                    filtered[trimmed] = .double(n.doubleValue)
                }
            }
            if filtered.count >= 24 { break }
        }
        return filtered
    }

    static func extractUserMessageText(from params: [String: Any]) -> String? {
        if let direct = params["text"] as? String {
            let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(2_000))
        }
        if let content = params["content"] as? [String: Any],
           let text = content["text"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(2_000))
        }
        if let contents = params["content"] as? [[String: Any]] {
            let joined = contents.compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return joined.isEmpty ? nil : String(joined.prefix(2_000))
        }
        return nil
    }

    private static func rpcResult(id: Any?, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]
    }

    private static func rpcError(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }
}
