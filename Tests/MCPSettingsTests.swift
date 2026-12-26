import XCTest
import SwiftUI
@testable import Pitwall

@MainActor
final class MCPSettingsTests: XCTestCase {
    func testCheckSignInAndRefresh() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let cli = home.appendingPathComponent("client")
        try """
        #!/bin/sh
        set -eu
        if [ "$1" = app-server ]; then
            read -r init
            read -r initialized
            read -r request
            echo '{"id":2,"result":{"data":[{"name":"docs","authStatus":"notLoggedIn"}]}}'
        elif [ "$2" = login ]; then
            [ "$4" = docs ] && touch signed-in
        elif [ -e signed-in ]; then
            echo 'docs: https://example.com - ✔ Connected'
            touch refreshed
        else
            echo 'docs: https://example.com - ! Needs authentication'
        fi
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let inventory = MCPInventory(home: home, binaries: [.claude: cli.path, .codex: cli.path])
        let settings = ToolsSettings(board: Board(name: "Pitwall", root: home.path), inventory: inventory)
        let host = NSHostingView(rootView: settings.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 473, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        func button(_ label: String) -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            let children = (host.accessibilityChildren() ?? []) as [AnyObject]
            return children.first { $0.accessibilityLabel?() == label }
        }
        func waitFor(_ label: String) async throws -> AnyObject {
            let deadline = ContinuousClock.now + .seconds(5)
            while button(label) == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            return try XCTUnwrap(button(label), label)
        }
        let check = try await waitFor("Check servers")
        XCTAssertEqual(check.accessibilityPerformPress?(), true)
        let claude = "Sign in to docs with Claude Code"
        let codex = "Sign in to docs with Codex"
        _ = try await waitFor(codex)
        let login = try await waitFor(claude)
        _ = try await waitFor("Check servers")
        XCTAssertEqual(login.accessibilityPerformPress?(), true)
        let deadline = ContinuousClock.now + .seconds(5)
        while button(claude) != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("refreshed").path))
        XCTAssertNil(button(claude))
        XCTAssertNotNil(button(codex))
    }
}
