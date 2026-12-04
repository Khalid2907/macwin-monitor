// swift-tools-version: 6.0
import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repoRoot = packageDir.deletingLastPathComponent().deletingLastPathComponent()
let depsInstallDir = repoRoot.appendingPathComponent(".deps/macos-install").path
let openSSLDir = FileManager.default.fileExists(atPath: "/opt/homebrew/opt/openssl@3/lib")
    ? "/opt/homebrew/opt/openssl@3"
    : "/usr/local/opt/openssl@3"

let package = Package(
    name: "WirelessDisplaySender",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "WirelessDisplayCore", targets: ["WirelessDisplayCore"]),
        .executable(name: "WirelessDisplaySenderApp", targets: ["WirelessDisplaySenderApp"])
    ],
    targets: [
        .target(
            name: "CWebRTCBridge",
            path: "CWebRTCBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags([
                    "-I\(depsInstallDir)/include",
                    "-I\(repoRoot.path)/shared/protocol"
                ]),
                .define("RTC_STATIC")
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-w",
                    "-L\(depsInstallDir)/lib",
                    "-L\(openSSLDir)/lib",
                    "\(depsInstallDir)/lib/libdatachannel.a",
                    "\(depsInstallDir)/lib/libjuice.a",
                    "\(depsInstallDir)/lib/libsrtp2.a",
                    "\(depsInstallDir)/lib/libusrsctp.a",
                    "\(openSSLDir)/lib/libssl.a",
                    "\(openSSLDir)/lib/libcrypto.a"
                ]),
                .linkedLibrary("c++"),
                .linkedFramework("Security"),
                .linkedFramework("Network")
            ]
        ),
        .target(
            name: "WirelessDisplayCore",
            dependencies: ["CWebRTCBridge"],
            path: ".",
            exclude: [
                "CWebRTCBridge",
                "App",
                "UI",
                "Tests",
                "Info.plist"
            ],
            sources: [
                "Display",
                "Capture",
                "Encoding",
                "Networking",
                "Session",
                "Security",
                "Diagnostics"
            ],
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("Security"),
                .linkedFramework("Network")
            ]
        ),
        .executableTarget(
            name: "WirelessDisplaySenderApp",
            dependencies: ["WirelessDisplayCore"],
            path: ".",
            exclude: [
                "CWebRTCBridge",
                "Display",
                "Capture",
                "Encoding",
                "Networking",
                "Session",
                "Security",
                "Diagnostics",
                "Tests",
                "Info.plist"
            ],
            sources: [
                "App",
                "UI"
            ]
        ),
        .testTarget(
            name: "WirelessDisplayTests",
            dependencies: ["WirelessDisplayCore"],
            path: "Tests"
        )
    ]
)
