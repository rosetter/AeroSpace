import AppKit
import Common

struct SaveLayoutCommand: Command {
    let args: SaveLayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache: Bool = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        switch await saveLayoutToFile(workspaceName: args.workspaceName?.raw, path: args.file) {
            case .success(let path):
                io.out(path)
                return .succ
            case .failure(let msg):
                io.err(msg)
                return .fail
        }
    }
}
