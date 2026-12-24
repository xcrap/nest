import SwiftUI
import ImageIO

/// Only inspect small local images. Disabled sites never need to be started for an icon.
private enum LocalWebsiteIcon {
    static func thumbnail(in directory: String) -> CGImage? {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCacheImmediately: true
        ]
        for file in ["favicon.ico", "favicon.png", "apple-touch-icon.png", "favicon-32x32.png"] {
            let url = root.appendingPathComponent(file)
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 2_097_152,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { continue }
            return image
        }
        return nil
    }
}

struct WorkspaceIdentity: View {
    let name: String
    var subtitle: String?
    var path: String?
    var iconName: String?
    var documentRoot: String?
    var pinned = false
    var togglePin: (() -> Void)?
    @State private var hovered = false
    @Environment(\.backgroundProminence) private var prominence
    @FocusState private var pinFocused: Bool

    var body: some View {
        HStack(spacing: 12) {
            WorkspaceMark(name: iconName ?? name, documentRoot: documentRoot)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        .help(path.map { "\(name)\n\($0)" } ?? name)
                    if let togglePin {
                        Button(action: togglePin) {
                            Image(systemName: pinned ? "pin.fill" : "pin")
                                .font(.system(size: 12))
                                .frame(width: 18, height: 20)
                                .contentShape(.rect)
                        }
                        .accessibilityLabel(pinned ? "Unpin \(name)" : "Pin \(name)")
                        .buttonStyle(.plain)
                        .foregroundStyle(pinned && prominence != .increased ? AnyShapeStyle(Color.workspaceAccent) : AnyShapeStyle(.workspaceRowSecondary))
                        .focused($pinFocused)
                        .opacity(pinned || hovered || pinFocused ? 1 : 0)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12)).foregroundStyle(.workspaceRowSecondary)
                        .lineLimit(1).truncationMode(.middle).help(path ?? subtitle)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onHover { hovered = $0 }
    }
}

struct WorkspaceFolder: View {
    let path: String

    static func label(for path: String) -> String {
        let abbreviated = (path as NSString).abbreviatingWithTildeInPath
        let parts = abbreviated.split(separator: "/")
        if parts.count <= (abbreviated.hasPrefix("~/") ? 3 : 2) { return abbreviated }
        return "…/" + parts.suffix(2).joined(separator: "/")
    }

    var body: some View {
        Text(Self.label(for: path))
            .font(.system(size: 13))
            .foregroundStyle(.workspaceRowSecondary)
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(path).accessibilityLabel(path)
    }
}

struct WorkspaceMark: View {
    let name: String
    var documentRoot: String?
    @State private var thumbnail: CGImage?

    // Keep an identity's fallback color consistent across sections and relaunches.
    private static let palette: [Color] = [.blue, .purple, .teal, .orange, .indigo, .cyan, .pink, .mint]
    private var color: Color {
        let hash = name.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        return Self.palette[hash & (Self.palette.count - 1)]
    }

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2).resizable().scaledToFit()
            } else {
                color.overlay { LinearGradient(colors: [.white.opacity(0.08), .black.opacity(0.23)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing) }
                    .overlay {
                        Text(name.prefix(1).uppercased())
                            .font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    }
            }
        }
        .frame(width: 26, height: 26)
        .clipShape(.rect(cornerRadius: 7))
        .accessibilityHidden(true)
        .task(id: documentRoot) {
            thumbnail = nil
            guard let documentRoot, documentRoot.hasPrefix("/") else { return }
            let image = await BlockingWork.run { LocalWebsiteIcon.thumbnail(in: documentRoot) }
            if !Task.isCancelled { thumbnail = image }
        }
    }
}

struct WorkspaceLink: View {
    let domain: String
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(domain).lineLimit(1).truncationMode(.middle)
                Image(systemName: "arrow.up.right").font(.system(size: 11)).foregroundStyle(.workspaceRowSecondary)
            }
            .font(.system(size: 13))
            .foregroundStyle(hovered && prominence != .increased ? Color.workspaceAccent : .primary)
            .padding(.vertical, 3)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Open https://\(domain)")
        .accessibilityLabel("Open \(domain) in browser")
    }
}
