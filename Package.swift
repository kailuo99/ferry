// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FerryKit",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "FerryKit", path: "Sources", exclude: ["App/FerryApp.swift","App/Hub.swift","App/Dashboard.swift","App/DriveDetail.swift","App/StoreAccess.swift","App/ReleaseUpdate.swift","App/Assets.xcassets","App/InfoPlist.xcstrings","App/Localizable.xcstrings"], sources: ["Shared","Copy","Recovery","App/Volumes.swift","App/Diagnostics.swift"])
    ]
)
