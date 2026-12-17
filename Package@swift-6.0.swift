// swift-tools-version:6.0
//
// SafeSkyNetwork 0.3.1
// Client for the SafeSky Network API: your app or device publishes its position to the SafeSky Network and shows the traffic around it.
// Documentation: https://developers.safesky-network.com/docs
//
// Apple frameworks only (Foundation, CryptoKit, Network), no other dependency.
//
// This manifest serves Swift 6 and later: the Swift 6 language mode, with complete concurrency checking.
// Package.swift is the same package for Swift 5.9 and 5.10.

import PackageDescription

let package = Package(
    name: "SafeSkyNetwork",
    platforms: [.iOS(.v15), .macOS(.v12), .watchOS(.v8), .tvOS(.v15)],
    products: [
        .library(name: "SafeSkyNetwork", targets: ["SafeSkyNetwork"]),
    ],
    targets: [
        .target(name: "SafeSkyNetwork", path: "Sources/SafeSkyNetwork"),
        .testTarget(name: "SafeSkyNetworkTests", dependencies: ["SafeSkyNetwork"], path: "Tests/SafeSkyNetworkTests"),
        .executableTarget(name: "DemoCircuit", dependencies: ["SafeSkyNetwork"], path: "examples/DemoCircuit"),
        .executableTarget(name: "LiveCheck", dependencies: ["SafeSkyNetwork"], path: "examples/LiveCheck"),
    ],
    swiftLanguageModes: [.v6]
)
