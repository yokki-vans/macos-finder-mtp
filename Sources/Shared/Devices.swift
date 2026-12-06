import CLibMTP
import Foundation

struct USBDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String

    static func scan() throws -> [USBDevice] {
        try withRawDevices { raw, ports in
            raw.map {
                let address = USBAddress($0)
                let entry = $0.device_entry
                let name = [entry.vendor, entry.product].compactMap { pointer in
                    pointer.flatMap { String(validatingCString: $0) }
                }.joined(separator: " ")
                return USBDevice(id: address.selector(port: ports[address]), name: name)
            }
        }
    }

    static func withRawDevices<T>(_ action: (UnsafeMutableBufferPointer<LIBMTP_raw_device_t>, [USBAddress: String]) throws -> T) throws -> T {
        _ = initialize
        let ports = USBAddress.ports()
        var devices: UnsafeMutablePointer<LIBMTP_raw_device_t>?
        var count: Int32 = 0
        let status = LIBMTP_Detect_Raw_Devices(&devices, &count)
        defer { free(devices) }
        guard status == LIBMTP_ERROR_NONE || status == LIBMTP_ERROR_NO_DEVICE_ATTACHED else {
            throw POSIXError(status == LIBMTP_ERROR_MEMORY_ALLOCATION ? .ENOMEM : .EIO)
        }
        return try action(.init(start: devices, count: Int(max(count, 0))), ports)
    }

    private static let initialize: Void = LIBMTP_Init()
}

struct USBAddress: Hashable {
    let bus: UInt32
    let address: UInt8
    let vendor: UInt16
    let product: UInt16

    init(_ raw: LIBMTP_raw_device_t) {
        bus = raw.bus_location
        address = raw.devnum
        vendor = raw.device_entry.vendor_id
        product = raw.device_entry.product_id
    }

    private init(_ device: OpaquePointer, _ descriptor: libusb_device_descriptor) {
        bus = UInt32(libusb_get_bus_number(device))
        address = libusb_get_device_address(device)
        vendor = descriptor.idVendor
        product = descriptor.idProduct
    }

    var isSwitch: Bool { vendor == 0x057e && product == 0x201d }

    func selector(port: String?) -> String {
        // A USB reset can change the device address. The physical port remains stable.
        "\(bus)-\(vendor)-\(product)-\(port ?? "address-\(address)")"
    }

    static func ports() -> [Self: String] {
        var result: [Self: String] = [:]
        visit { device, address in
            var ports = [UInt8](repeating: 0, count: 7)
            let count = libusb_get_port_numbers(device, &ports, Int32(ports.count))
            if count > 0 { result[address] = ports.prefix(Int(count)).map(String.init).joined(separator: ".") }
            return true
        }
        return result
    }

    func reset() -> Bool {
        var success = false
        Self.visit { device, address in
            guard address == self else { return true }
            var handle: OpaquePointer?
            if libusb_open(device, &handle) == 0, let handle {
                success = libusb_reset_device(handle) == 0
                libusb_close(handle)
            }
            return false
        }
        return success
    }

    private static func visit(_ action: (OpaquePointer, Self) -> Bool) {
        var context: OpaquePointer?
        guard libusb_init_context(&context, nil, 0) == 0 else { return }
        defer { libusb_exit(context) }
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &list)
        guard count >= 0, let list else { return }
        defer { libusb_free_device_list(list, 1) }
        for index in 0..<count {
            if let device = list[index] {
                var descriptor = libusb_device_descriptor()
                if libusb_get_device_descriptor(device, &descriptor) == 0,
                   !action(device, Self(device, descriptor)) { break }
            }
        }
    }
}
