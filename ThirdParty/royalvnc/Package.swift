// swift-tools-version: 6.0
// macOS library targets from royalapplications/royalvnc at 60a92e1a60e928b29c16230598efd5a97c134139.
import PackageDescription

let package = Package(
    name: "RoyalVNCKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "RoyalVNCKit", type: .dynamic, targets: ["RoyalVNCKit"])],
    targets: [
        .target(name: "RoyalVNCKit", dependencies: ["RoyalVNCKitC", "d3des", "libtommath", "libtomcrypt", "Z"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "RoyalVNCKitC"),
        .target(name: "d3des"),
        .target(name: "libtommath"),
        .target(name: "libtomcrypt", cSettings: [.unsafeFlags(["-Wno-shorten-64-to-32"])]),
        .target(name: "Z", linkerSettings: [.linkedLibrary("z")])
    ]
)
