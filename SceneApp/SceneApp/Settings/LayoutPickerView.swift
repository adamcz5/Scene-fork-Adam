import SwiftUI
import SceneCore

/// Horizontal gallery of `LayoutThumbnail`s. Tapping a thumbnail updates the
/// bound `selectedID`. An accent-colored border indicates the active selection.
///
/// If `selectedID` is not present in `layoutStore.layouts` (i.e. the referenced
/// layout was deleted from under us), a red hint row is surfaced. The
/// Workspace editor's Save is still allowed — the red hint only flags the
/// invariant violation; activation-time fallback in `WorkspaceActivator`
/// surfaces a notification before skipping the layout apply step.
struct LayoutPickerView: View {
    @Binding var selectedID: UUID
    @ObservedObject var layoutStore: LayoutStoreViewModel
    @Environment(\.createNewLayout) private var createNewLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("workspace.editor.layout").font(.headline)
            // Wrapping grid instead of a horizontal scroller: a mouse wheel
            // cannot scroll sideways, so layouts past the edge were unreachable.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 10) {
                if let createNewLayout {
                    newLayoutTile(action: createNewLayout)
                }
                ForEach(layoutStore.layouts) { layout in
                    VStack(spacing: 4) {
                        LayoutThumbnail(layout: layout, size: CGSize(width: 40, height: 26))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(
                                        Color.accentColor,
                                        lineWidth: layout.id == selectedID ? 2 : 0
                                    )
                            )
                        Text(layout.name)
                            .font(.caption2)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { selectedID = layout.id }
                }
            }
            .padding(.vertical, 2)
            if !layoutStore.layouts.contains(where: { $0.id == selectedID }) {
                Text("workspace.editor.layout.missing")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Leading "+" tile: opens Settings → Layouts with a fresh layout already
    /// being edited, so a missing layout can be made without hunting for the
    /// right tab.
    private func newLayoutTile(action: @escaping () -> Void) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 40, height: 26)
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        .foregroundStyle(.secondary)
                )
            Text("workspace.editor.layout.new").font(.caption2)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .help("layouts.new.help")
    }
}

private struct CreateNewLayoutKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Set by `SettingsRoot`: switches to the Layouts tab and starts a new
    /// layout. `nil` outside the settings window, which hides the "+" tile.
    var createNewLayout: (() -> Void)? {
        get { self[CreateNewLayoutKey.self] }
        set { self[CreateNewLayoutKey.self] = newValue }
    }
}
