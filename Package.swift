// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuotaMeter",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuotaMeterDomain", targets: ["QuotaMeterDomain"]),
        .library(name: "QuotaMeterAppCore", targets: ["QuotaMeterAppCore"]),
        .library(name: "QuotaMeterWidgetCore", targets: ["QuotaMeterWidgetCore"]),
    ],
    targets: [
        .target(name: "QuotaMeterDomain"),
        .target(name: "QuotaMeterAppCore", dependencies: ["QuotaMeterDomain"]),
        .target(name: "QuotaMeterWidgetCore", dependencies: ["QuotaMeterDomain"]),
        .testTarget(name: "QuotaMeterTests", dependencies: ["QuotaMeterDomain", "QuotaMeterAppCore", "QuotaMeterWidgetCore"]),
    ]
)
