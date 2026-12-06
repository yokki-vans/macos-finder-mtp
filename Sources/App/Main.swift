import AppKit
import SwiftUI

@main
struct MTPFinderApp: App {
    var body: some Scene {
        Window("MTP Finder", id: "devices") {
            DeviceView()
        }
        .defaultSize(width: 560, height: 360)
        .windowResizability(.contentMinSize)
    }
}

private struct DeviceView: View {
    @State private var devices: [USBDevice] = []
    @State private var mounted: Set<String> = []
    @State private var knownNames: [String: String] = [:]
    @State private var scanning = false
    @State private var operation: Operation?
    @State private var failure: String?
    @State private var scanFailed = false

    private var demo: MountTarget { MountTarget(id: "demo", name: localized("demo")) }
    private var disconnected: [String] {
        mounted.subtracting(devices.map(\.id)).subtracting([demo.id]).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(localized("devices")).font(.title2.weight(.semibold))
                Spacer()
                Button(localized("refresh"), systemImage: "arrow.clockwise") {
                    Task { await refresh() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(scanning || operation != nil)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if scanFailed {
                        Text(localized("scanError")).foregroundStyle(.secondary)
                    } else if devices.isEmpty && disconnected.isEmpty {
                        Text(localized("empty")).foregroundStyle(.secondary)
                    }
                    ForEach(devices) { device in
                        row(MountTarget(id: device.id, name: displayName(device.name)))
                    }
                    ForEach(disconnected, id: \.self) { id in
                        row(MountTarget(id: id, name: displayName(knownNames[id] ?? "")), connected: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 155)
            Divider()
            row(demo)
        }
        .padding(24)
        .frame(minWidth: 480, minHeight: 300)
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .alert(localized("errorTitle"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(localized("dismiss")) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func row(_ target: MountTarget, connected: Bool = true) -> some View {
        HStack(spacing: 12) {
            Image(systemName: target.id == demo.id ? "externaldrive" : "cable.connector")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).lineLimit(2)
                if !connected {
                    Text(localized("disconnected")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let operation, operation.id == target.id {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(localized(operation.eject ? "ejecting" : "connecting"))
                        .foregroundStyle(.secondary)
                }
            } else if mounted.contains(target.id) {
                Button(localized("reveal")) { reveal(target) }.disabled(!connected || operation != nil)
                Button(localized("eject"), systemImage: "eject") { change(target, eject: true) }
                    .disabled(operation != nil)
            } else {
                Button(localized("connect")) { change(target, eject: false) }
                    .disabled(!connected || operation != nil)
            }
        }
    }

    private func displayName(_ name: String) -> String {
        name.isEmpty ? localized("genericDevice") : name
    }

    private func refresh() async {
        guard !scanning, operation == nil else { return }
        scanning = true
        let snapshot = await Mounts.scan()
        scanning = false
        guard operation == nil else { return }
        scanFailed = snapshot.devices == nil
        if let found = snapshot.devices {
            devices = found
            for device in found { knownNames[device.id] = device.name }
        }
        mounted = snapshot.mounted
        let activeIDs = mounted.union(devices.map(\.id))
        knownNames = knownNames.filter { activeIDs.contains($0.key) }
    }

    private func reveal(_ target: MountTarget) {
        if !NSWorkspace.shared.open(Mounts.location(target.id)) { failure = localized("openError") }
    }

    private func change(_ target: MountTarget, eject: Bool) {
        guard operation == nil else { return }
        operation = Operation(id: target.id, eject: eject)
        Task {
            do {
                try await Mounts.change(target, eject: eject)
                if eject { mounted.remove(target.id) }
                else {
                    mounted.insert(target.id)
                    reveal(target)
                }
            } catch let error as Mounts.Failure {
                failure = error.localizedDescription
            } catch {
                failure = localized(eject ? "ejectError" : "mountError")
            }
            operation = nil
            await refresh()
        }
    }

    private struct Operation {
        let id: String
        let eject: Bool
    }
}
