import Foundation
import Testing
@testable import ToolDockCore

@Suite("ShellCommandBuilder")
struct ShellCommandBuilderTests {
    @Test("singleQuote handles plain strings, spaces, and shell metacharacters")
    func singleQuoteEscaping() {
        #expect(ShellCommandBuilder.singleQuote("postgres") == "'postgres'")
        #expect(ShellCommandBuilder.singleQuote("my container") == "'my container'")
        #expect(ShellCommandBuilder.singleQuote("a'b") == "'a'\\''b'")
        #expect(ShellCommandBuilder.singleQuote("$(rm -rf /)") == "'$(rm -rf /)'")
        #expect(ShellCommandBuilder.singleQuote("`whoami`") == "'`whoami`'")
        #expect(ShellCommandBuilder.singleQuote("app;echo pwned") == "'app;echo pwned'")
        #expect(ShellCommandBuilder.singleQuote("") == "''")
    }

    @Test("buildContainerShellScript omits --connection for nil, empty, and default machine")
    func omitsConnectionForDefaultMachine() {
        let expectedExec = "podman exec -it 'redis' sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'"

        for machine: String? in [nil, "", "   ", AppSettings.defaultPodmanMachineName] {
            let script = ShellCommandBuilder.buildContainerShellScript(
                containerName: "redis",
                machineName: machine
            )
            let lines = script.split(separator: "\n", omittingEmptySubsequences: false)
            #expect(lines[0] == "#!/bin/zsh -l")
            #expect(lines[1] == "export PATH=\"/opt/homebrew/bin:/usr/local/bin:/opt/podman/bin:$PATH\"")
            #expect(lines[2] == "rm -f -- \"$0\"")
            #expect(lines[3] == Substring(expectedExec))
            #expect(script.hasSuffix("\n"))
            #expect(!script.contains("--connection"))
        }
    }

    @Test("buildContainerShellScript includes escaped --connection for non-default machine")
    func includesEscapedConnectionForCustomMachine() {
        let script = ShellCommandBuilder.buildContainerShellScript(
            containerName: "dev db",
            machineName: "work's vm; `id`"
        )
        #expect(script.contains("--connection 'work'\\''s vm; `id`'"))
        #expect(script.contains("exec -it 'dev db' sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'"))
    }

    @Test("buildContainerShellScript safely quotes injection attempts in container name")
    func escapesInjectionInContainerName() {
        let adversarial = "web'; touch /tmp/pwned; echo $(id) `uname`"
        let script = ShellCommandBuilder.buildContainerShellScript(
            containerName: adversarial,
            machineName: nil
        )
        let quoted = "'web'\\''; touch /tmp/pwned; echo $(id) `uname`'"
        #expect(script.contains("podman exec -it \(quoted) sh -c"))
    }
}
