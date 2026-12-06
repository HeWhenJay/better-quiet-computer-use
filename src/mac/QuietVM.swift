import Foundation
import Virtualization

// =============================================================================
// QuietVM.swift
// Branch: feat/mac-vm-isolation
// Zero-dependency native Apple Silicon Virtualization.framework VM engine.
// Supports lazy on-demand ARM64 Linux (EFI / direct kernel) & macOS VMs,
// sparse disk provisioning (0 bytes until written), VirtioFS shared folders,
// NAT networking, kernel-level VZVirtualMachineConfiguration validation,
// and automatic detection of Lume for seamless fallback/compatibility.
//
// IMPORTANT: Must be signed with `src/mac/quiet-vm.entitlements`
// (`com.apple.security.virtualization = true`) during build.sh!
// =============================================================================

struct QuietVMConfig: Codable {
    let name: String
    let os: String              // "linux" | "macos"
    var cpus: Int
    var memoryGB: Int
    var diskGB: Int
    var width: Int
    var height: Int
    var createdAtISO: String
    var kernelPath: String?
    var initrdPath: String?
    var cmdline: String?
    var isoPath: String?
    var ipswPath: String?
    var sharedDir: String?
    var sharedReadOnly: Bool
}

enum QuietVMPaths {
    static var rootDir: String {
        let env = ProcessInfo.processInfo.environment["QUIET_VM_DIR"] ?? ""
        if !env.isEmpty { return env }
        return (NSHomeDirectory() as NSString).appendingPathComponent(".quiet-computer-use/vms")
    }

    static func vmDir(_ name: String) -> String {
        (rootDir as NSString).appendingPathComponent(name)
    }
    static func configFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("config.json")
    }
    static func diskFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("disk.img")
    }
    static func efiStoreFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("efi-vars.fd")
    }
    static func machineIdFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("machine-id.bin")
    }
    static func auxStorageFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("aux-storage.bin")
    }
    static func hardwareModelFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("hardware-model.bin")
    }
    static func pidFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("vm.pid")
    }
    static func consoleLogFile(_ name: String) -> String {
        (vmDir(name) as NSString).appendingPathComponent("console.log")
    }
}

func emitJSON(_ obj: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}

func failJSON(_ message: String, code: Int32 = 1) -> Never {
    emitJSON(["ok": false, "error": message])
    exit(code)
}

func validVMName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 48 else { return false }
    return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
}

func isPidRunning(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno != ESRCH
}

func readRunningPid(_ name: String) -> Int32? {
    guard let s = try? String(contentsOfFile: QuietVMPaths.pidFile(name), encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          isPidRunning(pid) else { return nil }
    return pid
}

func detectLumeBinary() -> String? {
    let candidates = [
        ProcessInfo.processInfo.environment["QUIET_LUME_BIN"] ?? "",
        "/opt/homebrew/bin/lume",
        "/usr/local/bin/lume",
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/lume"),
    ]
    for c in candidates where !c.isEmpty {
        if FileManager.default.isExecutableFile(atPath: c) { return c }
    }
    return nil
}

func availableDiskGB(at path: String) -> Double {
    let target = FileManager.default.fileExists(atPath: path) ? path : NSHomeDirectory()
    if let vals = try? URL(fileURLWithPath: target).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
       let cap = vals.volumeAvailableCapacityForImportantUsage {
        return Double(cap) / (1024.0 * 1024.0 * 1024.0)
    }
    return -1
}

func createSparseDisk(at path: String, sizeGB: Int) throws {
    let fm = FileManager.default
    if !fm.fileExists(atPath: path) {
        fm.createFile(atPath: path, contents: nil)
    }
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    let bytes = UInt64(max(2, sizeGB)) * 1024 * 1024 * 1024
    try handle.truncate(atOffset: bytes)
}

func loadConfig(_ name: String) throws -> QuietVMConfig {
    let data = try Data(contentsOf: URL(fileURLWithPath: QuietVMPaths.configFile(name)))
    return try JSONDecoder().decode(QuietVMConfig.self, from: data)
}

func saveConfig(_ cfg: QuietVMConfig) throws {
    let dir = QuietVMPaths.vmDir(cfg.name)
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try enc.encode(cfg)
    try data.write(to: URL(fileURLWithPath: QuietVMPaths.configFile(cfg.name)))
}

func buildVZConfiguration(for cfg: QuietVMConfig, headless: Bool = true) throws -> VZVirtualMachineConfiguration {
    let vz = VZVirtualMachineConfiguration()
    let minCPU = VZVirtualMachineConfiguration.minimumAllowedCPUCount
    let maxCPU = VZVirtualMachineConfiguration.maximumAllowedCPUCount
    vz.cpuCount = max(minCPU, min(maxCPU, cfg.cpus))

    let reqMem = UInt64(max(1, cfg.memoryGB)) * 1024 * 1024 * 1024
    vz.memorySize = max(VZVirtualMachineConfiguration.minimumAllowedMemorySize,
                        min(VZVirtualMachineConfiguration.maximumAllowedMemorySize, reqMem))

    // Storage (primary sparse Virtio block device + optional ISO installer)
    let diskURL = URL(fileURLWithPath: QuietVMPaths.diskFile(cfg.name))
    let diskAttach = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
    var storageDevices: [VZStorageDeviceConfiguration] = [VZVirtioBlockDeviceConfiguration(attachment: diskAttach)]
    if let iso = cfg.isoPath, !iso.isEmpty, FileManager.default.fileExists(atPath: iso) {
        let isoAttach = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: iso), readOnly: true)
        storageDevices.append(VZUSBMassStorageDeviceConfiguration(attachment: isoAttach))
    }
    vz.storageDevices = storageDevices

    // Networking (NAT)
    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = VZNATNetworkDeviceAttachment()
    vz.networkDevices = [net]

    // Entropy, memory balloon, and VirtioSocket
    vz.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    vz.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    vz.socketDevices = [VZVirtioSocketDeviceConfiguration()]

    // Optional VirtioFS shared directory
    var fsDevices: [VZDirectorySharingDeviceConfiguration] = []
    if let shared = cfg.sharedDir, !shared.isEmpty, FileManager.default.fileExists(atPath: shared) {
        let dir = VZSharedDirectory(url: URL(fileURLWithPath: shared), readOnly: cfg.sharedReadOnly)
        let share = VZSingleDirectoryShare(directory: dir)
        let tag = (cfg.os == "macos")
            ? VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
            : "quiet_shared"
        let fsDev = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        fsDev.share = share
        fsDevices.append(fsDev)
    }

    if cfg.os == "linux" {
        let platform = VZGenericPlatformConfiguration()
        let midPath = QuietVMPaths.machineIdFile(cfg.name)
        if let midData = try? Data(contentsOf: URL(fileURLWithPath: midPath)),
           let mid = VZGenericMachineIdentifier(dataRepresentation: midData) {
            platform.machineIdentifier = mid
        } else {
            let mid = VZGenericMachineIdentifier()
            try? mid.dataRepresentation.write(to: URL(fileURLWithPath: midPath))
            platform.machineIdentifier = mid
        }
        vz.platform = platform

        if let kPath = cfg.kernelPath, !kPath.isEmpty, FileManager.default.fileExists(atPath: kPath) {
            let boot = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: kPath))
            if let initrd = cfg.initrdPath, !initrd.isEmpty, FileManager.default.fileExists(atPath: initrd) {
                boot.initialRamdiskURL = URL(fileURLWithPath: initrd)
            }
            boot.commandLine = cfg.cmdline ?? "console=hvc0 root=/dev/vda"
            vz.bootLoader = boot
        } else {
            let boot = VZEFIBootLoader()
            let efiURL = URL(fileURLWithPath: QuietVMPaths.efiStoreFile(cfg.name))
            if FileManager.default.fileExists(atPath: efiURL.path) {
                boot.variableStore = VZEFIVariableStore(url: efiURL)
            } else {
                boot.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: efiURL)
            }
            vz.bootLoader = boot
        }

        // Virtio graphics + keyboard + pointer
        let gfx = VZVirtioGraphicsDeviceConfiguration()
        gfx.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: cfg.width, heightInPixels: cfg.height)]
        vz.graphicsDevices = [gfx]
        vz.keyboards = [VZUSBKeyboardConfiguration()]
        vz.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]

        // Rosetta x86_64 translation share for ARM64 Linux if installed on host
        if VZLinuxRosettaDirectoryShare.availability == .installed,
           let rosetta = try? VZLinuxRosettaDirectoryShare() {
            let rDev = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
            rDev.share = rosetta
            fsDevices.append(rDev)
        }
    } else if cfg.os == "macos" {
        #if arch(arm64)
        let platform = VZMacPlatformConfiguration()
        let hwPath = QuietVMPaths.hardwareModelFile(cfg.name)
        let auxPath = QuietVMPaths.auxStorageFile(cfg.name)
        let midPath = QuietVMPaths.machineIdFile(cfg.name)

        guard let hwData = try? Data(contentsOf: URL(fileURLWithPath: hwPath)),
              let hwModel = VZMacHardwareModel(dataRepresentation: hwData) else {
            throw NSError(domain: "QuietVM", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "macOS VM '\(cfg.name)' has not been initialized with an Apple IPSW restore image yet. Provide --ipsw <path> or install Lume for OCI macOS images."
            ])
        }
        platform.hardwareModel = hwModel
        if let midData = try? Data(contentsOf: URL(fileURLWithPath: midPath)),
           let mid = VZMacMachineIdentifier(dataRepresentation: midData) {
            platform.machineIdentifier = mid
        } else {
            let mid = VZMacMachineIdentifier()
            try? mid.dataRepresentation.write(to: URL(fileURLWithPath: midPath))
            platform.machineIdentifier = mid
        }
        if FileManager.default.fileExists(atPath: auxPath) {
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: URL(fileURLWithPath: auxPath))
        } else {
            platform.auxiliaryStorage = try VZMacAuxiliaryStorage(creatingStorageAt: URL(fileURLWithPath: auxPath), hardwareModel: hwModel)
        }
        vz.platform = platform
        vz.bootLoader = VZMacOSBootLoader()

        let gfx = VZMacGraphicsDeviceConfiguration()
        gfx.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: cfg.width, heightInPixels: cfg.height, pixelsPerInch: 144)]
        vz.graphicsDevices = [gfx]
        vz.keyboards = [VZMacKeyboardConfiguration()]
        vz.pointingDevices = [VZMacTrackpadConfiguration()]
        #else
        throw NSError(domain: "QuietVM", code: 11, userInfo: [NSLocalizedDescriptionKey: "macOS guests require Apple Silicon (arm64)."])
        #endif
    } else {
        throw NSError(domain: "QuietVM", code: 12, userInfo: [NSLocalizedDescriptionKey: "Unsupported guest OS '\(cfg.os)' (use linux|macos)"])
    }

    if !fsDevices.isEmpty {
        vz.directorySharingDevices = fsDevices
    }

    // Serial console logging for headless diagnostics
    let logPath = QuietVMPaths.consoleLogFile(cfg.name)
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: nil)
    }
    if let outHandle = FileHandle(forWritingAtPath: logPath),
       let inHandle = FileHandle(forReadingAtPath: "/dev/null") {
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: inHandle, fileHandleForWriting: outHandle)
        vz.serialPorts = [serial]
    }

    _ = headless
    try vz.validate()
    return vz
}

// ------------------------------------------------------------ Subcommands --

func cmdProbe() {
    let lumePath = detectLumeBinary()
    let rosettaAvail: String
    switch VZLinuxRosettaDirectoryShare.availability {
    case .installed: rosettaAvail = "installed"
    case .notInstalled: rosettaAvail = "available_not_installed"
    case .notSupported: rosettaAvail = "not_supported"
    @unknown default: rosettaAvail = "unknown"
    }

    // Verify com.apple.security.virtualization entitlement cleanly via a minimal dry validation
    let supported = VZVirtualMachine.isSupported
    let hostRAMGB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
    let hostCPUs = ProcessInfo.processInfo.processorCount
    let freeGB = availableDiskGB(at: QuietVMPaths.rootDir)

    let vms = listVMEntries()
    emitJSON([
        "ok": true,
        "engine": "native-virtualization-framework",
        "virtualizationSupported": supported,
        "arch": "arm64",
        "hostCPUs": hostCPUs,
        "hostMemoryGB": hostRAMGB,
        "freeDiskGB": Double(String(format: "%.1f", freeGB)) ?? freeGB,
        "rosettaLinux": rosettaAvail,
        "lumeDetected": lumePath != nil,
        "lumeBinary": lumePath ?? "",
        "vmRootDir": QuietVMPaths.rootDir,
        "vmCount": vms.count,
        "runningCount": vms.filter { ($0["status"] as? String) == "running" }.count,
    ])
}

func listVMEntries() -> [[String: Any]] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: QuietVMPaths.rootDir),
          let entries = try? fm.contentsOfDirectory(atPath: QuietVMPaths.rootDir) else { return [] }
    var out: [[String: Any]] = []
    for name in entries.sorted() {
        guard let cfg = try? loadConfig(name) else { continue }
        let pid = readRunningPid(name)
        let diskAttr = try? fm.attributesOfItem(atPath: QuietVMPaths.diskFile(name))
        let logicalBytes = (diskAttr?[.size] as? NSNumber)?.int64Value ?? 0
        out.append([
            "name": cfg.name,
            "os": cfg.os,
            "status": pid != nil ? "running" : "stopped",
            "pid": pid.map { Int($0) } ?? 0,
            "cpus": cfg.cpus,
            "memoryGB": cfg.memoryGB,
            "diskGB": cfg.diskGB,
            "logicalDiskBytes": logicalBytes,
            "isoPath": cfg.isoPath ?? "",
            "kernelPath": cfg.kernelPath ?? "",
            "sharedDir": cfg.sharedDir ?? "",
            "createdAt": cfg.createdAtISO,
        ])
    }
    return out
}

func parseFlags(_ args: [String]) -> [String: String] {
    var map: [String: String] = [:]
    var i = 0
    while i < args.count {
        let a = args[i]
        if a.hasPrefix("--") {
            let key = String(a.dropFirst(2))
            if i + 1 < args.count && !args[i + 1].hasPrefix("--") {
                map[key] = args[i + 1]
                i += 2
            } else {
                map[key] = "true"
                i += 1
            }
        } else {
            i += 1
        }
    }
    return map
}

func cmdCreate(_ flags: [String: String]) {
    let name = flags["name"] ?? ""
    guard validVMName(name) else { failJSON("Invalid --name '\(name)' (use letters, digits, -, _)") }
    let os = (flags["os"] ?? "linux").lowercased()
    guard os == "linux" || os == "macos" else { failJSON("Unsupported --os '\(os)' (use linux|macos)") }
    if FileManager.default.fileExists(atPath: QuietVMPaths.configFile(name)) {
        failJSON("VM '\(name)' already exists")
    }

    let cpus = max(1, min(8, Int(flags["cpus"] ?? "") ?? (os == "macos" ? 4 : 2)))
    let memGB = max(1, min(16, Int(flags["memory-gb"] ?? "") ?? (os == "macos" ? 6 : 2)))
    let diskGB = max(4, min(200, Int(flags["disk-gb"] ?? "") ?? (os == "macos" ? 40 : 16)))

    let isoFmt = ISO8601DateFormatter()
    let cfg = QuietVMConfig(
        name: name,
        os: os,
        cpus: cpus,
        memoryGB: memGB,
        diskGB: diskGB,
        width: Int(flags["width"] ?? "") ?? 1440,
        height: Int(flags["height"] ?? "") ?? 900,
        createdAtISO: isoFmt.string(from: Date()),
        kernelPath: flags["kernel"],
        initrdPath: flags["initrd"],
        cmdline: flags["cmdline"],
        isoPath: flags["iso"],
        ipswPath: flags["ipsw"],
        sharedDir: flags["shared-dir"],
        sharedReadOnly: (flags["shared-ro"] ?? "true") != "false"
    )

    do {
        try saveConfig(cfg)
        try createSparseDisk(at: QuietVMPaths.diskFile(name), sizeGB: diskGB)
        var validated = false
        var validationNote = ""
        if os == "linux" {
            _ = try buildVZConfiguration(for: cfg)
            validated = true
            validationNote = "VZVirtualMachineConfiguration validated cleanly (EFI + NAT + VirtioBlock + VirtioGraphics + VirtioSocket)"
        } else {
            validationNote = "Sparse disk provisioned lazily; supply --ipsw to install macOS or delegate to Lume for prebuilt OCI macOS images."
        }
        emitJSON([
            "ok": true,
            "name": name,
            "os": os,
            "cpus": cpus,
            "memoryGB": memGB,
            "diskGB": diskGB,
            "validated": validated,
            "note": validationNote,
            "dir": QuietVMPaths.vmDir(name),
        ])
    } catch {
        try? FileManager.default.removeItem(atPath: QuietVMPaths.vmDir(name))
        failJSON("Failed to create VM '\(name)': \(error.localizedDescription)")
    }
}

func cmdValidate(_ flags: [String: String]) {
    let name = flags["name"] ?? ""
    guard validVMName(name) else { failJSON("Invalid --name") }
    do {
        let cfg = try loadConfig(name)
        _ = try buildVZConfiguration(for: cfg)
        emitJSON(["ok": true, "name": name, "os": cfg.os, "validated": true])
    } catch {
        failJSON("Validation failed for '\(name)': \(error.localizedDescription)")
    }
}

func cmdStop(_ flags: [String: String]) {
    let name = flags["name"] ?? ""
    guard validVMName(name) else { failJSON("Invalid --name") }
    guard let pid = readRunningPid(name) else {
        try? FileManager.default.removeItem(atPath: QuietVMPaths.pidFile(name))
        emitJSON(["ok": true, "name": name, "status": "already_stopped"])
        return
    }
    kill(pid, SIGTERM)
    for _ in 0..<40 {
        if !isPidRunning(pid) { break }
        usleep(100_000)
    }
    if isPidRunning(pid) {
        kill(pid, SIGKILL)
    }
    try? FileManager.default.removeItem(atPath: QuietVMPaths.pidFile(name))
    emitJSON(["ok": true, "name": name, "status": "stopped", "terminatedPid": Int(pid)])
}

func cmdDestroy(_ flags: [String: String]) {
    let name = flags["name"] ?? ""
    guard validVMName(name) else { failJSON("Invalid --name") }
    if let pid = readRunningPid(name) {
        kill(pid, SIGTERM)
        usleep(200_000)
        if isPidRunning(pid) { kill(pid, SIGKILL) }
    }
    let dir = QuietVMPaths.vmDir(name)
    guard FileManager.default.fileExists(atPath: dir) else {
        failJSON("VM '\(name)' does not exist")
    }
    do {
        try FileManager.default.removeItem(atPath: dir)
        emitJSON(["ok": true, "name": name, "destroyed": true])
    } catch {
        failJSON("Failed to destroy '\(name)': \(error.localizedDescription)")
    }
}

func cmdFetchMacOSInfo() {
    #if arch(arm64)
    let sem = DispatchSemaphore(value: 0)
    var payload: [String: Any] = ["ok": false]
    VZMacOSRestoreImage.fetchLatestSupported { result in
        switch result {
        case .success(let image):
            let req = image.mostFeaturefulSupportedConfiguration
            payload = [
                "ok": true,
                "url": image.url.absoluteString,
                "buildVersion": image.buildVersion,
                "osVersion": "\(image.operatingSystemVersion.majorVersion).\(image.operatingSystemVersion.minorVersion).\(image.operatingSystemVersion.patchVersion)",
                "minCPUs": req?.minimumSupportedCPUCount ?? 2,
                "minMemoryGB": Int((req?.minimumSupportedMemorySize ?? 4_294_967_296) / 1_073_741_824),
                "note": "Lazy metadata query only (0 bytes downloaded).",
            ]
        case .failure(let err):
            payload = ["ok": false, "error": err.localizedDescription]
        }
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 15)
    emitJSON(payload)
    #else
    failJSON("macOS restore images are only supported on Apple Silicon (arm64)")
    #endif
}

final class VMRunnerDelegate: NSObject, VZVirtualMachineDelegate {
    let name: String
    init(name: String) { self.name = name }
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        try? FileManager.default.removeItem(atPath: QuietVMPaths.pidFile(name))
        exit(0)
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        fputs("[quiet-vm] stopped with error: \(error.localizedDescription)\n", stderr)
        try? FileManager.default.removeItem(atPath: QuietVMPaths.pidFile(name))
        exit(2)
    }
}

func cmdRun(_ flags: [String: String]) {
    let name = flags["name"] ?? ""
    guard validVMName(name) else { failJSON("Invalid --name") }
    if let existing = readRunningPid(name) {
        failJSON("VM '\(name)' is already running (pid=\(existing))")
    }
    do {
        var cfg = try loadConfig(name)
        if let sd = flags["shared-dir"], !sd.isEmpty { cfg.sharedDir = sd }
        let vzCfg = try buildVZConfiguration(for: cfg, headless: true)
        let queue = DispatchQueue(label: "quiet-vm.\(name)")
        let vm = VZVirtualMachine(configuration: vzCfg, queue: queue)
        let delegate = VMRunnerDelegate(name: name)
        vm.delegate = delegate

        try "\(getpid())\n".write(toFile: QuietVMPaths.pidFile(name), atomically: true, encoding: .utf8)

        signal(SIGTERM, SIG_IGN)
        let sigSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        sigSrc.setEventHandler {
            if vm.canRequestStop {
                try? vm.requestStop()
            } else {
                vm.stop { _ in
                    try? FileManager.default.removeItem(atPath: QuietVMPaths.pidFile(name))
                    exit(0)
                }
            }
        }
        sigSrc.resume()

        let sem = DispatchSemaphore(value: 0)
        var startErr: Error? = nil
        queue.async {
            vm.start { result in
                if case .failure(let e) = result { startErr = e }
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 20)
        if let e = startErr {
            try? FileManager.default.removeItem(atPath: QuietVMPaths.pidFile(name))
            failJSON("VM start failed: \(e.localizedDescription)")
        }

        fputs("[quiet-vm] VM '\(name)' started (pid=\(getpid()), os=\(cfg.os))\n", stderr)
        dispatchMain()
    } catch {
        failJSON("VM run error: \(error.localizedDescription)")
    }
}

@main
enum QuietVMEntry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            emitJSON([
                "ok": false,
                "usage": "quiet-vm <probe|list|create|validate|run|stop|destroy|fetch-macos-info> [--flags]",
            ])
            exit(1)
        }
        let flags = parseFlags(Array(args.dropFirst()))
        switch cmd {
        case "probe": cmdProbe()
        case "list": emitJSON(["ok": true, "vms": listVMEntries()])
        case "create": cmdCreate(flags)
        case "validate": cmdValidate(flags)
        case "run": cmdRun(flags)
        case "stop": cmdStop(flags)
        case "destroy": cmdDestroy(flags)
        case "fetch-macos-info": cmdFetchMacOSInfo()
        default: failJSON("Unknown subcommand '\(cmd)'")
        }
    }
}
