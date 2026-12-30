// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kestrel",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "KestrelCore", targets: ["KestrelCore"]),
        .library(name: "KestrelCompute", targets: ["KestrelCompute"]),
        .library(name: "KestrelML", targets: ["KestrelML"]),
        .library(name: "KestrelPhotos", targets: ["KestrelPhotos"]),
        .library(name: "KestrelUI", targets: ["KestrelUI"]),
        .executable(name: "KestrelApp", targets: ["KestrelApp"]),
        .executable(name: "KestrelVerify", targets: ["KestrelVerify"])
    ],
    targets: [
        .target(
            name: "KestrelCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .target(
            name: "KestrelCompute",
            dependencies: ["KestrelCore"],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Accelerate")
            ]
        ),
        .target(
            name: "KestrelML",
            dependencies: ["KestrelCore"],
            linkerSettings: [
                .linkedFramework("Vision"),
                .linkedFramework("CoreML"),
                .linkedFramework("Accelerate")
            ]
        ),
        .target(
            name: "KestrelPhotos",
            dependencies: ["KestrelCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Photos"),
                .linkedFramework("ImageIO")
            ]
        ),
        .target(
            name: "KestrelUI",
            dependencies: [
                "KestrelCore",
                "KestrelCompute",
                "KestrelML",
                "KestrelPhotos"
            ],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("MetalKit")
            ]
        ),
        .executableTarget(
            name: "KestrelApp",
            dependencies: [
                "KestrelCore",
                "KestrelCompute",
                "KestrelML",
                "KestrelPhotos",
                "KestrelUI"
            ]
        ),
        .executableTarget(
            name: "KestrelVerify",
            dependencies: [
                "KestrelCore",
                "KestrelCompute",
                "KestrelML",
                "KestrelPhotos",
                "KestrelUI"
            ]
        ),
        .testTarget(
            name: "KestrelTests",
            dependencies: [
                "KestrelCore",
                "KestrelCompute",
                "KestrelML",
                "KestrelPhotos"
            ]
        )
    ]
)
