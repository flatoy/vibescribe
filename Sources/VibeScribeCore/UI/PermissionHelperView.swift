import SwiftUI
import UniformTypeIdentifiers

enum PermissionHelperKind: Equatable {
    case inputMonitoring
    case accessibility
    case screenRecording

    var title: String {
        switch self {
        case .inputMonitoring: return "Allow Input Monitoring"
        case .accessibility: return "Allow Accessibility"
        case .screenRecording: return "Allow Screen Recording"
        }
    }

    var reason: String {
        switch self {
        case .inputMonitoring: return "So the shortcut works in every app."
        case .accessibility: return "So VibeScribe can paste and read window text."
        case .screenRecording: return "So VibeScribe can read terminals like Alacritty via on-device OCR."
        }
    }

    var needsRelaunch: Bool {
        switch self {
        case .inputMonitoring, .screenRecording: return true
        case .accessibility: return false
        }
    }

    var steps: String {
        switch self {
        case .inputMonitoring, .screenRecording:
            return "Click + in System Settings and pick VibeScribe from Applications. If an older VibeScribe entry is already listed, remove it with − first, then add it again and click Relaunch below."
        case .accessibility:
            return "Click + in System Settings and pick VibeScribe from Applications, or switch it on if already listed. This card closes once allowed."
        }
    }
}

/// The floating helper card beside System Settings with clear steps, Show in Finder, and Relaunch.
struct PermissionHelperView: View {
    var kind: PermissionHelperKind
    var appURL: URL
    var onDragStateChanged: ((Bool) -> Void)?
    var onRelaunch: () -> Void
    var onClose: () -> Void

    static let size = CGSize(width: 340, height: 214)

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    .resizable()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.title).font(.system(size: 13, weight: .semibold))
                    Text(kind.reason).font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.secondary)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }

            Text(kind.steps)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.text.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([appURL])
                }
                .buttonStyle(.spectrum)

                if kind.needsRelaunch {
                    Button("Relaunch VibeScribe", action: onRelaunch)
                        .buttonStyle(.spectrum(.primary))
                }
                Spacer(minLength: 0)
            }

            Text("Location: \(appURL.path)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Theme.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Theme.glassBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.glassBorder))
        .foregroundStyle(Theme.text)
        .environment(\.colorScheme, .dark)
    }
}
