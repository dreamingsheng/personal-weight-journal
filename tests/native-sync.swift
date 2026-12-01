import Foundation

@main
struct NativeSyncTestBridge {
    struct MergeInput: Decodable {
        let remote: JournalState
        let local: JournalState
    }

    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("Invalid journal input\n".utf8))
            exit(1)
        }
    }

    static func run() throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let state: JournalState
        switch CommandLine.arguments.dropFirst().first {
        case "merge":
            let request = try JSONDecoder().decode(MergeInput.self, from: input)
            state = request.local.merging(remote: request.remote)
        case "legacy":
            state = try JournalState.migrateLegacy(input)
        default:
            throw NSError(domain: "NativeSyncTestBridge", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Expected merge or legacy command"])
        }
        FileHandle.standardOutput.write(try state.encoded())
    }
}
