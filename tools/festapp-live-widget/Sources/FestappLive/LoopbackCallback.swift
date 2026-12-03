import FestappLiveCore
import Foundation
import Network

struct BrowserCallback: Sendable {
    let code: String
    let redirect: URL
}

@MainActor
func authorizeInBrowser(_ attempt: WidgetAuthorization, timeoutSeconds: Int = 300, open: (URL) -> Bool) async throws -> BrowserCallback {
    enum Event: Sendable {
        case listening(NWEndpoint.Port)
        case callback(String)
    }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let queue = DispatchQueue(label: "net.festapp.live-widget.callback")
    let (events, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready:
            if let port = listener?.port { continuation.yield(.listening(port)) }
            else { continuation.finish(throwing: FestappFailure.browser) }
        case .failed: continuation.finish(throwing: FestappFailure.browser)
        default: break
        }
    }
    listener.newConnectionHandler = { connection in
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
        receiveHeader(on: connection) { line in
            let tokens = line.split(separator: " ")
            guard tokens.count == 3, tokens[0] == "GET", tokens[2].hasPrefix("HTTP/1."),
                  let result = attempt.parseCallback(target: String(tokens[1])) else {
                reply(connection, accepted: false) { }
                return
            }
            reply(connection, accepted: true) {
                switch result {
                case .success(let code): continuation.yield(.callback(code))
                case .failure(let failure): continuation.finish(throwing: failure)
                }
            }
        }
    }
    let timeout = DispatchWorkItem { continuation.finish(throwing: FestappFailure.callbackTimeout) }
    queue.asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeout)
    defer {
        timeout.cancel()
        listener.cancel()
        continuation.finish()
    }
    listener.start(queue: queue)
    var redirect: URL?
    for try await event in events {
        try Task.checkCancellation()
        switch event {
        case .listening(let port):
            let callback = URL(string: "http://127.0.0.1:\(port.rawValue)\(WidgetAuthorization.callbackPath)")!
            redirect = callback
            guard open(attempt.authorizationURL(redirect: callback)) else { throw FestappFailure.browser }
        case .callback(let code):
            if let redirect { return BrowserCallback(code: code, redirect: redirect) }
        }
    }
    try Task.checkCancellation()
    throw FestappFailure.browser
}

private func receiveHeader(on connection: NWConnection, bytes: Data = Data(), complete: @escaping @Sendable (String) -> Void) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, finished, error in
        let received = bytes + (data ?? Data())
        guard received.count <= 8192, error == nil else { connection.cancel(); return }
        if let end = received.range(of: Data("\r\n\r\n".utf8)),
           let header = String(data: received[..<end.lowerBound], encoding: .utf8),
           let line = header.components(separatedBy: "\r\n").first {
            complete(line)
        } else if finished {
            connection.cancel()
        } else {
            receiveHeader(on: connection, bytes: received, complete: complete)
        }
    }
}

private func reply(_ connection: NWConnection, accepted: Bool, complete: @escaping @Sendable () -> Void) {
    let title = accepted ? "Vraťte se do Festapp Live" : "Neplatný požadavek"
    let body = Data("<!doctype html><html lang=cs><meta charset=utf-8><title>Festapp Live</title><p>\(title)</p></html>".utf8)
    let status = accepted ? "200 OK" : "400 Bad Request"
    let headers = Data("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\n\r\n".utf8)
    connection.send(content: headers + body, completion: .contentProcessed { _ in
        connection.cancel()
        complete()
    })
}
