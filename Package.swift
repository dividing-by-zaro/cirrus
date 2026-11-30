// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Cirrus",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Cirrus",
            path: "Sources/Cirrus",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications"),
            ]
        )
    ]
)
