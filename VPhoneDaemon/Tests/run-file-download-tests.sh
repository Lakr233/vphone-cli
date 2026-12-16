#!/bin/zsh
set -euo pipefail

# Use the bundle build's SwiftNIO checkout and its sibling dependencies.
daemon="${0:a:h:h}"
export NIO_CHECKOUT="${NIO_CHECKOUT:-${daemon:h}/.build/XcodeBundle/SourcePackages/checkouts/swift-nio}"
[[ -f "$NIO_CHECKOUT/Package.swift" ]] || { print -u2 'Resolve the workspace packages first or set NIO_CHECKOUT'; exit 1; }
export SWIFTCI_USE_LOCAL_DEPS=1

temporary="$(mktemp -d "${TMPDIR:-/tmp}/vphone-download-tests.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
mkdir "$temporary/Tests"
cp "$daemon/Daemon/GuestFileTransfer.swift" "$daemon/Tests/FileDownloadTests.swift" "$temporary/Tests/"
cat > "$temporary/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FileDownloadTests",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: Context.environment["NIO_CHECKOUT"]!)],
    targets: [
        .testTarget(
            name: "FileDownloadTests",
            dependencies: ["NIOCore", "NIOEmbedded", "NIOHTTP1", "NIOPosix"].map {
                .product(name: $0, package: "swift-nio")
            },
            path: "Tests"
        ),
    ]
)
SWIFT
xcrun --sdk macosx swift test --package-path "$temporary" "$@"
