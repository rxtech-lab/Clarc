// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RxCodePackages",
    defaultLocalization: "en",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "RxCodeExtensionSDK", targets: ["RxCodeExtensionSDK"]),
        .library(name: "RxCodeExtensionBuild", targets: ["RxCodeExtensionBuild"]),
        .library(name: "RxCodeExtensionDistribution", targets: ["RxCodeExtensionDistribution"]),
        .executable(name: "rxcode-extension", targets: ["rxcode-extension"]),
        .library(name: "RxCodeCore", targets: ["RxCodeCore"]),
        .library(name: "RxCodeChatKit", targets: ["RxCodeChatKit"]),
        .library(name: "RxCodeDesignKit", targets: ["RxCodeDesignKit"]),
        .library(name: "RxCodeEditor", targets: ["RxCodeEditor"]),
        .library(name: "RxCodeSync", targets: ["RxCodeSync"]),
        .library(name: "DiffView", targets: ["DiffView"]),
    ],
    dependencies: [
        .package(url: "https://github.com/rxtech-lab/RxAttachmentField.git", from: "0.1.0"),
        .package(url: "https://github.com/nalexn/ViewInspector", from: "0.10.0"),
        .package(url: "https://github.com/rxtech-lab/RxAgentSDK.git", .upToNextMinor(from: "1.6.1")),
        .package(url: "https://github.com/SDWebImage/libwebp-Xcode", from: "1.5.0"),
    ],
    targets: [
        // RxAgentSDK management sources vendored until the first SDK release exporting these modules.
        .target(name: "RxAgentManagement"),
        .target(name: "AgentManagementUI", dependencies: ["RxAgentManagement"]),
        .testTarget(name: "RxAgentManagementTests", dependencies: ["RxAgentManagement"]),
        .target(name: "RxCodeExtensionSDK", resources: [.process("Resources")]),
        .target(name: "CExternalDataReader"),
        .target(name: "RxCodeDesignKit", dependencies: ["RxCodeCore"]),
        .testTarget(name: "RxCodeDesignKitTests", dependencies: ["RxCodeDesignKit"]),
        .target(name: "CExtensionArchive", linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "RxCodeExtensionBuild", dependencies: ["RxCodeCore", "RxCodeExtensionDistribution", "CExtensionArchive"], resources: [.copy("../RxCodeExtensionSDK")]),
        .target(name: "RxCodeExtensionDistribution", resources: [.process("Resources")]),
        .executableTarget(name: "rxcode-extension", dependencies: ["RxCodeExtensionDistribution", "RxCodeExtensionBuild"]),
        .testTarget(name: "RxCodeExtensionBuildTests", dependencies: ["RxCodeExtensionBuild", "RxCodeExtensionDistribution"]),
        .testTarget(name: "RxCodeExtensionDistributionTests", dependencies: ["RxCodeExtensionDistribution"]),
        .target(
            name: "RxCodeCore",
            dependencies: [
                "CExternalDataReader",
                "RxCodeExtensionSDK",
                .product(name: "RxAttachmentField", package: "RxAttachmentField"),
                .product(name: "libwebp", package: "libwebp-Xcode"),
            ],
            path: "Sources/RxCodeCore",
            resources: [
                .process("Resources"),
            ]
        ),
        .target(
            name: "RxCodeChatKit",
            dependencies: [
                .product(name: "RxAttachmentField", package: "RxAttachmentField"),
                "AgentManagementUI",
                "RxAgentManagement",
                "DiffView",
                "RxCodeCore",
                "RxCodeExtensionSDK",
                .product(name: "RxAgentSDK", package: "RxAgentSDK"),
            ],
            path: "Sources/RxCodeChatKit",
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ]
        ),
        .target(
            name: "RxCodeSync",
            dependencies: ["RxCodeCore"],
            path: "Sources/RxCodeSync"
        ),
        .target(
            name: "RxCodeEditor",
            dependencies: ["RxCodeCore"],
            path: "Sources/RxCodeEditor"
        ),
        .target(
            name: "DiffView",
            dependencies: ["RxCodeCore"],
            path: "Sources/DiffView",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ]
        ),
        .testTarget(
            name: "DiffViewTests",
            dependencies: ["DiffView", "RxCodeCore"],
            path: "Tests/DiffViewTests"
        ),
        .testTarget(
            name: "RxCodeCoreTests",
            dependencies: ["RxCodeCore"],
            path: "Tests/RxCodeCoreTests"
        ),
        .testTarget(
            name: "RxCodeChatKitTests",
            dependencies: [
                "RxCodeChatKit",
                "RxCodeCore",
                .product(name: "ViewInspector", package: "ViewInspector"),
            ],
            path: "Tests/RxCodeChatKitTests"
        ),
        .testTarget(
            name: "RxCodeEditorTests",
            dependencies: ["RxCodeEditor"],
            path: "Tests/RxCodeEditorTests"
        ),
        .testTarget(
            name: "RxCodeSyncTests",
            dependencies: ["RxCodeSync"],
            path: "Tests/RxCodeSyncTests"
        ),
    ]
)
