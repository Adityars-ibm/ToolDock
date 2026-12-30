import Darwin
import Foundation
import Testing
@testable import ToolDockCore

@Suite("DotEnv Loader, Parser & Path Helpers")
final class DotEnvTests {
    private let tempDir: URL

    init() throws {
        let id = String(UUID().uuidString.prefix(8))
        self.tempDir = URL(fileURLWithPath: "/tmp/tde-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Parser Grammar

    @Test("Parses valid .env syntax rules faithfully")
    func parsesValidGrammar() throws {
        let contents = [
            "\u{FEFF}# Full-line comment",
            "   # Indented comment",
            "",
            "   \t  ",
            "SIMPLE=value",
            "  export   EXPORTED_KEY =   exported_val  ",
            "export\tTAB_EXPORT=ok",
            "exportNO_SPACE=literal",
            "export=equals_value",
            "EMPTY=",
            "EMPTY_SPACES=   \t ",
            "WITH_EQUALS=a=b=c==",
            "LITERAL_DOLLAR=$HOME ${VAR} $1",
            "UNQUOTED_HASH=foo # not a comment",
            "UNQUOTED_QUOTES=foo\"bar'baz",
            "SINGLE_QUOTED=   '  raw \\n \\\" $VAR # text  '   \t",
            "SINGLE_EMPTY=''",
            "DOUBLE_EMPTY=\"\"",
            "DOUBLE_QUOTED= \t \"hello \\\"world\\\" and \\\\ slash\"   ",
            "DOUBLE_TRAILING_SLASH=\"hello\\\\\"",
            "DOUBLE_FOUR_SLASHES=\"hello\\\\\\\\\"",
            "DOUBLE_LITERAL_ESCAPES=\"line1\\nline2\\t!\\r\"",
            "DOUBLE_DOLLAR=\"${NOT_EXPANDED} # hash\"",
            "DUP=first",
            "DUP=second"
        ].joined(separator: "\r\n")

        let entries = try DotEnvParser.parseEntries(contents, sourceLabel: ".env")
        #expect(entries.count == 21)

        let dict = try DotEnvParser.parse(contents, sourceLabel: ".env")
        #expect(dict["SIMPLE"] == "value")
        #expect(dict["EXPORTED_KEY"] == "exported_val")
        #expect(dict["TAB_EXPORT"] == "ok")
        #expect(dict["exportNO_SPACE"] == "literal")
        #expect(dict["export"] == "equals_value")
        #expect(dict["EMPTY"] == "")
        #expect(dict["EMPTY_SPACES"] == "")
        #expect(dict["WITH_EQUALS"] == "a=b=c==")
        #expect(dict["LITERAL_DOLLAR"] == "$HOME ${VAR} $1")
        #expect(dict["UNQUOTED_HASH"] == "foo # not a comment")
        #expect(dict["UNQUOTED_QUOTES"] == "foo\"bar'baz")
        #expect(dict["SINGLE_QUOTED"] == "  raw \\n \\\" $VAR # text  ")
        #expect(dict["SINGLE_EMPTY"] == "")
        #expect(dict["DOUBLE_EMPTY"] == "")
        #expect(dict["DOUBLE_QUOTED"] == "hello \"world\" and \\ slash")
        #expect(dict["DOUBLE_TRAILING_SLASH"] == "hello\\")
        #expect(dict["DOUBLE_FOUR_SLASHES"] == "hello\\\\")
        #expect(dict["DOUBLE_LITERAL_ESCAPES"] == "line1\\nline2\\t!\\r")
        #expect(dict["DOUBLE_DOLLAR"] == "${NOT_EXPANDED} # hash")
        #expect(dict["DUP"] == "second")
    }

    @Test("Distinguishes escaped backslash before closing quote from escaped quote")
    func doubleQuotedBackslashEdgeCases() throws {
        let valid = try DotEnvParser.parse("KEY=\"hello\\\\\"", sourceLabel: ".env")
        #expect(valid["KEY"] == "hello\\")

        // KEY="hello\"" -> escaped quote followed by closing quote -> value is hello"
        let escapedQuote = try DotEnvParser.parse("KEY=\"hello\\\"\"", sourceLabel: ".env")
        #expect(escapedQuote["KEY"] == "hello\"")

        // KEY="hello\" -> unclosed because \" escapes the only remaining quote.
        do {
            _ = try DotEnvParser.parse("KEY=\"hello\\\"", sourceLabel: ".env")
            Issue.record("Expected unclosed quote syntax error for KEY=\"hello\\\"")
        } catch let DotEnvError.syntaxError(sourceLabel, line, _) {
            #expect(sourceLabel == ".env")
            #expect(line == 1)
        }

        // KEY="hello\\\" -> \\ becomes literal backslash, \" becomes literal quote -> unclosed!
        do {
            _ = try DotEnvParser.parse("KEY=\"hello\\\\\\\"", sourceLabel: ".env")
            Issue.record("Expected unclosed quote syntax error for KEY=\"hello\\\\\\\"")
        } catch let DotEnvError.syntaxError(_, line, _) {
            #expect(line == 1)
        }
    }

    @Test("Rejects invalid syntax with accurate 1-based line numbers")
    func rejectsInvalidSyntax() {
        let cases: [(String, Int)] = [
            ("NO_EQUALS_HERE", 1),
            ("\n\nexport", 3),
            ("BAD KEY=val", 1),
            ("=value", 1),
            ("   =value", 1),
            ("UNCLOSED_SINGLE='abc", 1),
            ("UNCLOSED_DOUBLE=\"abc", 1),
            ("MULTI='line1\nline2'", 1),
            ("MULTI=\"line1\nline2\"", 1),
            ("TRAILING_SINGLE='ok' extra", 1),
            ("TRAILING_DOUBLE=\"ok\" extra", 1),
            ("TRAILING_COMMENT=\"ok\" # nope", 1),
            ("INTERIOR_QUOTE=\"he\"llo\"", 1),
            ("OK=1\nBAD", 2),
        ]

        for (input, expectedLine) in cases {
            do {
                _ = try DotEnvParser.parse(input, sourceLabel: "test.env")
                Issue.record("Expected syntaxError for input: \(input.debugDescription)")
            } catch let DotEnvError.syntaxError(sourceLabel, line, _) {
                #expect(sourceLabel == "test.env")
                #expect(line == expectedLine)
            } catch {
                Issue.record("Unexpected error \(error) for input: \(input.debugDescription)")
            }
        }
    }

    @Test("Rejects NUL bytes in parser input with 1-based line number")
    func rejectsNulBytesInParser() {
        let input = "OK=1\nBAD=val\0ue\n"
        do {
            _ = try DotEnvParser.parse(input, sourceLabel: "nul.env")
            Issue.record("Expected containsNulByte")
        } catch let DotEnvError.containsNulByte(sourceLabel, line) {
            #expect(sourceLabel == "nul.env")
            #expect(line == 2)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("isValidKey enforces non-empty without '=', whitespace, newlines, or NUL")
    func validatesKeyNames() {
        #expect(DotEnvParser.isValidKey("PORT") == true)
        #expect(DotEnvParser.isValidKey("MY_APP.KEY-1") == true)
        #expect(DotEnvParser.isValidKey("") == false)
        #expect(DotEnvParser.isValidKey("A=B") == false)
        #expect(DotEnvParser.isValidKey("A B") == false)
        #expect(DotEnvParser.isValidKey("A\tB") == false)
        #expect(DotEnvParser.isValidKey("A\nB") == false)
        #expect(DotEnvParser.isValidKey("A\rB") == false)
        #expect(DotEnvParser.isValidKey("A\0B") == false)
    }

    @Test("Parser errors never echo raw line contents or synthetic secrets")
    func errorMessagesDoNotLeakSecrets() {
        // Synthetic dummy test fixtures only (not real credentials).
        let dummyToken = ["sk", "fake", "dummy", "9876543210"].joined(separator: "-") // ggignore
        let dummyAwsKey = ["AKIA", "EXAMPLE", "FAKE", "0001"].joined() // ggignore

        let badInputs = [
            "TOKEN=\"\(dummyToken)", // unclosed double quote
            "TOKEN='\(dummyToken)' trailing", // trailing token
            "BAD KEY=\(dummyAwsKey)", // invalid key
            "BAD \(dummyToken)=\(dummyAwsKey)",
            "\(dummyToken)_NO_EQUALS",
        ]

        for input in badInputs {
            do {
                _ = try DotEnvParser.parse(input, sourceLabel: ".env")
                Issue.record("Expected syntaxError for secret-safety case")
            } catch let error as DotEnvError {
                let description = error.localizedDescription
                #expect(!description.contains(dummyToken))
                #expect(!description.contains(dummyAwsKey))
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - DotEnvLoader Safety

    @Test("Loads and parses a valid regular .env file")
    func loaderReadsValidFile() throws {
        let envURL = tempDir.appendingPathComponent(".env")
        try Data("PORT=8080\nHOST='127.0.0.1'\n".utf8).write(to: envURL)

        let parsed = try DotEnvLoader.loadAndParse(path: envURL.path, displayPath: ".env")
        #expect(parsed == ["PORT": "8080", "HOST": "127.0.0.1"])
    }

    @Test("Loader rejects missing file")
    func loaderRejectsMissingFile() {
        let missing = tempDir.appendingPathComponent("missing.env").path
        do {
            _ = try DotEnvLoader.load(path: missing, displayPath: "missing.env")
            Issue.record("Expected fileNotFound")
        } catch let DotEnvError.fileNotFound(displayPath) {
            #expect(displayPath == "missing.env")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Loader rejects directories")
    func loaderRejectsDirectory() throws {
        let dirURL = tempDir.appendingPathComponent("env-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        do {
            _ = try DotEnvLoader.load(path: dirURL.path, displayPath: "env-dir")
            Issue.record("Expected notARegularFile")
        } catch let DotEnvError.notARegularFile(displayPath) {
            #expect(displayPath == "env-dir")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Loader rejects FIFO named pipes without blocking")
    func loaderRejectsFIFO() throws {
        let fifoPath = tempDir.appendingPathComponent("pipe.env").path
        #expect(Darwin.mkfifo(fifoPath, 0o600) == 0)

        do {
            _ = try DotEnvLoader.load(path: fifoPath, displayPath: "pipe.env")
            Issue.record("Expected notARegularFile")
        } catch let DotEnvError.notARegularFile(displayPath) {
            #expect(displayPath == "pipe.env")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Loader enforces 1 MB max file size cap")
    func loaderRejectsOversizedFile() throws {
        let bigURL = tempDir.appendingPathComponent("big.env")
        let data = Data(repeating: UInt8(ascii: "A"), count: DotEnvLoader.maxFileBytes + 1)
        try data.write(to: bigURL)

        do {
            _ = try DotEnvLoader.load(path: bigURL.path, displayPath: "big.env")
            Issue.record("Expected fileTooLarge")
        } catch let DotEnvError.fileTooLarge(displayPath, maxBytes) {
            #expect(displayPath == "big.env")
            #expect(maxBytes == DotEnvLoader.maxFileBytes)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Loader rejects NUL bytes and invalid UTF-8")
    func loaderRejectsNulAndInvalidUTF8() throws {
        let nulURL = tempDir.appendingPathComponent("nul.env")
        try Data([UInt8(ascii: "A"), UInt8(ascii: "="), 0x00, UInt8(ascii: "1")]).write(to: nulURL)

        do {
            _ = try DotEnvLoader.load(path: nulURL.path, displayPath: "nul.env")
            Issue.record("Expected containsNulByte")
        } catch let DotEnvError.containsNulByte(sourceLabel, _) {
            #expect(sourceLabel == "nul.env")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let badUTF8URL = tempDir.appendingPathComponent("badutf8.env")
        try Data([UInt8(ascii: "A"), UInt8(ascii: "="), 0xFF, 0xFE]).write(to: badUTF8URL)

        do {
            _ = try DotEnvLoader.load(path: badUTF8URL.path, displayPath: "badutf8.env")
            Issue.record("Expected invalidUTF8")
        } catch let DotEnvError.invalidUTF8(displayPath) {
            #expect(displayPath == "badutf8.env")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Loader maps EACCES/EPERM to actionable permission error")
    func loaderMapsPermissionDenied() throws {
        guard Darwin.geteuid() != 0 else {
            return
        }
        let restrictedURL = tempDir.appendingPathComponent("secret.env")
        try Data("A=1\n".utf8).write(to: restrictedURL)
        #expect(Darwin.chmod(restrictedURL.path, 0o000) == 0)
        defer { _ = Darwin.chmod(restrictedURL.path, 0o600) }

        do {
            _ = try DotEnvLoader.load(path: restrictedURL.path, displayPath: "secret.env")
            Issue.record("Expected permissionDenied")
        } catch let error as DotEnvError {
            guard case .permissionDenied(let displayPath) = error else {
                Issue.record("Unexpected DotEnvError: \(error)")
                return
            }
            #expect(displayPath == "secret.env")
            let text = error.localizedDescription
            #expect(text.contains("Desktop"))
            #expect(text.contains("Documents"))
            #expect(text.contains("Downloads"))
            #expect(text.contains("tooldockd"))
        }
    }

    // MARK: - ToolDockPaths Env Helpers

    @Test("contractTilde, resolveEnvFilePath, and displayEnvFilePath honor '/' boundaries")
    func envFilePathHelpers() {
        let home = "/Users/alice"

        // contractTilde
        #expect(ToolDockPaths.contractTilde(in: "/Users/alice", homeDirectory: home) == "~")
        #expect(ToolDockPaths.contractTilde(in: "/Users/alice/", homeDirectory: home) == "~")
        #expect(ToolDockPaths.contractTilde(in: "/Users/alice/app/.env", homeDirectory: home) == "~/app/.env")
        #expect(ToolDockPaths.contractTilde(in: "/Users/alice2/.env", homeDirectory: home) == "/Users/alice2/.env")
        #expect(ToolDockPaths.contractTilde(in: "/opt/config/.env", homeDirectory: home) == "/opt/config/.env")

        // resolveEnvFilePath
        #expect(ToolDockPaths.resolveEnvFilePath(".env", cwd: "/Users/alice/app", homeDirectory: home) == "/Users/alice/app/.env")
        #expect(ToolDockPaths.resolveEnvFilePath("  config/.env.local  ", cwd: "~/app", homeDirectory: home) == "/Users/alice/app/config/.env.local")
        #expect(ToolDockPaths.resolveEnvFilePath("../shared/.env", cwd: "/Users/alice/app", homeDirectory: home) == "/Users/alice/shared/.env")
        #expect(ToolDockPaths.resolveEnvFilePath(".env", cwd: "   ", homeDirectory: home) == ".env")
        #expect(ToolDockPaths.resolveEnvFilePath("~/secrets/.env", cwd: "/Users/alice/app", homeDirectory: home) == "/Users/alice/secrets/.env")
        #expect(ToolDockPaths.resolveEnvFilePath("/etc/app/../app/.env", cwd: "/Users/alice/app", homeDirectory: home) == "/etc/app/.env")

        // displayEnvFilePath
        #expect(ToolDockPaths.displayEnvFilePath("/Users/alice/app/.env", cwd: "/Users/alice/app", homeDirectory: home) == ".env")
        #expect(ToolDockPaths.displayEnvFilePath("/Users/alice/app/config/.env.local", cwd: "~/app/", homeDirectory: home) == "config/.env.local")
        #expect(ToolDockPaths.displayEnvFilePath("/Users/alice/app-v2/.env", cwd: "/Users/alice/app", homeDirectory: home) == "~/app-v2/.env")
        #expect(ToolDockPaths.displayEnvFilePath("/opt/shared/.env", cwd: "/Users/alice/app", homeDirectory: home) == "/opt/shared/.env")
        #expect(ToolDockPaths.displayEnvFilePath("/etc/.env", cwd: "/", homeDirectory: home) == "/etc/.env")
    }
}
