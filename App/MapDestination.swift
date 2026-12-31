import Foundation

enum MapDestination {
    enum Problem: Error { case invalid }
    static func supported(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil, let host = url.host?.lowercased() else { return false }
        if host == "maps.app.goo.gl" || host == "maps.google.com" || host == "maps.google.co.in" { return true }
        if host == "goo.gl" { return url.path.hasPrefix("/maps/") }
        return ["google.com","www.google.com","google.co.in","www.google.co.in"].contains(host)
            && (url.path == "/maps" || url.path.hasPrefix("/maps/"))
    }

    static func point(_ value: String) -> (Double,Double)? {
        let components = value.split(separator:",",omittingEmptySubsequences:false)
        guard components.count == 2,
              let a = Double(components[0].trimmingCharacters(in: .whitespaces)),
              let b = Double(components[1].trimmingCharacters(in: .whitespaces)),
              (-90...90).contains(a), (-180...180).contains(b) else { return nil }
        return (a,b)
    }

    static func extract(_ url: URL) -> String? {
        guard supported(url), let parts = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return nil }
        let items = parts.queryItems ?? []
        for key in ["destination","daddr","query","q"] {
            if let raw = items.first(where: { $0.name == key })?.value, !raw.isEmpty,
               !raw.hasPrefix("place_id:"), !raw.hasPrefix("loc:0,0") {
                return raw.replacingOccurrences(of:"+",with:" ").trimmingCharacters(in:.whitespacesAndNewlines)
            }
        }
        // The @lat,lng segment is the camera position, not necessarily the pin.
        let path = parts.path.split(separator:"/",omittingEmptySubsequences:false).map(String.init)
        if let i = path.firstIndex(of:"dir"), i+2 < path.count {
            let stops = path.dropFirst(i+1).prefix { !$0.hasPrefix("@") && !$0.hasPrefix("data=") }
            guard stops.count >= 2, let final = stops.last, !final.isEmpty else { return nil }
            return final.replacingOccurrences(of:"+",with:" ")
        }
        let fields = parts.path.components(separatedBy:"!")
        for i in fields.indices.reversed() where fields[i].hasPrefix("3d") && i+1 < fields.count && fields[i+1].hasPrefix("4d") {
            let pair = String(fields[i].dropFirst(2)) + "," + String(fields[i+1].dropFirst(2))
            if point(pair) != nil { return pair }
        }
        if let i = path.firstIndex(of:"place"), i+1 < path.count {
            let name = path[i+1].replacingOccurrences(of:"+",with:" ")
            if !name.isEmpty && !name.hasPrefix("@") { return name }
        }
        return nil
    }
}

final class GooglePinResolver: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Inspect Location first. Never follow an unchecked redirect.
        completionHandler(nil)
    }

    func resolve(_ url: URL) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 8
        let session = URLSession(configuration:config,delegate:self,delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        var link = url
        for _ in 0..<4 {
            guard MapDestination.supported(link) else { throw MapDestination.Problem.invalid }
            if let value = MapDestination.extract(link) { return value }
            guard ["maps.app.goo.gl","goo.gl"].contains(link.host?.lowercased() ?? "") else { break }
            var request = URLRequest(url:link)
            request.httpMethod = "HEAD"
            let (_, response) = try await session.data(for:request)
            guard let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField:"Location"),
                  let next = URL(string:location,relativeTo:link)?.absoluteURL else { break }
            link = next
        }
        throw MapDestination.Problem.invalid
    }
}
