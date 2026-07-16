public struct SaveLayoutCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    public init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .saveLayout,
        help: save_layout_help_generated,
        flags: [
            "--workspace": workspaceSubArgParser(),
            "--file": singleValueSubArgParser(\.file, "<path>", Result.success),
        ],
        posArgs: [],
    )

    public var file: String? = nil
}
