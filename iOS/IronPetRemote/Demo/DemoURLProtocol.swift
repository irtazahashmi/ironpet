import Foundation

/// Answers every request of the demo client from its `DemoMac`, inside the app. It is the only protocol of that session
/// (`IronPetClient(protocolClasses:)`), so a request it does not know gets a 404 from it and never falls through to the network.
final class DemoURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var macs: [String: WeakMac] = [:] // Every access holds `lock`.

    /// Weak, so a demo that ended is gone even if a request is still in flight.
    private struct WeakMac { weak var mac: DemoMac? }

    static func register(_ mac: DemoMac) { lock.lock(); macs[mac.host] = WeakMac(mac: mac); lock.unlock() }
    static func unregister(_ mac: DemoMac) { lock.lock(); macs[mac.host] = nil; lock.unlock() }
    private static func mac(for host: String?) -> DemoMac? { lock.lock(); defer { lock.unlock() }; return host.flatMap { macs[$0]?.mac } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return client?.urlProtocol(self, didFailWithError: URLError(.badURL)) ?? () }
        let answer = Self.mac(for: url.host)?.respond(method: request.httpMethod ?? "GET", url: url, headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request))
            ?? DemoResponse(status: 404, body: Data(#"{"error":{"code":"not_found","message":"The demo has ended."}}"#.utf8))
        var headers = answer.headers
        headers["Content-Type"] = answer.contentType
        headers["Content-Length"] = String(answer.body.count)
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession moves a body into a stream before it reaches a protocol, so read it from there.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
