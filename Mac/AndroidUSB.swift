import Combine
import Darwin
import Foundation

struct AndroidUSBDevice: Identifiable, Equatable {
    let id: String
    var name: String
    var state: String
    var transportID: String?
    var message = "正在检查接收端…"
    var compatible = false
    var port: UInt16?

    /// Ignore wireless ADB and headers/daemon messages. Never grab a network device.
    static func parse(_ output: String) -> [Self] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2,
                  ["device", "offline", "unauthorized", "no"].contains(fields[1]),
                  !fields[0].hasPrefix("emulator-"),
                  !fields[0].contains(":"), !fields[0].hasPrefix("adb-") else { return nil }
            func field(_ prefix: String) -> String? {
                fields.first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) }
            }
            return Self(id: fields[0], name: field("model:")?.replacingOccurrences(of: "_", with: " ") ?? fields[0],
                        state: fields[1], transportID: field("transport_id:"))
        }
    }
}

/// Non-intrusive ADB USB fallback: only queries `adb` when an external
/// `adb server` is already listening on 127.0.0.1:5037 (so AOA stays free
/// whenever `adb` isn't running, and coexists when `adb` / `escrcpy` is active).
@MainActor
final class AndroidUSB: ObservableObject {
    struct ReceiverPackage: Equatable {
        let packageID: String
        let activityComponent: String
    }

    static let supportedReceivers = [
        ReceiverPackage(packageID: "app.opendisplay.android", activityComponent: "app.opendisplay.android/.ui.MainActivity"),
        ReceiverPackage(packageID: "io.github.josepacelli.opendisplay", activityComponent: "io.github.josepacelli.opendisplay/.MainActivity"),
    ]
    static let receiver = "io.github.josepacelli.opendisplay"

    @Published private(set) var devices: [AndroidUSBDevice] = []
    @Published private(set) var issue: String?
    var onReady: ((String, UInt16) -> Void)?
    var onUnavailable: ((String) -> Void)?
    /// Serials currently served via AOA; ADB polling never claims or forwards them.
    var ignoredSerials: Set<String> = [] {
        didSet {
            for serial in ignoredSerials {
                ready.removeValue(forKey: serial)
            }
        }
    }

    private let defaults: UserDefaults
    private let command: ([String]) async throws -> String
    private let isServerRunning: () -> Bool
    private var task: Task<Void, Never>?
    private var polling = false
    private var installed: [String: ReceiverPackage] = [:]
    private var checked: Set<String> = []
    private var ready: [String: UInt16] = [:]
    private var ports: [String: UInt16] = [:]
    private var paused: Set<String>
    // Invalidates an in-flight prepare when Disconnect/Retry is clicked.
    private var revision = 0
    private var manual: Set<String> = []

    static func adbURL(defaults: UserDefaults = .standard) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = [defaults.string(forKey: "androidADBPath"),
                     "\(home)/.local/bin/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                     "\(home)/Library/Android/sdk/platform-tools/adb"]
        return paths.compactMap { $0 }.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }

    /// Probe whether an `adb server` is already listening without spawning one.
    nonisolated static func isADBServerRunning(host: String = "127.0.0.1", port: UInt16 = 5037) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard Darwin.inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                Darwin.connect(fd, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, 150) > 0 else { return false }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else { return false }
        return soError == 0
    }

    init(defaults: UserDefaults = .standard,
         command: (([String]) async throws -> String)? = nil,
         isServerRunning: (() -> Bool)? = nil) {
        self.defaults = defaults
        paused = Set(defaults.stringArray(forKey: "androidUSBPaused") ?? [])
        self.isServerRunning = isServerRunning ?? (command == nil ? { Self.isADBServerRunning() } : { true })
        self.command = command ?? { args in
            guard let url = Self.adbURL(defaults: defaults) else {
                throw NSError(domain: "AndroidUSB", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "未找到 adb，请选择 Android platform-tools 中的 adb。"])
            }
            return try await Self.run(url, arguments: args)
        }
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
    }

    func nudge() {
        Task { [weak self] in
            await self?.pollOnce()
        }
    }

    func stop() { task?.cancel(); task = nil }

    func isPaused(_ serial: String) -> Bool { paused.contains(serial) }

    func pause(_ serial: String) {
        revision += 1
        paused.insert(serial)
        ready.removeValue(forKey: serial)
        defaults.set(Array(paused), forKey: "androidUSBPaused")
    }

    func retry(_ serial: String) {
        revision += 1
        paused.remove(serial)
        manual.insert(serial)
        ready.removeValue(forKey: serial)
        defaults.set(Array(paused), forKey: "androidUSBPaused")
    }

    func refresh() {
        checked.removeAll()
        nudge()
    }

    func shutdown() async {
        let pending = task
        stop()
        revision += 1
        await pending?.value
        // Never spawn `adb server` at quit when nothing used ADB.
        guard !ports.isEmpty, isServerRunning() else { return }
        // Remove only forwards allocated by this instance and still owned by it.
        guard let output = try? await command(["forward", "--list"]) else { return }
        for (serial, port) in ports {
            if output.split(separator: "\n").contains(where: {
                $0.split(whereSeparator: \.isWhitespace).map(String.init)
                    == [serial, "tcp:\(port)", "tcp:9000"]
            }) {
                _ = try? await command(["-s", serial, "forward", "--remove", "tcp:\(port)"])
            }
        }
    }

    func pollOnce() async {
        guard !polling else { return }
        polling = true
        defer { polling = false }

        guard isServerRunning() else {
            for serial in Array(ready.keys) { onUnavailable?(serial) }
            ready.removeAll()
            if !devices.isEmpty { devices = [] }
            if issue != nil { issue = nil }
            return
        }

        let generation = revision
        do {
            let found = AndroidUSBDevice.parse(try await command(["devices", "-l"]))
            let forwards = try await command(["forward", "--list"])
            guard generation == revision, !Task.isCancelled else { return }
            let online = Set(found.filter { $0.state == "device" && !ignoredSerials.contains($0.id) }.map(\.id))
            for serial in Array(ready.keys) where !online.contains(serial) {
                ready.removeValue(forKey: serial)
                onUnavailable?(serial)
            }
            var updated: [AndroidUSBDevice] = []
            for var device in found {
                let serial = device.id
                if ignoredSerials.contains(serial) { continue }
                let old = devices.first { $0.id == serial }
                // A replug may be so quick that no offline snapshot was observed.
                if let old, old.transportID != device.transportID {
                    ready.removeValue(forKey: serial)
                    checked.remove(serial)
                    onUnavailable?(serial)
                }
                if device.state != "device" {
                    device.message = device.state == "unauthorized"
                        ? "请在平板上允许这台 Mac 进行 USB 调试" : "设备离线，请解锁平板或重新插线"
                    updated.append(device)
                    continue
                }
                if !checked.contains(serial) {
                    var matchedPackage: ReceiverPackage?
                    for candidate in Self.supportedReceivers {
                        let result = (try? await command(["-s", serial, "shell", "pm", "path", candidate.packageID])) ?? ""
                        guard generation == revision, !Task.isCancelled else { return }
                        if result.contains("package:") {
                            matchedPackage = candidate
                            break
                        }
                    }
                    checked.insert(serial)
                    if let matchedPackage { installed[serial] = matchedPackage }
                    else { installed.removeValue(forKey: serial) }
                }
                let installedPkg = installed[serial]
                device.compatible = installedPkg != nil
                guard let installedPkg else {
                    // Don't display/control unrelated phones that have no receiver.
                    continue
                }
                let automatic = defaults.object(forKey: "autostart") == nil || defaults.bool(forKey: "autostart")
                if paused.contains(serial) || (!automatic && !manual.contains(serial)) {
                    device.message = "已暂停自动连接，点击连接恢复"
                } else {
                    do {
                        let previousPort = ports[serial]
                        let mappingExists = previousPort.map { port in
                            forwards.split(separator: "\n").contains {
                                $0.split(whereSeparator: \.isWhitespace).map(String.init)
                                    == [serial, "tcp:\(port)", "tcp:9000"]
                            }
                        } ?? false
                        var port = previousPort
                        if !mappingExists {
                            // Allocate rather than steal an existing user's/device's port.
                            let output = try await command(["-s", serial, "forward", "tcp:0", "tcp:9000"])
                            guard let allocated = UInt16(output.trimmingCharacters(in: .whitespacesAndNewlines)), allocated > 0 else {
                                throw NSError(domain: "AndroidUSB", code: 2,
                                              userInfo: [NSLocalizedDescriptionKey: "ADB 未返回有效转发端口"])
                            }
                            port = allocated
                            ports[serial] = allocated
                        }
                        guard generation == revision, !Task.isCancelled else { return }
                        guard let port else { continue }
                        if ready[serial] != port {
                            _ = try await command(["-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"])
                            guard generation == revision, !Task.isCancelled else { return }
                            _ = try await command(["-s", serial, "shell", "am", "start", "-n", installedPkg.activityComponent])
                            guard generation == revision, !Task.isCancelled else { return }
                            ready[serial] = port
                            device.port = port
                            onReady?(serial, port)
                        }
                        device.port = port
                        device.message = "USB (ADB 兼容模式) · 已就绪"
                    } catch {
                        if ready.removeValue(forKey: serial) != nil { onUnavailable?(serial) }
                        device.message = "连接失败：\(error.localizedDescription)"
                    }
                }
                updated.append(device)
            }
            guard generation == revision, !Task.isCancelled else { return }
            // Keep known receiver rows available during an unplug.
            for var old in devices where !found.contains(where: { $0.id == old.id })
                && !ignoredSerials.contains(old.id) && old.compatible {
                old.state = "disconnected"
                old.port = nil
                old.message = "USB 已断开 · 等待重新插入"
                updated.append(old)
            }
            if devices != updated { devices = updated }
            if issue != nil { issue = nil }
        } catch {
            let message = error.localizedDescription
            if issue != message { issue = message }
            // Don't advertise a live path after ADB itself has failed.
            for serial in Array(ready.keys) { onUnavailable?(serial) }
            ready.removeAll()
        }
    }

    /// Execute off the UI thread, with a bounded lifetime. No shell interpolation
    /// and no global adb kill-server/reset (other devices may be in use).
    nonisolated static func run(_ executable: URL, arguments: [String], timeout: TimeInterval = 6) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            process.terminationHandler = { process in
                let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: output)
                } else {
                    continuation.resume(throwing: NSError(domain: "AndroidUSB", code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                   ? "ADB 命令超时或被中断，请检查 USB 连接" : output.trimmingCharacters(in: .whitespacesAndNewlines)]))
                }
            }
            do {
                try process.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak process] in
                    guard let process, process.isRunning else { return }
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak process] in
                        if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                }
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }
}
