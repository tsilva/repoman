import Foundation
import XCTest
@testable import RepoManCore

final class GitHubVaultTests: XCTestCase {
    var root: URL!
    var ca: URL!
    var environment: [String: String]!
    let arguments = ["api", "--hostname", "github.com", "--method", "GET", "repos/fixture/synthetic"]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ca = root.appendingPathComponent("synthetic-public-ca.pem")
        try "Synthetic public CA fixture; no credential.".write(to: ca, atomically: true, encoding: .utf8)
        environment = [GitHubVault.variable: GitHubVault.marker, "GH_TOKEN": GitHubVault.placeholder,
                       "INFISICAL_AGENT_VAULT_URL": "https://app.infisical.com",
                       "HTTP_PROXY": "http://vault:synthetic-session@127.0.0.1:8283",
                       "HTTPS_PROXY": "http://vault:synthetic-session@127.0.0.1:8283", "SSL_CERT_FILE": ca.path,
                       "HOME": root.path, "PATH": "/unreviewed/path", "GH_DEBUG": "api",
                       "OPENROUTER_API_KEY": "fake-unrelated-secret", "INFISICAL_TOKEN": "fake-admin-token",
                       "GH_HTTP_UNIX_SOCKET": "/unreviewed/socket", "GH_CONFIG_DIR": "/unreviewed/login"]
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func stub(_ body: String) throws -> URL {
        let file = root.appendingPathComponent(UUID().uuidString)
        try ("#!/bin/sh\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    func testActualProcessReceivesOnlyPlaceholderAndReviewedProxyEnvironment() throws {
        let executable = try stub("""
        [ "$GH_TOKEN" = repoman_github_proxy_placeholder ] || exit 9
        [ "$GH_CONFIG_DIR" = /var/empty/repoman-agent-vault ] || exit 9
        [ "$GH_PROMPT_DISABLED" = 1 ] || exit 9
        [ "$SSL_CERT_FILE" = '\(ca.path)' ] || exit 9
        [ "$HTTPS_PROXY" = "$HTTP_PROXY" ] || exit 9
        [ -z "$OPENROUTER_API_KEY$INFISICAL_TOKEN$GH_DEBUG$GH_HTTP_UNIX_SOCKET" ] || exit 9
        printf '{"name":"synthetic"}'
        """)
        let data = try GitHubCLI.run(arguments, executable: executable, environment: environment, githubAuthentication: true)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: String])?["name"], "synthetic")
    }

    func testMissingOrWrongNativeBindingsFailBeforeClientStarts() throws {
        let receipt = root.appendingPathComponent("started")
        let executable = try stub("touch '\(receipt.path)'\nprintf '{}'\n")
        for key in [GitHubVault.variable, "GH_TOKEN", "INFISICAL_AGENT_VAULT_URL", "HTTP_PROXY", "HTTPS_PROXY", "SSL_CERT_FILE"] {
            var changed = environment!
            changed[key] = nil
            XCTAssertThrowsError(try GitHubCLI.run(arguments, executable: executable, environment: changed, githubAuthentication: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        }
        for (key, value) in [(GitHubVault.variable, "wrong"), ("GH_TOKEN", "fake-real-token"),
                             ("INFISICAL_AGENT_VAULT_URL", "https://attacker.invalid"),
                             ("HTTP_PROXY", "http://different.invalid"), ("NO_PROXY", "github.com"),
                             ("no_proxy", "*"), ("ALL_PROXY", "http://other.invalid"),
                             ("http_proxy", "http://other.invalid"), ("GITHUB_TOKEN", "fake-real-token"),
                             ("GH_ENTERPRISE_TOKEN", "fake-real-token")] {
            var changed = environment!; changed[key] = value
            XCTAssertThrowsError(try GitHubCLI.run(arguments, executable: executable, environment: changed, githubAuthentication: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        }
    }

    func testInvalidProxyDestinationsAndCredentialsAreRejected() throws {
        for proxy in ["http://127.0.0.1:8283", "http://u:s@127.0.0.1:8284", "http://u:s@localhost:8283",
                      "https://u:s@127.0.0.1:8283", "http://u:s@attacker.invalid:8283",
                      "http://u:s@127.0.0.1:8283/path", "http://u:s@127.0.0.1:8283/?redirect=1"] {
            var changed = environment!; changed["HTTP_PROXY"] = proxy; changed["HTTPS_PROXY"] = proxy
            XCTAssertThrowsError(try GitHubVault.environment(changed, arguments: arguments))
        }
    }

    func testUnsafeCAPathsFailExplicitly() throws {
        let link = root.appendingPathComponent("symlink.pem")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: ca)
        for path in ["relative.pem", root.path, root.appendingPathComponent("missing").path, link.path] {
            var changed = environment!; changed["SSL_CERT_FILE"] = path
            XCTAssertThrowsError(try GitHubVault.environment(changed, arguments: arguments))
        }
    }

    func testKnownProgrammaticGraphQLQueriesRemainSupported() throws {
        for query in GitHubVault.queries {
            var args = ["api", "graphql", "--hostname", "github.com", "-f", "query=" + query, "--raw-field", "owner=fixture"]
            switch query {
            case OwnerCheckPolicy.treeQuery: break
            case OwnerCheckPolicy.blobQuery: args += ["--raw-field", "ref=\(String(repeating: "a", count: 40)):.repoman.json"]
            default: args += ["--raw-field", "name=synthetic"]
            }
            XCTAssertNotNil(try GitHubVault.environment(environment, arguments: args))
        }
    }

    func testMutationAuthCommandsSecretFilesHeadersAndOtherHostsAreRejected() throws {
        let commands = [["auth", "token"], ["api", "graphql", "--hostname", "github.com", "-f", "query=mutation { deleteRepository(input:{}) { clientMutationId } }"],
                        ["api", "graphql", "--hostname", "github.com", "--input", "credential.json"],
                        ["api", "--hostname", "attacker.invalid", "repos/fixture/synthetic"],
                        ["api", "--hostname", "github.com", "https://attacker.invalid"],
                        ["api", "--hostname", "github.com", "--method", "DELETE", "repos/fixture/synthetic"],
                        ["api", "--hostname", "github.com", "-H", "Authorization: fake-secret", "repos/fixture/synthetic"],
                        ["api", "--hostname", "github.com", "app/installations/1/access_tokens"],
                        ["api", "--hostname", "github.com", "repos/../synthetic"],
                        ["api", "--hostname", "github.com", "repos/fixture/synthetic/contents/private.pem"]]
        for command in commands { XCTAssertThrowsError(try GitHubVault.environment(environment, arguments: command)) }
    }

    func testExistingReadOnlyRestRequestsAndFixedHeadersRemainSupported() throws {
        for endpoint in ["repos/fixture/synthetic", "/repos/fixture/synthetic/actions/permissions",
                         "repos/fixture/synthetic/actions/permissions/selected-actions", "/advisories/GHSA-test-test-test"] {
            XCTAssertNoThrow(try GitHubVault.validate(["api", "--hostname", "github.com", "--method", "GET", endpoint,
                "-H", "Accept: application/vnd.github+json", "-H", "X-GitHub-Api-Version: 2026-03-10"]))
        }
    }

    func testProviderDiagnosticsNeverReachFailureMessage() throws {
        let executable = try stub("printf 'fake-provider-secret' >&2\nprintf '{\"message\":\"fake-provider-secret\"}'\nexit 1\n")
        XCTAssertThrowsError(try GitHubCLI.run(arguments, executable: executable, environment: environment, githubAuthentication: true)) { error in
            XCTAssertFalse(error.localizedDescription.contains("fake-provider-secret"))
            XCTAssertEqual(error.localizedDescription, GitHubVault.failure)
        }
    }

    func testGraphQLDiagnosticsAreRedactedAndPartialCountsPreserved() throws {
        let query = GitHubRepositoryCountsQuery.query(count: 2)
        let args = ["api", "graphql", "--hostname", "github.com", "-f", "query=" + query]
        let executable = try stub("""
        printf '%s' '{"data":{"r0":{"stargazerCount":4,"forkCount":2},"r1":null},"errors":[{"message":"fake-provider-secret","extensions":{"secret":"fake-provider-secret"}}],"extensions":{"secret":"fake-provider-secret"}}'
        printf fake-provider-secret >&2
        exit 1
        """)
        let data = try GitHubCLI.run(args, executable: executable, allowPartialOutput: true,
                                     environment: environment, githubAuthentication: true)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fake-provider-secret"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let values = try XCTUnwrap(json["data"] as? [String: Any])
        XCTAssertEqual((values["r0"] as? [String: Int])?["stargazerCount"], 4)
        XCTAssertTrue(values["r1"] is NSNull)
    }

    func testServiceFailureDoesNotBecomePartialCountsAndEmptyErrorsDoNotFail() throws {
        XCTAssertThrowsError(try GitHubVault.sanitize(Data(#"{"data":null,"errors":[{"message":"fake-secret"}]}"#.utf8), partial: true))
        let empty = try GitHubVault.sanitize(Data(#"{"data":{"repository":{}} ,"errors":[]}"#.utf8), partial: false)
        XCTAssertFalse(String(decoding: empty, as: UTF8.self).contains("provider details withheld"))
    }

    func testUnrelatedExecutableKeepsItsExistingCredentialFlow() throws {
        let executable = try stub("[ \"$EXTERNAL_FIXTURE\" = preserved ] || exit 9\nprintf '{\"external\":true}'")
        let external = ["PATH": "/usr/bin:/bin", "EXTERNAL_FIXTURE": "preserved", GitHubVault.variable: "not-a-github-session"]
        XCTAssertNoThrow(try GitHubCLI.run(["--request-json", "fixture"], executable: executable, environment: external))
    }

    func testNoNativeFlagsPreservesOperatorSelection() throws {
        XCTAssertNil(try GitHubVault.environment(["GH_TOKEN": "fake-operator-token"], arguments: arguments))
    }
}
