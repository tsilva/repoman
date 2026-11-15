import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import XCTest
@testable import RepoManCore

final class RepositoryBrandingCompatibilityTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoManBranding-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try GitRunner.run(["init", "-b", "main"], at: root)
        try png("logo.png")
        try png("image-assets/source.png")
        try png("assets/favicon-16.png")
        try png("assets/favicon-32.png")
        try png("assets/social.png", width: 1200, height: 630)
        try png("macos/AppIcon.png")
        try write("README.md", "![Logo](logo.png)\n")
        try write("assets/site.webmanifest", "{}")
        try write("assets/favicon.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 32\"><path d=\"M0 0h32v32H0z\"/></svg>")
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testAliasesAndMultipleExportsPreserveEveryRecordedFingerprint() async throws {
        var object = try record()
        var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
        exports += [try export("favicon", "assets/favicon-32.png"), try export("favicon-svg", "assets/favicon.svg"),
                    try export("brand-logo", "assets/brand-logo.png", create: true),
                    try export("brand-icon", "assets/brand-icon.png", create: true),
                    try export("app-icon", "assets/app-icon.png", create: true),
                    try export("apple-touch-icon", "assets/touch.png", create: true),
                    try export("install-icon", "assets/install.png", create: true),
                    try export("maskable-install-icon", "assets/maskable.png", create: true),
                    try export("web-manifest", "assets/site.webmanifest")]
        object["exports"] = exports
        try save(object)
        let report = try await inspect()
        XCTAssertEqual(report.status(for: "branding.assets"), .passed)
        XCTAssertEqual(report.status(for: "branding.provenance"), .passed)
        // Synthetic metadata tests acceptance only, never authentic generation.
        try write("assets/site.webmanifest", "{\"changed\":true}")
        let changed = try await inspect()
        XCTAssertTrue(changed.findings().contains { $0.subject == "assets/site.webmanifest" && $0.title == "Branding fingerprint changed" })
    }

    func testAdditionalExportsAreCheckedAndAnyValidFaviconVariantCanServeTheRole() async throws {
        var object = try record()
        var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
        exports.removeAll { $0["role"] as? String == "favicon" }
        var changed = try export("favicon", "assets/favicon-16.png")
        changed["sha256"] = String(repeating: "0", count: 64)
        object["exports"] = exports + [changed]
        object["additionalExports"] = [try export("favicon", "assets/favicon-32.png"), try export("web-manifest", "assets/site.webmanifest")]
        try save(object)
        let report = try await inspect()
        XCTAssertEqual(report.status(for: "branding.assets"), .passed)
        XCTAssertTrue(report.findings().contains { $0.subject == "assets/favicon-16.png" && $0.title == "Branding fingerprint changed" })
    }

    func testMissingGenerationEvidenceRemainsUnknownAfterCompatibleParsing() async throws {
        var object = try record()
        object["sources"] = [["path": "image-assets/source.png", "sha256": try digest("image-assets/source.png")]]
        try save(object)
        let report = try await inspect()
        XCTAssertEqual(report.status(for: "branding.assets"), .passed)
        XCTAssertEqual(report.status(for: "branding.provenance"), .incomplete)
        XCTAssertTrue(report.findings().isEmpty)
        XCTAssertTrue(report.unavailableChecks["branding.provenance"]?.contains("Exact model") == true)
    }

    func testDateOnlyAndUnverifiableTimesPreserveFingerprintInspection() async throws {
        for time in ["2026-11-03", "unknown", "2026-11-03T12:00:00"] {
            var object = try record()
            var sources = try XCTUnwrap(object["sources"] as? [[String: Any]])
            sources[0]["generatedAt"] = time; object["sources"] = sources
            var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
            exports[0]["sha256"] = String(repeating: "0", count: 64); object["exports"] = exports
            try save(object)
            let report = try await inspect()
            XCTAssertEqual(report.status(for: "branding.assets"), .passed)
            XCTAssertEqual(report.status(for: "branding.provenance"), .incomplete)
            XCTAssertTrue(report.findings().contains { $0.subject == "logo.png" && $0.title == "Branding fingerprint changed" })
            XCTAssertTrue(report.unavailableChecks["branding.provenance"]?.contains("Exact model") == true)
        }
    }

    func testFractionalTimestampAndGenericAdditionalRolesAreCompatible() async throws {
        var object = try record()
        var sources = try XCTUnwrap(object["sources"] as? [[String: Any]])
        sources[0]["generatedAt"] = "2026-11-03T12:00:00.123Z"; object["sources"] = sources
        object["additionalExports"] = [try export("logo", "assets/generic-logo.png", create: true),
                                        try export("icon", "assets/generic-icon.png", create: true)]
        try save(object)
        let report = try await inspect()
        XCTAssertEqual(report.status(for: "branding.assets"), .passed)
        XCTAssertEqual(report.status(for: "branding.provenance"), .passed)
    }

    func testAuxiliaryWebIconsDoNotSatisfyNativeAppleRequirement() async throws {
        var object = try record()
        var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
        exports.removeAll { $0["role"] as? String == "macos-app-icon" }
        exports.append(try export("apple-touch-icon", "macos/AppIcon.png"))
        object["exports"] = exports
        try save(object)
        let report = try await inspect()
        XCTAssertTrue(report.findings().contains { $0.checkID == "branding.assets" && $0.subject == "apple-icon" })
        XCTAssertEqual(report.status(for: "branding.provenance"), .incomplete)
    }

    func testUnsupportedRolesPathsAndDuplicatePathsRemainIncomplete() async throws {
        for (key, value) in [("role", "unknown-platform-role"), ("path", "../outside.png"),
                             ("path", "/outside.png"), ("source", "../source.png")] {
            var object = try record()
            var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
            exports[0][key] = value; object["exports"] = exports
            try save(object)
            let report = try await inspect()
            XCTAssertEqual(report.status(for: "branding.provenance"), .incomplete)
        }
        var object = try record()
        object["additionalExports"] = [try export("favicon-svg", "assets/favicon-16.png")]
        try save(object)
        let duplicate = try await inspect()
        XCTAssertEqual(duplicate.status(for: "branding.provenance"), .incomplete)
    }

    func testMissingExportsUndeclaredSourcesAndUnusedSourceFingerprintsStayVisible() async throws {
        var object = try record()
        var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
        exports[0]["source"] = "image-assets/undeclared.png"
        exports.append(["role": "brand-icon", "path": "assets/missing.png", "sha256": String(repeating: "0", count: 64), "source": "image-assets/source.png"])
        object["exports"] = exports
        try png("image-assets/historical.png")
        var sources = try XCTUnwrap(object["sources"] as? [[String: Any]])
        sources.append(["path": "image-assets/historical.png", "sha256": String(repeating: "0", count: 64)])
        object["sources"] = sources
        try save(object)
        let report = try await inspect()
        XCTAssertEqual(report.status(for: "branding.provenance"), .incomplete)
        XCTAssertTrue(report.findings().contains { $0.title == "Branding source is undeclared" })
        XCTAssertTrue(report.findings().contains { $0.subject == "assets/missing.png" && $0.title == "Branding file missing from Git" })
        XCTAssertTrue(report.findings().contains { $0.subject == "image-assets/historical.png" && $0.title == "Branding fingerprint changed" })
    }

    func testExtraReadmeVariantCannotHideInvalidRootDeclaration() async throws {
        var object = try record()
        var exports = try XCTUnwrap(object["exports"] as? [[String: Any]])
        exports.append(try export("readme-logo", "assets/readme-variant.png", create: true))
        object["exports"] = exports
        try save(object)
        let report = try await inspect()
        XCTAssertTrue(report.findings().contains { $0.checkID == "branding.assets" && $0.title == "README logo declaration is invalid" })
    }

    func testLinkedExportCannotReadOutsideRepository() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("branding-outside-" + UUID().uuidString)
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = root.appendingPathComponent("assets/linked.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        var object = try record()
        object["additionalExports"] = [["role": "brand-icon", "path": "assets/linked.png", "sha256": String(repeating: "0", count: 64), "source": "image-assets/source.png"]]
        try save(object)
        let report = try await inspect()
        XCTAssertEqual(report.status(for: "branding.provenance"), .incomplete)
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
    }

    private func record() throws -> [String: Any] {
        ["version": 1, "profiles": ["web", "apple"],
         "sources": [["path": "image-assets/source.png", "sha256": try digest("image-assets/source.png"),
                      "model": "gpt-image-2.5-sunburst-2026-09-08", "generatedAt": "2026-11-03T12:00:00Z",
                      "evidence": "Synthetic parser fixture only; no actual generation claim"]],
         "exports": [try export("readme-logo", "logo.png"), try export("favicon", "assets/favicon-16.png"),
                     try export("social-preview", "assets/social.png"), try export("macos-app-icon", "macos/AppIcon.png")]]
    }
    private func export(_ role: String, _ path: String, create: Bool = false) throws -> [String: Any] {
        if create { try png(path) }
        return ["role": role, "path": path, "sha256": try digest(path), "source": "image-assets/source.png"]
    }
    private func save(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: root.appendingPathComponent("image-assets/provenance.json"))
        _ = try GitRunner.run(["add", "."], at: root)
    }
    private func digest(_ path: String) throws -> String {
        SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(path))).map { String(format: "%02x", $0) }.joined()
    }
    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func png(_ path: String, width: Int = 32, height: Int = 32) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
    private func inspect() async throws -> RepositoryInspectionReport {
        let source = try Data(contentsOf: root.appendingPathComponent("image-assets/provenance.json"))
        let index = try Data(contentsOf: root.appendingPathComponent(".git/index"))
        let snapshot = try GitRepositoryScanner.scan(root, includeDetails: false)
        let report = await RepositoryIssueCatalog(checks: RepositoryBrandingChecks.checks()).inspect(snapshot)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("image-assets/provenance.json")), source)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".git/index")), index)
        return report
    }
}
