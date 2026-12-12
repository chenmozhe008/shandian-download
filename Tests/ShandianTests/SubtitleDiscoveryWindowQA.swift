import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Shandian

struct SubtitleDiscoveryWindowQA {
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_DISCOVERY_SNAPSHOT"] != nil))
    func rendersCandidatePanelWithoutAppServices() throws {
        let path = try #require(ProcessInfo.processInfo.environment["SHANDIAN_DISCOVERY_SNAPSHOT"])
        let release = try #require(MovieSubtitleLookup.Release("Example.Film.2025.1080p.WEB-DL.H264-X.mkv"))
        let report = MovieSubtitleLookup.DiscoveryReport(candidates: [
            .init(site: .assrt, url: URL(string: "https://assrt.net/xml/sub/101/101001.xml")!,
                  title: "Example.Film.2025.1080p.WEB-DL.H264-X", matchesReleaseName: true),
            .init(site: .assrt, url: URL(string: "https://assrt.net/xml/sub/101/101002.xml")!,
                  title: "Example.Film.2025.720p.BluRay.H264-Y", matchesReleaseName: false),
        ], status: [.assrt: .found, .subhd: .blocked])
        let panel = SubtitleDiscoverySheet(release: release, initialReport: report)
        let view = panel.background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let cg = try #require(renderer.cgImage)
        #expect(cg.width >= 1_000)
        #expect(cg.height >= 400)
        let data = try #require(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path))
    }
}
