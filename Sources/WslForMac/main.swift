import CryptoKit
import Foundation

private let manifestURL = URL(string: "https://raw.githubusercontent.com/microsoft/WSL/master/distributions/DistributionInfo.json")!

private struct DistroManifest: Decodable {
    struct Download: Decodable {
        let url: String
        let sha256: String?

        enum CodingKeys: String, CodingKey {
            case url = "Url"
            case sha256 = "Sha256"
        }
    }

    struct Distro: Decodable {
        let name: String
        let friendlyName: String
        let amd64URL: Download?
        let arm64URL: Download?

        enum CodingKeys: String, CodingKey {
            case name = "Name"
            case friendlyName = "FriendlyName"
            case amd64URL = "Amd64Url"
            case arm64URL = "Arm64Url"
        }
    }

    let modernDistributions: [String: [Distro]]

    enum CodingKeys: String, CodingKey {
        case modernDistributions = "ModernDistributions"
    }

    var distros: [Distro] { modernDistributions.values.flatMap { $0 } }
}

private enum AppError: Error, CustomStringConvertible {
    case usage(String)
    case command(String, Int32, String)
    case invalid(String)

    var description: String {
        switch self {
        case .usage(let text), .invalid(let text): return text
        case .command(let command, let status, let output):
            return "Command failed (\(status)): \(command)\n\(output)"
        }
    }
}

@discardableResult
private func run(_ executable: String, _ arguments: [String]) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.standardError
    try process.run()
    let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw AppError.command(([executable] + arguments).joined(separator: " "), process.terminationStatus, "")
    }
    return outputData
}

private func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func executable(_ name: String) throws -> String {
    let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
    for path in paths {
        let candidate = URL(fileURLWithPath: String(path)).appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    let fallback = "/usr/local/bin/\(name)"
    if FileManager.default.isExecutableFile(atPath: fallback) { return fallback }
    throw AppError.invalid("Executable not found: \(name).")
}

private func loadManifest() async throws -> DistroManifest {
    let (data, _) = try await URLSession.shared.data(from: manifestURL)
    return try JSONDecoder().decode(DistroManifest.self, from: data)
}

private func imageReference(_ name: String) throws -> String {
    let normalized = name.lowercased()
    guard !normalized.isEmpty,
          normalized.range(of: "^[a-z0-9]+([._-][a-z0-9]+)*$", options: .regularExpression) != nil else {
        throw AppError.invalid("Image names may contain only lowercase letters, numbers, '.', '_' or '-'.")
    }
    return "\(normalized):latest"
}

private func ensureMachineNameAvailable(_ name: String, container: String) throws {
    let data = try run(container, ["machine", "list", "--format", "json"])
    guard let machines = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        throw AppError.invalid("Unable to parse the container machine list.")
    }
    if machines.contains(where: { ($0["id"] as? String) == name }) {
        throw AppError.invalid("Container machine name is already in use: \(name)")
    }
}

private func setDefaultIfOnlyMachine(_ name: String, container: String) throws {
    let data = try run(container, ["machine", "list", "--format", "json"])
    guard let machines = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        throw AppError.invalid("Unable to parse the container machine list.")
    }
    if machines.count == 1 {
        try run(container, ["machine", "set-default", name])
    }
}

private func imageIsInstalled(_ reference: String, container: String) throws -> Bool {
    let data = try run(container, ["image", "list", "--format", "json"])
    guard let images = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        throw AppError.invalid("Unable to parse the container image list.")
    }
    print("Image check: reference=\(reference), installed count=\(images.count)")
    return images.contains {
        let configuration = $0["configuration"] as? [String: Any]
        guard let name = (configuration?["name"] as? String) ?? ($0["name"] as? String) else {
            print("Image check: name missing; entry=\($0)")
            return false
        }
        let normalized = name.lowercased()
        let matches = normalized == "docker.io/library/\(reference)" || normalized == reference.lowercased()
        print("Image check: reference=\(reference), installed=\(name), normalized=\(normalized), matches=\(matches)")
        return matches
    }
}

private func rootfsArchive(from downloaded: URL, in directory: URL) throws -> URL {
    let unzip = try executable("unzip")
    let extracted = directory.appendingPathComponent("package", isDirectory: true)
    try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
    try run(unzip, ["-oq", downloaded.path, "-d", extracted.path])
    let enumerator = FileManager.default.enumerator(at: extracted, includingPropertiesForKeys: nil)
    while let file = enumerator?.nextObject() as? URL {
        if ["install.tar", "install.tar.gz"].contains(file.lastPathComponent.lowercased()) {
            return file
        }
    }
    throw AppError.invalid("Could not find install.tar or install.tar.gz in the downloaded package.")
}

private func installDistro(_ distroName: String, machineName requestedName: String?, _ arch: String, noBoot: Bool) async throws {
    guard arch == "amd64" || arch == "arm64" else {
        throw AppError.invalid("Architecture must be amd64 or arm64.")
    }
    let container = try executable("container")
    let manifest = try await loadManifest()
    guard let distro = manifest.distros.first(where: { $0.name.caseInsensitiveCompare(distroName) == .orderedSame }) else {
        throw AppError.invalid("Distribution not found: \(distroName). Check the available distributions with '--list --online'.")
    }
    let machineName = requestedName ?? distro.name
    try ensureMachineNameAvailable(machineName, container: container)
    let image = try imageReference(distro.name)

    let imageAlreadyInstalled = try imageIsInstalled(image, container: container)
    if !imageAlreadyInstalled {
        guard let download = arch == "arm64" ? distro.arm64URL : distro.amd64URL,
              let url = URL(string: download.url) else {
            throw AppError.invalid("\(distroName) does not provide a download for the \(arch) architecture.")
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let downloaded = temporary.appendingPathComponent(url.lastPathComponent)
        print("Downloading distribution: \(distro.name) (\(arch))")
        let curl = try executable("curl")
        try runAttached(curl, ["--fail", "--location", "--progress-bar", "--output", downloaded.path, url.absoluteString])
        if let expected = download.sha256?.lowercased().replacingOccurrences(of: "0x", with: "") {
            guard try sha256(of: downloaded) == expected else {
                throw AppError.invalid("The downloaded file's SHA-256 does not match the manifest.")
            }
        }

        let archive: URL
        if ["appx", "appxbundle", "zip"].contains(downloaded.pathExtension.lowercased()) {
            archive = try rootfsArchive(from: downloaded, in: temporary)
        } else {
            archive = downloaded
        }
        let context = temporary.appendingPathComponent("build", isDirectory: true)
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
        try Data("FROM scratch\nADD rootfs.tar /\n".utf8).write(to: context.appendingPathComponent("Dockerfile"))
        try FileManager.default.copyItem(at: archive, to: context.appendingPathComponent("rootfs.tar"))
        print("Building container image: \(image)")
        try run(container, ["build", "--progress", "auto", "--platform", "linux/\(arch)", "--tag", image, context.path])
    } else {
        print("Using already-installed image: \(image) (skipping download and build)")
    }

    var createArguments = ["machine", "create", "--name", machineName, "--arch", arch]
    if noBoot { createArguments.append("--no-boot") }
    createArguments.append(image)
    try run(container, createArguments)
    try setDefaultIfOnlyMachine(machineName, container: container)
    print("Image: \(image)")
    print("container machine: \(machineName)")
}

private func runAttached(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardInput = FileHandle.standardInput
    process.standardOutput = FileHandle.standardOutput
    process.standardError = FileHandle.standardError
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw AppError.command(([executable] + arguments).joined(separator: " "), process.terminationStatus, "")
    }
}

private func runMachine(name: String?, arguments: [String]) throws {
    let container = try executable("container")
    var command = ["machine", "run", "-i", "-t"]
    if let name { command += ["-n", name] }
    command += arguments
    // Keep the shell's foreground process group so container can read the terminal.
    var argv = ([container] + command).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    execv(container, &argv)
    throw AppError.invalid("Cannot execute \(container): \(String(cString: strerror(errno)))")
}

@main
private struct WslMachineCLI {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.isEmpty {
                try runMachine(name: nil, arguments: [])
                return
            }
            guard let command = args.first else { throw AppError.usage("Usage: wsl [--distribution <machine>] | --list [--online] | --install <distribution> [--name <machine>] [--arch amd64|arm64] [--no-boot] | --update") }
            switch command {
            case "--unregister":
                guard args.count == 2 else { throw AppError.usage("Usage: wsl --unregister <machine>") }
                let container = try executable("container")
                try run(container, ["machine", "rm", args[1]])
            case "--terminate", "-t":
                guard args.count == 2 else { throw AppError.usage("Usage: wsl --terminate <machine> (or -t <machine>)") }
                let container = try executable("container")
                try run(container, ["machine", "stop", args[1]])
            case "--set-default", "-s":
                guard args.count == 2 else { throw AppError.usage("Usage: wsl --set-default <machine> (or -s <machine>)") }
                let container = try executable("container")
                try run(container, ["machine", "set-default", args[1]])
            case "--update":
                guard args.count == 1 else { throw AppError.usage("Usage: wsl --update") }
                let container = try executable("container")
                try runAttached(container, ["--version"])
                try runAttached(container, ["system", "stop"])
                try runAttached("/usr/local/bin/update-container.sh", [])
                try runAttached(container, ["system", "start"])
                try runAttached(container, ["--version"])
            case "--distribution", "-d":
                guard args.count >= 2 else {
                    throw AppError.usage("Usage: wsl --distribution <machine> [command args...]")
                }
                try runMachine(name: args[1], arguments: Array(args.dropFirst(2)))
            case "--list", "-l":
                guard args.count == 1 || (args.count == 2 && args[1] == "--online") else {
                    throw AppError.usage("Usage: wsl --list [--online]")
                }
                if args.count == 1 {
                    let container = try executable("container")
                    let output = try run(container, ["machine", "list", "--format", "table"])
                    print(String(decoding: output, as: UTF8.self), terminator: "")
                } else {
                    let manifest = try await loadManifest()
                    for distro in manifest.distros.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                        print("\(distro.name)\t\(distro.friendlyName)")
                    }
                }
            case "--install":
                guard args.count >= 2 else {
                    throw AppError.usage("Usage: wsl --install <distribution> [--name <machine>] [--arch amd64|arm64] [--no-boot]")
                }
                var name: String?
                var arch = "arm64"
                var noBoot = false
                var index = 2
                while index < args.count {
                    switch args[index] {
                    case "--name" where index + 1 < args.count:
                        name = args[index + 1]
                        index += 2
                    case "--arch" where index + 1 < args.count:
                        arch = args[index + 1]
                        index += 2
                    case "--no-boot":
                        noBoot = true
                        index += 1
                    default:
                        throw AppError.usage("Unknown option or missing value: \(args[index])")
                    }
                }
                try await installDistro(args[1], machineName: name, arch, noBoot: noBoot)
            default:
                try runMachine(name: nil, arguments: args)
            }
        } catch {
            fputs("Error: \(error)\n", stderr)
            exit(1)
        }
    }
}
