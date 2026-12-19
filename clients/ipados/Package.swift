// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QingKongiPad",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS("18.0"),
        .macCatalyst("18.0")
    ],
    products: [
        .library(
            name: "QingKongiPadKit",
            targets: ["QingKongiPad"]
        )
    ],
    targets: [
        .target(
            name: "CQingKongCore",
            path: "Sources/CQingKongCore",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("../../../../rust/qingkong-core/include")
            ]
        ),
        .target(
            name: "QingKongiPad",
            dependencies: ["CQingKongCore"],
            path: "Sources",
            exclude: [
                "CQingKongCore"
            ],
            linkerSettings: [
                .linkedFramework("UIKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreHaptics"),
                .linkedFramework("GameController")
            ]
        ),
        .executableTarget(
            name: "QingKongiPadTests",
            dependencies: ["QingKongiPad", "CQingKongCore"],
            path: "Tests",
            exclude: [
                "core_abi_stub.c"
            ],
            swiftSettings: [
                .define("QINGKONG_TEST_RUNNER")
            ]
        )
    ]
)
