// swift-tools-version: 6.0
//
// DepthCam: live metric depth (Apple Depth Pro 2, Core ML) and body tracking from a webcam.
//
import Foundation
import PackageDescription

// The Info.plist is linked into the executable as well as copied into the .app bundle by
// scripts/build.sh, so that the camera usage description is present however the binary is started.
let infoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Support/Info.plist").path

let package = Package(
    name: "DepthCam",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "DepthCam",
            path: "Sources/DepthCam",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist", "-Xlinker", infoPlist,
                ])
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
