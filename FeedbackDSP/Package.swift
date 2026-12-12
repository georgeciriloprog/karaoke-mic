// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FeedbackDSP",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "FeedbackDSP", targets: ["FeedbackDSP"])],
    targets: [
        .target(name: "FeedbackDSP"),
        .testTarget(name: "FeedbackDSPTests", dependencies: ["FeedbackDSP"]),
    ]
)
