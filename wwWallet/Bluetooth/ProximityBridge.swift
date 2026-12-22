import Foundation
import WebKit
import SirosCredentials
import SirosKeystore

/// One page-owned ISO 18013-5 presentation. Only the SDK handles BLE and
/// session encryption. The page selects the copy, collects consent and signs.
@MainActor
final class ProximityBridge {
    private weak var webView: WKWebView?
    private var session: String?
    private var server: BlePeripheralServer?

    func stop() {
        session = nil
        webView = nil
        server?.stop()
        server = nil
    }

    func handle(_ message: WKScriptMessage, host: String?) throws -> Any {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == "https",
              origin.host == host, origin.port == 0 || origin.port == 443,
              let view = message.webView, view.url?.host == host,
              let body = message.body as? [String: String],
              let id = body["session"], UUID(uuidString: id) != nil else {
            throw Errors.cannotDecodeMessage
        }
        if body["action"] == "stop" {
            if id == session { stop() }
            return true
        }
        guard body["action"] == "start", body["mode"] == "peripheral", !view.isLoading else {
            throw Errors.cannotDecodeMessage
        }

        stop()
        let engagement = try DeviceEngagement.create(supportsCentralClientMode: false,
                                                     supportsPeripheralServerMode: true)
        webView = view
        session = id
        server = BlePeripheralServer(
            engagement: engagement,
            getCredentials: { [weak self] in
                guard let entries = try? await self?.call(id, "credentials", NSNull()) as? [[String: Any]],
                      JSONSerialization.isValidJSONObject(entries),
                      let data = try? JSONSerialization.data(withJSONObject: entries) else { return [] }
                return (try? JSONDecoder().decode([StoredCredential].self, from: data)) ?? []
            },
            signPresentation: { [weak self] credentialID, claims, transcript in
                guard let claims, !claims.isEmpty,
                      let reply = try await self?.call(id, "sign", [
                        "credentialId": credentialID,
                        "disclosedClaims": claims,
                        "sessionTranscript": transcript.base64EncodedString()
                      ]) as? [String: String],
                      let encoded = reply["deviceResponse"],
                      let response = Data(base64Encoded: encoded), !response.isEmpty else {
                    throw Errors.cannotDecodeMessage
                }
                return response
            },
            requestConsent: { [weak self] type, claims, families, trust in
                var payload: [String: Any] = [
                    "docType": type, "requestedClaims": claims,
                    "families": families.map { ["credentialId": $0.representative.id,
                                                "batchId": $0.representative.batchId,
                                                "instances": Int64($0.instances.count)] }
                ]
                if let trust { payload["readerTrust"] = ["trusted": trust.trusted] }
                guard let reply = try? await self?.call(id, "consent", payload) as? [String: Any],
                      reply["approved"] as? Bool == true,
                      let choice = reply["credentialId"] as? Int64,
                      let family = families.first(where: { $0.representative.id == choice }) else {
                    return .denied
                }
                return .approved(family)
            },
            evaluateReaderTrust: { [weak self] chain in
                let payload = ["x5chain": chain.map { Data($0).base64EncodedString() }]
                let reply = try? await self?.call(id, "readerTrust", payload) as? [String: Any]
                return ReaderTrustResult(trusted: reply?["trusted"] as? Bool == true)
            },
            // The page supplies only the selected, eligible copy.
            filterEligible: { $0 },
            onStep: { [weak self] step in
                Task { @MainActor in _ = try? await self?.call(id, "step", ["step": step]) }
            },
            onLog: { _ in },
            onComplete: { [weak self] success in
                Task { @MainActor in
                    _ = try? await self?.call(id, "complete", ["success": success])
                    if self?.session == id { self?.stop() }
                }
            })
        server?.start()
        return ["mdocUri": engagement.mdocUri, "mode": "peripheral"]
    }

    private func call(_ id: String, _ name: String, _ payload: Any) async throws -> Any? {
        guard session == id, let webView else { throw CancellationError() }
        let reply = try await webView.callAsyncJavaScript(
            "return await window.nativeWrapper.__proximityRequest(session, name, payload)",
            arguments: ["session": id, "name": name, "payload": payload],
            in: nil, contentWorld: .page)
        guard session == id else { throw CancellationError() }
        return reply
    }
}
