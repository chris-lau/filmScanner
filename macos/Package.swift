// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FilmScanner",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FilmScannerHAL", targets: ["FilmScannerHAL"]),
        .library(name: "FilmEngineBridge", targets: ["FilmEngineBridge"]),
        .executable(name: "FilmScannerApp", targets: ["FilmScannerApp"]),
    ],
    targets: [
        // C shim that dynamically loads libsane.1.dylib via dlopen
        .target(
            name: "CSaneShim",
            path: "Sources/CSaneShim",
            publicHeadersPath: "include"
        ),

        // C ABI header for the platform-independent Rust processing engine
        .systemLibrary(
            name: "CFilmEngine",
            path: "Sources/CFilmEngine"
        ),

        // Layer 1: Hardware Abstraction Layer (Zero dependency on Layer 2 or Layer 3)
        .target(
            name: "FilmScannerHAL",
            dependencies: ["CSaneShim"],
            path: "Sources/FilmScannerHAL",
            linkerSettings: [
                .linkedFramework("ImageCaptureCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),

        // Safe Swift wrapper around the Rust C ABI
        .target(
            name: "FilmEngineBridge",
            dependencies: ["CFilmEngine"],
            path: "Sources/FilmEngineBridge",
            linkerSettings: [
                .unsafeFlags([
                    "-L../engine/target/release",
                    "-lfilm_engine_ffi",
                ]),
                .linkedFramework("CoreGraphics"),
            ]
        ),

        // Layer 3: macOS UI (Display & user input only; no image math)
        .executableTarget(
            name: "FilmScannerApp",
            dependencies: ["FilmScannerHAL", "FilmEngineBridge"],
            path: "Sources/FilmScannerApp",
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
            ]
        ),

        // CLT-compatible integration & HAL verification runner (runs without Xcode.app)
        .executableTarget(
            name: "FilmScannerVerify",
            dependencies: ["FilmScannerHAL", "FilmEngineBridge"],
            path: "Sources/FilmScannerVerify"
        ),

        // Unit & integration tests
        .testTarget(
            name: "FilmScannerHALTests",
            dependencies: ["FilmScannerHAL"],
            path: "Tests/FilmScannerHALTests"
        ),
        .testTarget(
            name: "FilmEngineBridgeTests",
            dependencies: ["FilmEngineBridge", "FilmScannerHAL"],
            path: "Tests/FilmEngineBridgeTests"
        ),
    ]
)
