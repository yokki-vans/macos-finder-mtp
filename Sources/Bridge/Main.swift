import Foundation

private struct Request: Decodable {
    let operation: String
    var storage: UInt32?
    var parent: UInt32?
    var object: UInt32?
    var name: String?
    var file: String?
    var size: UInt64?
}

@main
struct MTPBridge {
    static func main() {
        // libmtp writes status messages to stdout. Keep the JSON channel separate.
        let response = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
        guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0, CommandLine.arguments.count == 2 else { return }
        do {
            let selector = CommandLine.arguments[1]
            let store: DeviceStorage = try selector == "demo" ? DemoStorage() : MTPStorage(selector: selector)
            try send(["result": store.name], to: response)
            while let line = readLine() {
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                    try send(["result": try handle(request, store: store)], to: response)
                } catch {
                    try send(failure(error), to: response)
                }
            }
        } catch {
            try? send(failure(error), to: response)
        }
    }

    private static func handle(_ request: Request, store: DeviceStorage) throws -> Any {
        switch request.operation {
        case "areas": return try store.areas().map {
            ["id": $0.id, "name": $0.name, "writable": $0.writable, "capacity": $0.capacity, "free": $0.free]
        }
        case "children":
            guard let storage = request.storage else { throw POSIXError(.EINVAL) }
            return try store.children(storage: storage, parent: request.parent).map {
                ["id": $0.id, "name": $0.name, "directory": $0.directory, "size": $0.size, "modified": $0.modified]
            }
        case "download":
            guard let object = request.object, let file = request.file else { throw POSIXError(.EINVAL) }
            try store.download(object, to: URL(fileURLWithPath: file))
        case "upload":
            guard let storage = request.storage, let name = request.name, let file = request.file,
                  let size = request.size else { throw POSIXError(.EINVAL) }
            return try upload(request.object, file: URL(fileURLWithPath: file), name: name,
                              storage: storage, parent: request.parent, size: size, store: store)
        case "mkdir":
            guard let storage = request.storage, let name = request.name else { throw POSIXError(.EINVAL) }
            return try store.mkdir(name, storage: storage, parent: request.parent)
        case "delete":
            guard let object = request.object else { throw POSIXError(.EINVAL) }
            try store.delete(object)
        case "rename":
            guard let object = request.object, let name = request.name else { throw POSIXError(.EINVAL) }
            try store.rename(object, to: name)
        case "move":
            guard let object = request.object, let storage = request.storage else { throw POSIXError(.EINVAL) }
            try store.move(object, storage: storage, parent: request.parent)
        default: throw POSIXError(.EINVAL)
        }
        return NSNull()
    }

    private static func upload(_ existing: UInt32?, file: URL, name: String, storage: UInt32, parent: UInt32?,
                               size: UInt64, store: DeviceStorage) throws -> UInt32 {
        guard let existing else {
            return try store.upload(file, name: name, storage: storage, parent: parent, size: size, modified: time(nil))
        }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || ext.count > 24 ? "" : ".\(ext)"
        let candidate = try store.upload(file, name: "MTP-recovery-\(UUID())\(suffix)", storage: storage,
                                         parent: parent, size: size, modified: time(nil))
        let backupName = "MTP-recovery-\(UUID())\(suffix)"
        do {
            try store.rename(existing, to: backupName)
            do { try store.rename(candidate, to: name) }
            catch {
                try? store.rename(existing, to: name)
                throw error
            }
        } catch {
            try? store.delete(candidate)
            throw error
        }
        try? store.delete(existing)
        return candidate
    }

    private static func send(_ message: [String: Any], to file: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try file.write(contentsOf: data)
    }

    private static func failure(_ error: Error) -> [String: Any] {
        let ns = error as NSError
        return ["error": error.localizedDescription, "code": ns.domain == NSPOSIXErrorDomain ? ns.code : Int(EIO)]
    }
}
