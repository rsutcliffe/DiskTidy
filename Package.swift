// swift-tools-version:5.9
import PackageDescription

var products: [Product] = [.library(name: "DiskTidyCore", targets: ["DiskTidyCore"])]
var targets: [Target] = [
    .target(name: "DiskTidyCore"),
    .testTarget(name: "DiskTidyCoreTests", dependencies: ["DiskTidyCore"]),
]

#if os(macOS)
// The SwiftUI app itself only builds on macOS.
products.append(.executable(name: "DiskTidy", targets: ["DiskTidy"]))
targets.append(.executableTarget(name: "DiskTidy", dependencies: ["DiskTidyCore"]))
#endif

let package = Package(
    name: "DiskTidy",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
