import Darwin
import Foundation
import OSLog

struct MountTarget: Sendable {
    let id: String
    let name: String
}

enum Mounts {
    enum Failure: String, LocalizedError {
        case mountError, busyError, storageError, installError, mountPointError, ejectError
        var errorDescription: String? { localized(rawValue) }
    }

    private static let queue = DispatchQueue(label: "local.mtpfinder.mounts", qos: .userInitiated)
    private static let logger = Logger(subsystem: "local.mtpfinder.app", category: "Mount")
    private static let base = URL.applicationSupportDirectory
        .appendingPathComponent("MTP Finder", isDirectory: true)
        .appendingPathComponent("Mounts", isDirectory: true)

    static func location(_ id: String) -> URL { base.appendingPathComponent(id, isDirectory: true) }

    static func scan() async -> (devices: [USBDevice]?, mounted: Set<String>) {
        await withCheckedContinuation { continuation in
            queue.async {
                let devices = try? USBDevice.scan().sorted { $0.id < $1.id }
                continuation.resume(returning: (devices, activeMounts()))
            }
        }
    }

    static func change(_ target: MountTarget, eject: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result { try changeSynchronously(target, eject: eject) })
            }
        }
    }

    private static func changeSynchronously(_ target: MountTarget, eject: Bool) throws {
        let path = location(target.id)
        if activeMounts().contains(target.id) {
            if eject {
                try unmount(path)
                _ = rmdir(path.path)
            }
            return
        }
        if eject { return }
        do {
            try privateDirectory(base)
            try privateDirectory(path)
            guard try FileManager.default.contentsOfDirectory(atPath: path.path).isEmpty else {
                throw Failure.mountPointError
            }
        } catch { throw Failure.mountPointError }

        do { try startServer(target, location: path) }
        catch {
            if activeMounts().contains(target.id) { try? unmount(path) }
            _ = rmdir(path.path)
            throw error
        }
    }

    private static func privateDirectory(_ path: URL) throws {
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              chmod(path.path, 0o700) == 0 else { throw Failure.mountPointError }
    }

    private static func activeMounts() -> Set<String> {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&table, MNT_NOWAIT)
        guard count > 0, let table else { return [] }
        let prefix = base.path + "/"
        return Set(UnsafeBufferPointer(start: table, count: Int(count)).compactMap { entry in
            let name = string(entry.f_mntfromname)
            let path = string(entry.f_mntonname)
            guard string(entry.f_fstypename) == "webdav", name.hasPrefix("http://127.0.0.1:"),
                  path.hasPrefix(prefix) else { return nil }
            let id = String(path.dropFirst(prefix.count))
            return id.isEmpty || id.contains("/") ? nil : id
        })
    }

    private static func string<T>(_ bytes: T) -> String {
        withUnsafeBytes(of: bytes) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func startServer(_ target: MountTarget, location: URL) throws {
        let bundle = Bundle.main
        guard let resources = bundle.resourceURL, let binary = bundle.executableURL else { throw Failure.installError }
        let python = resources.appendingPathComponent("Python/bin/python3")
        guard FileManager.default.isExecutableFile(atPath: python.path) else { throw Failure.installError }
        let worker = Process()
        worker.executableURL = python
        worker.arguments = ["-I", "-B", resources.appendingPathComponent("server.py").path,
                            binary.deletingLastPathComponent().appendingPathComponent("MTPBridge").path,
                            target.id, location.path]
        worker.environment = ["MTP_FINDER_LANGUAGE": bundle.preferredLocalizations.first ?? "en"]
        worker.standardInput = FileHandle.nullDevice
        worker.standardError = FileHandle.standardError
        let status = Pipe()
        worker.standardOutput = status
        do { try worker.run() } catch { throw Failure.installError }
        try? status.fileHandleForWriting.close()
        defer { try? status.fileHandleForReading.close() }
        let result = readStartup(from: status.fileHandleForReading)
        guard result?["ready"] as? Bool == true, activeMounts().contains(target.id) else {
            if worker.isRunning { worker.terminate() }
            if let detail = result?["error"] as? String { logger.error("Mount error: \(detail, privacy: .private)") }
            switch result?["code"] as? Int32 {
            case EBUSY: throw Failure.busyError
            case ENODEV, ENXIO: throw Failure.storageError
            default: throw Failure.mountError
            }
        }
    }

    private static func readStartup(from handle: FileHandle) -> [String: Any]? {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        let deadline = ProcessInfo.processInfo.systemUptime + 50
        while response.count < 8192 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            var pollDescriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollDescriptor, 1, Int32(remaining * 1000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            // A single read returns the available bytes without waiting for the live worker to close stdout.
            let count = buffer.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            response.append(contentsOf: buffer.prefix(count))
            if let newline = response.firstIndex(of: 10) {
                return (try? JSONSerialization.jsonObject(with: response.prefix(upTo: newline))) as? [String: Any]
            }
        }
        return nil
    }

    private static func unmount(_ path: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/umount")
        process.arguments = [path.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw Failure.ejectError }
    }
}
