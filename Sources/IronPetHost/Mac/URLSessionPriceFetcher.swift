import Foundation
import IronPetCore

/// The price list request: a plain GET with no cookies, no identifier and no query. `If-None-Match` is the only header besides the
/// system's own, and the answer 304 means the saved list is current.
package struct URLSessionPriceFetcher: DesktopPriceFetching {
    package init() {}

    package func fetch(_ url: URL, etag: String?) async throws -> DesktopPriceResponse {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        let (data, response) = try await URLSession(configuration: configuration).data(for: request)
        let http = response as? HTTPURLResponse
        return DesktopPriceResponse(status: http?.statusCode ?? 0, data: data, etag: http?.value(forHTTPHeaderField: "ETag"))
    }
}
