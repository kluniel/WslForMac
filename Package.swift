// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WslForMac",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "wsl", targets: ["WslMachineCLI"])],
    targets: [.executableTarget(name: "WslMachineCLI")]
)
