import AgentBridgeCore
import Foundation

extension AgentBridgeCLI {
    /// Takes every `--image PATH` out of `arguments`, so that the command's own
    /// options are read as before.
    static func separatingImageOptions(_ arguments: [String]) throws -> (arguments: [String], imagePaths: [String]) {
        var remaining: [String] = []
        var paths: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument == "--image" {
                paths.append(try nextOptionValue(argument, arguments: arguments, index: &index))
            } else {
                remaining.append(argument)
            }
        }
        try ChatImagePayload.validateCount(paths.count)
        return (remaining, paths)
    }

    /// The bytes of the images at `paths`, checked before anything is sent.
    static func readImages(at paths: [String]) throws -> [Data] {
        try paths.map { path in
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let unreadable = AgentBridgeError.invalidInput("The image \(path) could not be read.")
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let handle = try? FileHandle(forReadingFrom: url) else { throw unreadable }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: ChatImagePayload.maximumBytes + 1) else { throw unreadable }
            do {
                return try ChatImagePayload(data: data).data
            } catch {
                throw AgentBridgeError.invalidInput("\(path): \(error.localizedDescription)")
            }
        }
    }
}
