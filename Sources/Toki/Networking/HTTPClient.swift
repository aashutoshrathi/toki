import Foundation

func requestJSON(url: URL, headers: [String: String], timeout: TimeInterval? = nil) async throws -> Any {
    var request = URLRequest(url: url)
    if let timeout { request.timeoutInterval = timeout }
    request.setValue(appUserAgent, forHTTPHeaderField: "User-Agent")
    for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
    }

    await MainActor.run { debugLogHandler?("GET \(url.path)") }

    do {
        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let statusMsg = "\(statusCode) \(url.path)"
        await MainActor.run { debugLogHandler?(statusMsg) }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let body = String(data: data.prefix(200), encoding: .utf8) ?? "HTTP \(http.statusCode)"
            let delay = http.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            throw HTTPStatusError(statusCode: http.statusCode, body: body, retryAfterSeconds: delay)
        }
        return try JSONSerialization.jsonObject(with: data)
    } catch {
        recordAPIFailure(url, error: error)
        throw error
    }
}
