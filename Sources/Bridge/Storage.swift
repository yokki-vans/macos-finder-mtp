import CLibMTP
import Foundation
import OSLog

struct StorageArea {
    let id: UInt32
    let name: String
    let writable: Bool
    let capacity: UInt64
    let free: UInt64
}

struct ObjectInfo {
    let id: UInt32
    let name: String
    let directory: Bool
    let size: UInt64
    let modified: time_t
}

protocol DeviceStorage: AnyObject {
    var name: String { get }
    func areas() throws -> [StorageArea]
    func children(storage: UInt32, parent: UInt32?) throws -> [ObjectInfo]
    func download(_ id: UInt32, to url: URL) throws
    func upload(_ url: URL, name: String, storage: UInt32, parent: UInt32?, size: UInt64, modified: time_t) throws -> UInt32
    func mkdir(_ name: String, storage: UInt32, parent: UInt32?) throws -> UInt32
    func delete(_ id: UInt32) throws
    func rename(_ id: UInt32, to name: String) throws
    func move(_ id: UInt32, storage: UInt32, parent: UInt32?) throws
}

final class MTPStorage: DeviceStorage {
    let name: String
    private let device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    private let isSwitch: Bool
    private let logger = Logger(subsystem: "local.mtpfinder.app", category: "USB")

    init(selector: String) throws {
        var result = try Self.open(selector)
        for _ in 0..<3 where result.device == nil {
            guard result.address.isSwitch, result.address.reset() else { break }
            result = try Self.open(selector)
        }
        guard let opened = result.device else { throw POSIXError(.EBUSY) }
        device = opened
        isSwitch = result.address.isSwitch
        let friendly = LIBMTP_Get_Friendlyname(device)
        defer { free(friendly) }
        name = friendly.flatMap { String(validatingCString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? (isSwitch ? "Nintendo Switch" : "MTP")
    }

    private static func open(_ selector: String) throws -> (device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>?, address: USBAddress) {
        try USBDevice.withRawDevices { devices, ports in
            for index in devices.indices {
                let address = USBAddress(devices[index])
                if address.selector(port: ports[address]) == selector {
                    let descriptor = devices.baseAddress!.advanced(by: index)
                    return (LIBMTP_Open_Raw_Device_Uncached(descriptor), address)
                }
            }
            throw POSIXError(.ENODEV)
        }
    }

    deinit { LIBMTP_Release_Device(device) }

    func areas() throws -> [StorageArea] {
        clearErrors()
        guard LIBMTP_Get_Storage(device, 0) >= 0 else { throw failure("List storages") }
        var result: [StorageArea] = []
        var current = device.pointee.storage
        while let entry = current?.pointee {
            let label = entry.StorageDescription.flatMap { String(validatingCString: $0) } ?? localized("genericDevice")
            // DBI marks its virtual installation targets as writable. Finder must not browse them as disks.
            if !isSwitch || (entry.id != 0x00010005 && entry.id != 0x00010006) {
                let writable = entry.AccessCapability == 0 && (!isSwitch || entry.id == 0x00010001)
                result.append(StorageArea(id: entry.id, name: label, writable: writable,
                                          capacity: entry.MaxCapacity == .max ? 0 : entry.MaxCapacity,
                                          free: entry.FreeSpaceInBytes == .max ? 0 : entry.FreeSpaceInBytes))
            }
            current = entry.next
        }
        return result
    }

    func children(storage: UInt32, parent: UInt32?) throws -> [ObjectInfo] {
        clearErrors()
        var result: [ObjectInfo] = []
        var current = LIBMTP_Get_Files_And_Folders(device, storage, parent ?? LIBMTP_FILES_AND_FOLDERS_ROOT)
        while let pointer = current {
            let entry = pointer.pointee
            current = entry.next
            if let name = entry.filename.flatMap({ String(validatingCString: $0) }) {
                result.append(ObjectInfo(id: entry.item_id, name: name,
                                         directory: entry.filetype == LIBMTP_FILETYPE_FOLDER,
                                         size: entry.filesize, modified: entry.modificationdate))
            }
            LIBMTP_destroy_file_t(pointer)
        }
        if LIBMTP_Get_Errorstack(device) != nil { throw failure("List folder") }
        return result
    }

    func download(_ id: UInt32, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        clearErrors()
        try check(LIBMTP_Get_File_To_File_Descriptor(device, id, handle.fileDescriptor, nil, nil), "Download")
    }

    func upload(_ url: URL, name: String, storage: UInt32, parent: UInt32?, size: UInt64, modified: time_t) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let file = LIBMTP_new_file_t() else { throw POSIXError(.ENOMEM) }
        defer { LIBMTP_destroy_file_t(file) }
        guard let filename = strdup(name) else { throw POSIXError(.ENOMEM) }
        file.pointee.filename = filename
        file.pointee.storage_id = storage
        // The all-ones parent means the storage root. Zero lets libmtp choose a default folder.
        file.pointee.parent_id = parent ?? LIBMTP_FILES_AND_FOLDERS_ROOT
        file.pointee.filesize = size
        file.pointee.modificationdate = modified
        file.pointee.filetype = Self.fileType(name)
        clearErrors()
        let status = LIBMTP_Send_File_From_File_Descriptor(device, handle.fileDescriptor, file, nil, nil)
        if status != 0 {
            let error = failure("Upload")
            if file.pointee.item_id != 0 { try? delete(file.pointee.item_id) }
            throw error
        }
        return file.pointee.item_id
    }

    func mkdir(_ name: String, storage: UInt32, parent: UInt32?) throws -> UInt32 {
        var text = name.utf8CString
        clearErrors()
        // DBI requires the all-ones handle when creating a directory in a storage root.
        let root = isSwitch ? LIBMTP_FILES_AND_FOLDERS_ROOT : 0
        let id = text.withUnsafeMutableBufferPointer {
            LIBMTP_Create_Folder(device, $0.baseAddress, parent ?? root, storage)
        }
        guard id != 0 else { throw failure("Create folder") }
        return id
    }

    func delete(_ id: UInt32) throws {
        clearErrors()
        try check(LIBMTP_Delete_Object(device, id), "Delete")
    }

    func rename(_ id: UInt32, to name: String) throws {
        clearErrors()
        guard let object = LIBMTP_Get_Filemetadata(device, id) else { throw failure("Get object before rename") }
        defer { LIBMTP_destroy_file_t(object) }
        if object.pointee.filetype == LIBMTP_FILETYPE_FOLDER {
            guard let folder = LIBMTP_new_folder_t() else { throw POSIXError(.ENOMEM) }
            defer { LIBMTP_destroy_folder_t(folder) }
            folder.pointee.folder_id = id
            try check(LIBMTP_Set_Folder_Name(device, folder, name), "Rename folder")
        } else {
            try check(LIBMTP_Set_File_Name(device, object, name), "Rename file")
        }
    }

    func move(_ id: UInt32, storage: UInt32, parent: UInt32?) throws {
        guard LIBMTP_Check_Capability(device, LIBMTP_DEVICECAP_MoveObject) != 0 else { throw POSIXError(.ENOTSUP) }
        clearErrors()
        try check(LIBMTP_Move_Object(device, id, storage, parent ?? 0), "Move")
    }

    private func clearErrors() { LIBMTP_Clear_Errorstack(device) }

    private func check(_ status: Int32, _ operation: String) throws {
        guard status == 0 else { throw failure(operation) }
    }

    private func failure(_ operation: String) -> POSIXError {
        var code: POSIXError.Code = .EIO
        var current = LIBMTP_Get_Errorstack(device)
        while let error = current?.pointee {
            if let message = error.error_text.flatMap({ String(validatingCString: $0) }) {
                logger.error("\(operation, privacy: .public): \(message, privacy: .private)")
            }
            switch error.errornumber {
            case LIBMTP_ERROR_STORAGE_FULL: code = .ENOSPC
            case LIBMTP_ERROR_NO_DEVICE_ATTACHED: code = .ENODEV
            case LIBMTP_ERROR_MEMORY_ALLOCATION: code = .ENOMEM
            case LIBMTP_ERROR_CANCELLED: code = .ECANCELED
            default: break
            }
            current = error.next
        }
        clearErrors()
        return POSIXError(code)
    }

    private static func fileType(_ name: String) -> LIBMTP_filetype_t {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpeg", "jpg": return LIBMTP_FILETYPE_JPEG
        case "png": return LIBMTP_FILETYPE_PNG
        case "gif": return LIBMTP_FILETYPE_GIF
        case "mp3": return LIBMTP_FILETYPE_MP3
        case "flac": return LIBMTP_FILETYPE_FLAC
        case "wav": return LIBMTP_FILETYPE_WAV
        case "mp4", "m4v": return LIBMTP_FILETYPE_MP4
        case "m4a": return LIBMTP_FILETYPE_M4A
        case "txt": return LIBMTP_FILETYPE_TEXT
        default: return LIBMTP_FILETYPE_UNKNOWN
        }
    }
}

// A local fixture exercises the same Finder operations without a USB device.
final class DemoStorage: DeviceStorage {
    let name = localized("demo")
    private let directory: URL
    private var nextID: UInt32 = 1
    private var records: [UInt32: (parent: UInt32?, info: ObjectInfo)] = [:]

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let samples = try mkdir(localized("demoExample"), storage: 1, parent: nil)
            let data = Data((localized("demoMessage") + "\n").utf8)
            let id = add(localized("demoExample") + ".txt", parent: samples, folder: false, size: UInt64(data.count), modified: time(nil))
            try data.write(to: location(id))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func areas() throws -> [StorageArea] {
        let values = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return [StorageArea(id: 1, name: localized("demo"), writable: true,
                            capacity: (values[.systemSize] as? NSNumber)?.uint64Value ?? 0,
                            free: (values[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0)]
    }

    func children(storage: UInt32, parent: UInt32?) throws -> [ObjectInfo] {
        records.values.filter { $0.parent == parent }.map(\.info)
    }

    func download(_ id: UInt32, to url: URL) throws {
        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: location(id), to: url)
    }

    func upload(_ url: URL, name: String, storage: UInt32, parent: UInt32?, size: UInt64, modified: time_t) throws -> UInt32 {
        let id = nextID
        try FileManager.default.copyItem(at: url, to: location(id))
        return add(name, parent: parent, folder: false, size: size, modified: modified)
    }

    func mkdir(_ name: String, storage: UInt32, parent: UInt32?) throws -> UInt32 {
        add(name, parent: parent, folder: true, size: 0, modified: time(nil))
    }

    func delete(_ id: UInt32) throws {
        guard let record = records[id] else { throw POSIXError(.ENOENT) }
        if !record.info.directory { try FileManager.default.removeItem(at: location(id)) }
        records.removeValue(forKey: id)
    }

    func rename(_ id: UInt32, to name: String) throws {
        guard let record = records[id] else { throw POSIXError(.ENOENT) }
        let info = record.info
        records[id] = (record.parent, ObjectInfo(id: id, name: name, directory: info.directory,
                                                size: info.size, modified: info.modified))
    }

    func move(_ id: UInt32, storage: UInt32, parent: UInt32?) throws {
        guard let record = records[id] else { throw POSIXError(.ENOENT) }
        records[id] = (parent, record.info)
    }

    private func add(_ name: String, parent: UInt32?, folder: Bool, size: UInt64, modified: time_t) -> UInt32 {
        let id = nextID
        nextID += 1
        records[id] = (parent, ObjectInfo(id: id, name: name, directory: folder, size: size, modified: modified))
        return id
    }

    private func location(_ id: UInt32) -> URL { directory.appendingPathComponent(String(id)) }
}
