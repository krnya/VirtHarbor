import AppKit
import Combine
import Foundation
import SwiftUI

struct HostProfile: Codable, Identifiable {
    let id: UUID
    var connection: Connection
}

struct HostProfiles: Codable {
    var entries: [HostProfile] = []
    var activeID: UUID?

    mutating func save(_ connection: Connection, editing id: UUID?) {
        if let id, let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].connection = connection
            activeID = id
        } else if let existing = entries.first(where: { $0.connection == connection }) {
            activeID = existing.id
        } else {
            let profile = HostProfile(id: UUID(), connection: connection)
            entries.append(profile)
            activeID = profile.id
        }
    }
}

@MainActor
final class HarborStore: ObservableObject {
    @Published var connection: Connection = Connection()
    @Published var machines: [Machine] = [] {
        didSet {
            if let id = console?.machineID,
               machines.first(where: { $0.id == id })?.stopped != false {
                console = nil
            }
        }
    }
    @Published var selection: String?
    @Published var console: ConsoleConfiguration?
    @Published var online = false
    @Published var hasLoadedOnce = false
    @Published var screenshots: [String: NSImage] = [:]
    @Published var hostISOs: [HostISO] = []
    @Published var busyMessage: LocalizedStringResource?
    @Published var uploadProgress: Double?
    @Published var errorMessage: String?
    @Published var showWizard = false
    @Published var editingMachineID: String?
    @Published var showFirstRunConnect = false

    @Published private(set) var profiles = HostProfiles()
    @Published private(set) var isConnecting = false
    private let defaults: UserDefaults
    private let profilesKey = "sshHostProfiles"
    private var revision = 0
    private var pollingTask: Task<Void, Never>?

    var selectedMachine: Machine? {
        machines.first { $0.id == selection }
    }

    var isViewingConsole: Bool {
        guard let console, let vm = selectedMachine else { return false }
        return console.machineID == vm.id
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: profilesKey),
           let saved = try? JSONDecoder().decode(HostProfiles.self, from: data),
           let active = saved.entries.first(where: { $0.id == saved.activeID }) {
            profiles = saved
            connection = active.connection
        } else if let data = defaults.data(forKey: "sshProfile"),
                  let legacy = try? JSONDecoder().decode(Connection.self, from: data), legacy.valid {
            profiles.save(legacy, editing: nil)
            connection = legacy
            defaults.set(try? JSONEncoder().encode(profiles), forKey: profilesKey)
        }
    }

    func startLifecycle() {
        guard pollingTask == nil else { return }
        if connection.valid {
            reconnect()
        } else {
            hasLoadedOnce = true
        }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
                await self?.backgroundPoll()
            }
        }
    }

    func backgroundPoll() async {
        guard connection.valid, !isConnecting, busyMessage == nil, !showWizard, editingMachineID == nil, errorMessage == nil else {
            return
        }
        let profile = connection
        let version = revision
        do {
            let rows: [Machine] = try await profile.call("list")
            if version == revision {
                machines = rows
                online = true
                hasLoadedOnce = true
                if let vm = selectedMachine, vm.running, !isViewingConsole {
                    await refreshScreenshot(for: vm.id)
                }
            }
        } catch {
            if version == revision { online = false }
        }
    }

    func saveAndConnect(_ newConnection: Connection, editing id: UUID?) throws {
        guard busyMessage == nil, newConnection.valid else { return }
        var updated = profiles
        updated.save(newConnection, editing: id)
        defaults.set(try JSONEncoder().encode(updated), forKey: profilesKey)
        profiles = updated
        if connection != newConnection {
            console = nil
            selection = nil
            machines = []
            screenshots.removeAll()
            hostISOs = []
        }
        connection = newConnection
        reconnect()
    }

    func reconnect() {
        guard connection.valid, busyMessage == nil else { return }
        revision += 1
        let version = revision
        let profile = connection
        online = false
        isConnecting = true
        errorMessage = nil
        Task {
            do {
                let rows: [Machine] = try await profile.call("list")
                guard revision == version else { return }
                machines = rows
                if !rows.contains(where: { $0.id == selection }) {
                    selection = rows.first?.id
                }
                online = true
            } catch {
                guard revision == version else { return }
                if !showFirstRunConnect { errorMessage = error.localizedDescription }
            }
            hasLoadedOnce = true
            isConnecting = false
        }
    }

    func refresh() async throws {
        guard connection.valid else {
            online = false
            hasLoadedOnce = true
            return
        }
        do {
            let rows: [Machine] = try await connection.call("list")
            machines = rows
            online = true
            hasLoadedOnce = true
            if let sel = selection, !rows.contains(where: { $0.id == sel }) {
                selection = rows.first?.id
                console = nil
            }
            if let vm = selectedMachine, vm.running, !isViewingConsole {
                Task { await refreshScreenshot(for: vm.id) }
            }
        } catch {
            online = false
            hasLoadedOnce = true
            throw error
        }
    }

    func refreshScreenshot(for id: String) async {
        guard connection.valid,
              let vm = machines.first(where: { $0.id == id }),
              vm.running else { return }
        let profile = connection
        if let image = await profile.fetchScreenshot(machineID: id), profile == connection {
            screenshots[id] = image
        }
    }

    func refreshISOs() async {
        guard connection.valid else { return }
        let profile = connection
        if let list: [HostISO] = try? await profile.call("isos"), profile == connection {
            hostISOs = list
        }
    }

    // MARK: - Console & Lifecycle

    func openOrStart(_ vm: Machine) {
        selection = vm.id
        let title: LocalizedStringResource = vm.running
            ? "Opening display…"
            : vm.paused ? "Resuming \(vm.name)…" : "Starting \(vm.name)…"
        perform(title) { [weak self] in
            guard let self else { return }
            if vm.stopped {
                let _: String? = try await connection.call("start", [vm.id])
                try await refresh()
            } else if vm.paused {
                let _: String? = try await connection.call("resume", [vm.id])
                try await refresh()
            }
            try await openDisplay(for: vm.id)
        }
    }

    func openDisplay(for id: String) async throws {
        let endpoint: DisplayEndpoint = try await connection.call("display", [id])
        guard selection == id, selectedMachine?.stopped == false else { return }
        console = ConsoleConfiguration(machineID: id, connection: connection, endpoint: endpoint)
    }

    func closeDisplay() {
        let currentID = console?.machineID
        console = nil
        if let currentID {
            Task { await refreshScreenshot(for: currentID) }
        }
    }

    func startOnly(_ vm: Machine) {
        perform(vm.paused ? "Resuming \(vm.name)…" : "Starting \(vm.name)…") { [weak self] in
            guard let self else { return }
            let op = vm.paused ? "resume" : "start"
            let _: String? = try await connection.call(op, [vm.id])
            try await refresh()
        }
    }

    func pause(_ vm: Machine) {
        perform("Pausing…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("suspend", [vm.id])
            if console?.machineID == vm.id { console = nil }
            try await refresh()
        }
    }

    func resume(_ vm: Machine) {
        perform("Resuming…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("resume", [vm.id])
            try await refresh()
        }
    }

    func shutdown(_ vm: Machine) {
        perform("Shutting down…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("shutdown", [vm.id])
            try await refresh()
        }
    }

    func forceStop(_ vm: Machine) {
        perform("Forcing shutdown…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("destroy", [vm.id])
            if console?.machineID == vm.id { console = nil }
            screenshots.removeValue(forKey: vm.id)
            try await refresh()
        }
    }

    func reboot(_ vm: Machine) {
        perform("Restarting…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("reboot", [vm.id])
            try await refresh()
        }
    }

    func reset(_ vm: Machine) {
        perform("Resetting…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("reset", [vm.id])
            try await refresh()
        }
    }

    func delete(_ vm: Machine, deleteStorage: Bool) {
        perform("Deleting \(vm.name)…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("delete", [vm.id, deleteStorage ? "1" : "0"])
            if console?.machineID == vm.id { console = nil }
            screenshots.removeValue(forKey: vm.id)
            try await refresh()
        }
    }

    func clone(_ vm: Machine, newName: String) {
        perform("Cloning \(vm.name)…") { [weak self] in
            guard let self else { return }
            let newID: String = try await connection.call("clone", [vm.id, newName])
            try await refresh()
            selection = newID
        }
    }

    func rename(_ vm: Machine, newName: String) {
        perform("Renaming…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("rename", [vm.id, newName])
            try await refresh()
        }
    }

    func configure(_ vm: Machine, update: MachineConfigUpdate) async throws {
        let jsonData = try JSONEncoder().encode(update)
        guard let payload = String(data: jsonData, encoding: .utf8) else { return }
        let _: String? = try await connection.call("configure", [vm.id, payload])
        try await refresh()
    }

    // MARK: - Drives & ISO

    func ejectCDROM(_ vm: Machine, target: String) {
        perform("Ejecting disk…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("cdrom_eject", [vm.id, target])
            try await refresh()
        }
    }

    func insertHostISO(_ vm: Machine, target: String, isoName: String) {
        perform("Mounting image…") { [weak self] in
            guard let self else { return }
            let _: String? = try await connection.call("cdrom_insert", [vm.id, target, isoName])
            try await refresh()
        }
    }

    func installGuestTools(for vm: Machine, target: String) {
        perform("Preparing Guest Tools…") { [weak self] in
            guard let self else { return }
            let reportedOS: String? = try? await connection.call("guest_os", [vm.id])
            guard let tools = GuestTools.detect(for: vm, reportedOS: reportedOS) ?? chooseGuestTools() else {
                return
            }

            let cacheKey = "guestToolsISO/\(connection.user)@\(connection.host):\(connection.port)/\(tools.filename)"
            let images: [HostISO] = try await connection.call("isos")
            hostISOs = images
            let volume: String
            if let cached = defaults.string(forKey: cacheKey), images.contains(where: { $0.name == cached }) {
                volume = cached
            } else {
                if tools == .windows, !FileManager.default.fileExists(atPath: tools.cachedImage.path) {
                    guard confirmGuestToolsDownload() else { return }
                    busyMessage = "Downloading Windows Guest Tools…"
                }
                let image = tools.cachedImage
                try await tools.prepareImage(at: image)
                guard let bytes = try image.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else {
                    throw HarborError(String(localized: "Choose a non-empty ISO file."))
                }
                busyMessage = "Uploading Guest Tools…"
                uploadProgress = 0
                defer { uploadProgress = nil }
                volume = try await connection.call("iso_upload", [tools.filename, String(bytes)], input: image) { fraction in
                    Task { @MainActor in
                        if self.uploadProgress != nil { self.uploadProgress = fraction }
                    }
                }
                defaults.set(volume, forKey: cacheKey)
                await refreshISOs()
            }

            busyMessage = "Mounting image…"
            let _: String? = try await connection.call("cdrom_insert", [vm.id, target, volume])
            try await refresh()
        }
    }

    private func chooseGuestTools() -> GuestTools? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Choose the Guest Operating System")
        for tools in GuestTools.allCases { alert.addButton(withTitle: tools.title) }
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let choices = GuestTools.allCases
        return choices.indices.contains(index) ? choices[index] : nil
    }

    private func confirmGuestToolsDownload() -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Download Windows Guest Tools?")
        alert.informativeText = String(localized: "VirtHarbor will download the ISO (127 MB) from UTM and mount it in the selected drive.")
        alert.addButton(withTitle: String(localized: "Download and Mount"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func uploadAndInsertISO(_ vm: Machine, target: String, fileURL: URL) {
        uploadProgress = 0
        perform("Uploading ISO…") { [weak self] in
            guard let self else { return }
            defer { uploadProgress = nil }
            guard let bytes = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else {
                throw HarborError(String(localized: "Choose a non-empty ISO file."))
            }
            let _: String = try await connection.call(
                "cdrom_upload",
                [vm.id, target, fileURL.lastPathComponent, String(bytes)],
                input: fileURL
            ) { [weak self] fraction in
                Task { @MainActor in self?.uploadProgress = fraction }
            }
            try await refresh()
            await refreshISOs()
        }
    }

    func pickAndMountLocalISO(for vm: Machine, target: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Mount")
        panel.message = String(localized: "Choose an ISO image to mount on “\(vm.name)”.")
        if panel.runModal() == .OK, let url = panel.url {
            uploadAndInsertISO(vm, target: target, fileURL: url)
        }
    }

    func addDisk(_ vm: Machine, sizeGiB: Int, bus: String) async throws {
        let _: String? = try await connection.call("disk_add", [vm.id, String(sizeGiB), bus])
        try await refresh()
    }

    func removeDisk(_ vm: Machine, target: String, deleteVolume: Bool) async throws {
        let _: String? = try await connection.call("disk_remove", [vm.id, target, deleteVolume ? "1" : "0"])
        try await refresh()
    }

    // MARK: - Snapshots

    func fetchSnapshots(_ vm: Machine) async throws -> [VMSnapshot] {
        try await connection.call("snapshots", [vm.id])
    }

    func createSnapshot(_ vm: Machine, name: String, description: String) async throws {
        let _: String? = try await connection.call("snapshot_create", [vm.id, name, description])
    }

    func revertSnapshot(_ vm: Machine, name: String) async throws {
        let _: String? = try await connection.call("snapshot_revert", [vm.id, name])
        try await refresh()
    }

    func deleteSnapshot(_ vm: Machine, name: String) async throws {
        let _: String? = try await connection.call("snapshot_delete", [vm.id, name])
    }

    // MARK: - Keyboard shortcuts to guest

    func sendKeys(machineID: String, keys: [String]) {
        Task {
            do {
                let _: String? = try await connection.call("sendkey", [machineID] + keys)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Create VM

    func createVM(
        name: String,
        osHint: GuestOSHint,
        cores: Int,
        memoryMiB: Int,
        diskGiB: Int,
        graphics: String,
        accelerated: Bool,
        localISO: URL?,
        existingHostISO: String?,
        startImmediately: Bool
    ) {
        uploadProgress = localISO != nil ? 0 : nil
        perform(localISO != nil ? "Preparing image…" : "Creating virtual machine…") { [weak self] in
            guard let self else { return }
            defer { uploadProgress = nil }
            var imageBytes = 0
            if let localISO {
                guard let size = try localISO.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                    throw HarborError(String(localized: "Choose a non-empty ISO file."))
                }
                imageBytes = size
            }
            let spec = [
                name.trimmingCharacters(in: .whitespacesAndNewlines),
                String(cores),
                String(memoryMiB),
                String(diskGiB),
                String(imageBytes),
                graphics,
                accelerated ? "on" : "off",
                osHint.rawValue,
                existingHostISO ?? "",
            ]
            let newID: String = try await connection.call("create", spec, input: localISO) { [weak self] fraction in
                Task { @MainActor in
                    self?.uploadProgress = fraction
                    if fraction >= 1 { self?.busyMessage = "Creating disks…" }
                }
            }
            try await refresh()
            selection = newID
            if startImmediately {
                busyMessage = "Starting \(name)…"
                let _: String? = try await connection.call("start", [newID])
                try await refresh()
                try await openDisplay(for: newID)
            }
        }
    }

    // MARK: - Operation runner

    func perform(_ title: LocalizedStringResource, action: @escaping @MainActor () async throws -> Void) {
        guard busyMessage == nil, !isConnecting else { return }
        busyMessage = title
        revision += 1
        Task { @MainActor in
            defer {
                busyMessage = nil
                revision += 1
            }
            do {
                try await action()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }
}

/// Crisp macOS/UTM-style rounded OS icon tile.
struct OSBadgeView: View {
    let hint: GuestOSHint
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(hint.accentColor.gradient)
            if let symbol = hint.symbolName {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                Image("os-\(hint.rawValue)")
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.12)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
    }
}
