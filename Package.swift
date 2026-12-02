// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ntfsshift",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "ntfsshift",
            path: "Sources/ntfsshift",
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
            ]
        )
    ]
)
