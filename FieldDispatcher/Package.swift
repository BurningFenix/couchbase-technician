// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FieldDispatcher",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "FieldDispatcher",
            dependencies: ["CouchbaseLiteSwift"],
            // Newer SwiftPM build systems (Swift 6.4+) don't add an
            // @executable_path rpath, so `swift run` can't find the
            // CouchbaseLiteSwift.framework copied next to the binary.
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path"])
            ]
        ),
        // The same Couchbase Lite enterprise xcframework the iPhone app uses
        // (its macOS slice). Basic replication only — no vector search here.
        .binaryTarget(
            name: "CouchbaseLiteSwift",
            path: "../FieldCopilot/couchbase-lite-swift_xc_enterprise_4/CouchbaseLiteSwift.xcframework"
        ),
    ]
)
