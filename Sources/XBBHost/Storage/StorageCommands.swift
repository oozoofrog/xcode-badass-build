import Foundation

public enum StorageCommands {
    public static func run(_ parsed: ParsedCLI, _ context: HostContext) -> Int32? {
        FileHandle.standardError.write(Data("not implemented in this build\n".utf8))
        return 64
    }
}
