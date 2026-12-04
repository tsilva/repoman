import Foundation

struct GA4TrafficConfiguration: Decodable, Sendable {
    let reportReader: String
    let reportArguments: [String]?
    let repositories: [String: Binding]

    init(reportReader: String, reportArguments: [String]? = nil, repositories: [String: Binding]) {
        self.reportReader = reportReader
        self.reportArguments = reportArguments
        self.repositories = repositories
    }

    struct Binding: Decodable, Sendable {
        let propertyId: String
        let hostnames: [String]?
    }

    static func repositoryKey(for remote: String?) -> String? {
        GitHubCI.repository(remote).map { "\($0.owner)/\($0.name)".lowercased() }
    }

    static func load(from url: URL) throws -> Self? {
        let input: FileHandle
        do {
            guard try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw GA4TrafficError.invalidConfiguration
            }
            input = try FileHandle(forReadingFrom: url)
        }
        catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        }
        defer { try? input.close() }
        let limit = 128 * 1024
        let data = try input.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw GA4TrafficError.invalidConfiguration }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    struct ReportBinding {
        let reader: String
        let propertyId: String
        let hostnames: [String]
        let arguments: [String]
    }

    func reportBinding(for repository: String) -> ReportBinding? {
        guard let binding = repositories[repository],
              binding.propertyId.range(of: #"^[1-9][0-9]{0,19}$"#, options: .regularExpression) != nil else { return nil }
        let hosts = binding.hostnames ?? []
        guard binding.hostnames?.isEmpty != true, hosts.count <= 12,
              hosts.allSatisfy({ $0.utf8.count <= 253 && $0.range(of: #"^[a-zA-Z0-9]+([a-zA-Z0-9.-]*[a-zA-Z0-9])?$"#, options: .regularExpression) != nil }),
              let arguments = Self.readerArguments(reportArguments) else { return nil }
        return ReportBinding(reader: reportReader, propertyId: binding.propertyId,
                             hostnames: Set(hosts.map { $0.lowercased() }).sorted(), arguments: arguments)
    }

    private static func readerArguments(_ value: [String]?) -> [String]? {
        let arguments = value ?? ["--request-json", "{property}"]
        guard arguments.count <= 64, arguments.filter({ $0 == "{property}" }).count == 1,
              arguments.allSatisfy({ $0.utf8.count <= 4096 && !$0.contains("\0") && !$0.contains("\n") &&
                  ($0 == "{property}" || (!$0.contains("{") && !$0.contains("}"))) }) else { return nil }
        return arguments
    }
}

enum GA4TrafficError: Error {
    case invalidConfiguration, readerUnavailable, invalidReport
}

enum GA4TrafficFilter {
    /// Apply before aggregation so distinct users and every derived metric share the same audience.
    static func excludingPortugal(matching scope: [String: Any]? = nil) -> [String: Any] {
        let exclusion: [String: Any] = ["notExpression": ["filter": [
            "fieldName": "countryId",
            "stringFilter": ["matchType": "EXACT", "value": "PT", "caseSensitive": false]
        ]]]
        guard let scope else { return exclusion }
        return ["andGroup": ["expressions": [scope, exclusion]]]
    }
}
