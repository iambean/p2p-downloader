import AppKit
import CryptoKit
import Foundation
import Network
import P2PCore

/// An OAuth callback listener bound to the Mac's loopback interface for this sign-in.
@MainActor
final class FrameDriveSignIn {
    struct Authorization {
        let code: String
        let verifier: String
        let redirect: String
    }

    private enum Event: Sendable { case ready(UInt16), code(String) }
    private let callbackPath = "/oauth2callback"
    private let state = UUID().uuidString
    private var events: AsyncThrowingStream<Event, Error>.Continuation?
    private var completionConnection: NWConnection?
    private(set) var isCancelled = false

    func authorize(clientID: String, openBrowser: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws -> Authorization {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (stream, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
        events = continuation
        listener.stateUpdateHandler = { status in
            switch status {
            case .ready:
                if let port = listener.port?.rawValue { continuation.yield(.ready(port)) }
            case .failed(let error): continuation.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                connection.start(queue: .main)
                self.receive(connection, header: Data())
            }
        }
        listener.start(queue: .main)
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            if !Task.isCancelled { continuation.finish(throwing: FrameCloudDrive.Failure.timeout) }
        }
        defer {
            timeout.cancel()
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            events = nil
        }

        var iterator = stream.makeAsyncIterator()
        guard case .ready(let port) = try await iterator.next() else {
            throw FrameCloudDrive.Failure.authorization
        }
        let redirect = "http://127.0.0.1:\(port)\(callbackPath)"
        let verifier = UUID().uuidString + UUID().uuidString
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        url.queryItems = [
            URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/drive.readonly"),
            URLQueryItem(name: "access_type", value: "offline"), URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state), URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let address = url.url, openBrowser(address),
              case .code(let code) = try await iterator.next() else {
            throw FrameCloudDrive.Failure.authorization
        }
        return Authorization(code: code, verifier: verifier, redirect: redirect)
    }

    func cancel() {
        isCancelled = true
        events?.finish(throwing: FrameCloudDrive.Failure.cancelled)
        complete(.cancelled)
    }

    func complete(_ outcome: FrameDriveCompletionPage.Outcome) {
        guard let connection = completionConnection else { return }
        completionConnection = nil
        let language = AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage"))
        send(FrameDriveCompletionPage.response(for: outcome, localization: L10n(language)), on: connection)
    }

    private func receive(_ connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, let data, error == nil, header.count < 8192 else { connection.cancel(); return }
                let buffer = header + data
                if let end = buffer.range(of: Data([13, 10, 13, 10])) {
                    self.handle(connection, header: buffer[..<end.lowerBound])
                } else if !done {
                    self.receive(connection, header: buffer)
                } else {
                    connection.cancel()
                }
            }
        }
    }

    private func handle(_ connection: NWConnection, header: Data) {
        let request = String(decoding: header, as: UTF8.self)
            .components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
        guard request.count == 3, request[0] == "GET", request[1].first == "/",
              let callback = URLComponents(string: "http://127.0.0.1" + request[1]),
              callback.path == callbackPath,
              callback.queryItems?.first(where: { $0.name == "state" })?.value == state else {
            respond(connection, status: "404 Not Found", body: "")
            return
        }
        guard let events, completionConnection == nil, !isCancelled else {
            respond(connection, status: "409 Conflict", body: "")
            return
        }
        completionConnection = connection
        let error = callback.queryItems?.first(where: { $0.name == "error" })?.value
        let code = callback.queryItems?.first(where: { $0.name == "code" })?.value
        if error == nil, let code, !code.isEmpty {
            events.yield(.code(code))
            events.finish()
        } else if error == "access_denied" {
            isCancelled = true
            events.finish(throwing: FrameCloudDrive.Failure.cancelled)
        } else {
            events.finish(throwing: FrameCloudDrive.Failure.authorization)
        }
    }

    private func respond(_ connection: NWConnection, status: String, body: String) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n" +
            "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" +
            "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        send(Data(response.utf8), on: connection)
    }

    private func send(_ response: Data, on connection: NWConnection) {
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}
