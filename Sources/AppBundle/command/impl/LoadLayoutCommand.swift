import AppKit
import Common

struct LoadLayoutCommand: Command {
    let args: LoadLayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache: Bool = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        switch await loadLayoutFromFile(workspaceName: args.workspaceName?.raw, path: args.file) {
            case .success:
                return .succ
            case .failure(let msg):
                io.err(msg)
                return .fail
        }
    }
}
