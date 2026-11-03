import Foundation
import VigilCLICore

let home = FileManager.default.homeDirectoryForCurrentUser
let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let path = (Bundle.main.executableURL ?? executable).resolvingSymlinksInPath().path
let client = CLISocketClient()

let runner = CLIRunner(
    send: { try client.send($0) },
    fallbackFolders: {
        // Read-only: the second accounts' folders as chosen in Vigil's Settings.
        let defaults = UserDefaults(suiteName: "com.leon.vigil")
        func folder(_ key: String) -> URL? {
            guard let text = defaults?.string(forKey: key), !text.isEmpty else { return nil }
            if text == "~" { return home }
            if text.hasPrefix("~/") { return home.appendingPathComponent(String(text.dropFirst(2))) }
            return URL(fileURLWithPath: text)
        }
        return T3Instances.defaultFolders(
            userHome: home, codex2: folder("codex2ConfigDirectory"), claude2: folder("claude2ConfigDirectory")
        )
    },
    executablePath: path
)

let result = runner.run(Array(CommandLine.arguments.dropFirst()))
FileHandle.standardOutput.write(Data(result.stdout.utf8))
FileHandle.standardError.write(Data(result.stderr.utf8))
exit(result.code)
