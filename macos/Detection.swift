import Foundation

struct IPReport: Decodable {
    struct Health: Decodable {
        let score: Int?
        let grade: String?
        let ipType: String?
    }
    struct Verdict: Decodable { let verdict: String? }
    let ip: String?
    let health: Health?
    let type: Verdict?

    func summary() throws -> String {
        var parts: [String] = []
        if let ip, !ip.isEmpty { parts.append(ip) }
        if let score = health?.score, (0...100).contains(score) {
            parts.append("健康分 \(score)/100")
        }
        if let grade = health?.grade, !grade.isEmpty { parts.append(grade) }
        let types = ["isp": "家宽", "mobile": "移动", "edu": "教育网", "business": "企业",
                     "hosting": "机房", "pseudo": "疑似伪家宽"]
        if let tag = type?.verdict ?? health?.ipType, let label = types[tag] { parts.append(label) }
        guard !parts.isEmpty else { throw WiFiError("检测服务返回了无法识别的报告。") }
        return parts.joined(separator: "  ·  ")
    }
}

func detectExit() async throws -> String {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 25
    configuration.httpShouldSetCookies = false
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: URL(string: "https://ipx.al/json")!)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await session.data(for: request)
    guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
        throw WiFiError("检测服务暂时不可用。")
    }
    return try JSONDecoder().decode(IPReport.self, from: data).summary()
}
