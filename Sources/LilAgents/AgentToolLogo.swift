import AppKit
import SwiftUI

extension AgentTool {
    /// Bundled logomark resource (no extension). Nominative use to identify
    /// the CLI a session belongs to. `unknown` has no mark.
    var logoResourceName: String? {
        switch self {
        case .claude: return "LogoClaude"
        case .codex: return "LogoCodex"
        case .grok: return "LogoGrok"
        case .antigravity: return "LogoAntigravity"
        case .unknown: return nil
        }
    }

    @MainActor
    private static var logoImageCache: [AgentTool: NSImage] = [:]

    /// Template NSImage of the vendor mark, or nil to fall back to `symbol`.
    /// Cached per tool for the app lifetime so SVGs are loaded from disk at most once.
    @MainActor
    var logoImage: NSImage? {
        if let cached = AgentTool.logoImageCache[self] {
            return cached
        }
        guard let name = logoResourceName,
              let url = AgentTool.logoURL(name),
              let image = NSImage(contentsOf: url)
        else { return nil }
        image.isTemplate = true
        AgentTool.logoImageCache[self] = image
        return image
    }

    private static func logoURL(_ name: String) -> URL? {
        // Packaged app: Contents/Resources (copied by build-app.sh).
        if let url = Bundle.main.url(forResource: name, withExtension: "svg") {
            return url
        }
        // `swift test` / `swift run`: SPM's generated accessor. Do not call
        // this in Release — it looks at the .app root and fatalErrors when
        // that copy is absent (and putting the SPM bundle there fails codesign).
        #if DEBUG
        if let url = Bundle.module.url(forResource: name, withExtension: "svg") {
            return url
        }
        #endif
        return nil
    }
}

/// Vendor logomark, or the SF Symbol fallback. Always template-tinted by
/// `foregroundStyle` / the current label color.
struct AgentToolIcon: View {
    let tool: AgentTool

    var body: some View {
        if let image = tool.logoImage {
            Image(nsImage: image)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
        } else {
            Image(systemName: tool.symbol)
        }
    }
}
