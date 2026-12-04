import Foundation
import XCTest
@testable import RepoManCore

final class GA4TrafficTests: XCTestCase {
    func testMissingConfigurationDisablesTraffic() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertNil(try GA4TrafficConfiguration.load(from: url))
    }

    func testSharedPropertyUsesConfiguredHostnames() throws {
        let config = GA4TrafficConfiguration(reportReader: "/core", repositories: [
            "owner/site": .init(propertyId: "123", hostnames: ["site.example", "www.site.example"]),
            "owner/other": .init(propertyId: "123", hostnames: ["other.example"])
        ])
        let historical = try XCTUnwrap(config.reportBinding(for: "owner/site"))
        XCTAssertEqual(historical.reader, "/core")
        XCTAssertEqual(historical.hostnames, ["site.example", "www.site.example"])
        XCTAssertEqual(config.reportBinding(for: "owner/other")?.hostnames, ["other.example"])
    }

    func testReaderArgumentsSupportSharedRunnerWithoutAShellWrapper() throws {
        let data = Data(#"{"reportReader":"/runner","reportArguments":["--profile","read","run","--","python","report.py","--request-json","{property}"],"realtimeReader":"/legacy-realtime-reader","realtimeArguments":["--profile","live","run","--","python","report.py","--request-realtime-json","{property}"],"repositories":{"owner/site":{"propertyId":"123","streamIds":["456"]}}}"#.utf8)
        let config = try JSONDecoder().decode(GA4TrafficConfiguration.self, from: data)
        XCTAssertEqual(try XCTUnwrap(config.reportBinding(for: "owner/site")).arguments,
                       ["--profile", "read", "run", "--", "python", "report.py", "--request-json", "{property}"])
        XCTAssertEqual(try XCTUnwrap(config.reportBinding(for: "owner/site")).reader, "/runner")
        let overviewConfig = GA4TrafficConfiguration(reportReader: "/runner",
            reportArguments: ["--profile", "read", "run", "--", "python", "report.py", "--request-json", "{property}"],
            repositories: ["owner/site": .init(propertyId: "123", hostnames: ["site.example"])])
        XCTAssertEqual(try XCTUnwrap(WebsiteTrafficSite.sites(in: overviewConfig, repository: "owner/site").first?.query).arguments,
                       overviewConfig.reportArguments)
        for invalid in [[], ["--request-json"], ["{property}", "{property}"], ["prefix-{property}"], ["{property}", "bad\nargument"]] {
            let invalidConfig = GA4TrafficConfiguration(reportReader: "/runner",
                reportArguments: invalid, repositories: ["owner/site": .init(propertyId: "123", hostnames: nil)])
            XCTAssertNil(invalidConfig.reportBinding(for: "owner/site"))
        }
    }
}
