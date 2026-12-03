// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "Bivrotha",
  platforms: [.iOS(.v13), .macOS(.v10_15)],
  products: [.library(name: "Bivrotha", targets: ["Bivrotha"])],
  targets: [
    .target(name: "Bivrotha"),
    .testTarget(name: "BivrothaTests", dependencies: ["Bivrotha"]),
  ]
)
