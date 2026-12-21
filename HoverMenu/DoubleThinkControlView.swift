import AppKit
import SwiftUI

struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

final class DoubleThinkInterfaceModel: ObservableObject {
    @Published var isAccessibilityTrusted: Bool
    @Published var isHoverEnabled: Bool
    @Published var supportsGrouping: Bool
    @Published var isGroupCollapsed: Bool
    @Published var isAutoCollapseEnabled: Bool
    @Published var groupedItemsCount: Int
    @Published var isLaunchAtLoginEnabled: Bool

    let updateManager: UpdateManager
    var onSetHoverEnabled: ((Bool) -> Void)?
    var onSetGroupCollapsed: ((Bool) -> Void)?
    var onSetAutoCollapseEnabled: ((Bool) -> Void)?
    var onSetLaunchAtLoginEnabled: ((Bool) -> Void)?
    var onOpenAccessibilitySettings: (() -> Void)?
    var onRelaunch: (() -> Void)?
    var onQuit: (() -> Void)?

    init(
        updateManager: UpdateManager,
        isAccessibilityTrusted: Bool,
        isHoverEnabled: Bool,
        supportsGrouping: Bool,
        isGroupCollapsed: Bool,
        isAutoCollapseEnabled: Bool,
        groupedItemsCount: Int = 0,
        isLaunchAtLoginEnabled: Bool
    ) {
        self.updateManager = updateManager
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.isHoverEnabled = isHoverEnabled
        self.supportsGrouping = supportsGrouping
        self.isGroupCollapsed = isGroupCollapsed
        self.isAutoCollapseEnabled = isAutoCollapseEnabled
        self.groupedItemsCount = groupedItemsCount
        self.isLaunchAtLoginEnabled = isLaunchAtLoginEnabled
    }
}

struct DoubleThinkControlView: View {
    @ObservedObject var model: DoubleThinkInterfaceModel
    @ObservedObject var updateManager: UpdateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection

            if !model.isAccessibilityTrusted {
                accessibilityWarningCard
            }

            hoverControlCard

            if model.supportsGrouping {
                groupingCard
            }

            updatesCard

            footerSection
        }
        .padding(14)
        .frame(width: 334)
        .background(VisualEffectBlur(material: .popover, blendingMode: .behindWindow, state: .active))
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Color.white.opacity(0.22), lineWidth: 0.75)
                    )
                    .frame(width: 34, height: 34)
                Image(systemName: "brain")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("DoubleThink")
                    .font(.headline)
                Text("v\(UpdateManager.currentAppVersion().displayString) • \(channelBadgeTitle)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            statusPill
        }
    }

    private var statusPill: some View {
        let label: String
        let tint: Color
        if !model.isAccessibilityTrusted {
            label = "Needs Access"
            tint = .orange
        } else if model.isHoverEnabled {
            label = "Active"
            tint = .green
        } else {
            label = "Paused"
            tint = .secondary
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(tint.opacity(0.16))
                .overlay(Capsule().stroke(tint.opacity(0.28), lineWidth: 0.5))
        )
        .foregroundColor(tint == .secondary ? .secondary : tint)
    }

    private var accessibilityWarningCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundColor(.orange)
                    .font(.system(size: 15))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Accessibility Access Required")
                        .font(.subheadline.weight(.semibold))
                    Text("Hover opening cannot work until Accessibility is granted. After an update, toggle DoubleThink off & on in System Settings.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Button {
                    model.onOpenAccessibilitySettings?()
                } label: {
                    Label("Open Settings", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)

                Button("Relaunch") {
                    model.onRelaunch?()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 0.75)
        )
    }

    private var hoverControlCard: some View {
        sectionCard {
            Toggle(isOn: Binding(
                get: { model.isHoverEnabled },
                set: { model.onSetHoverEnabled?($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Hover to Open", systemImage: "cursorarrow.motionlines")
                        .font(.subheadline.weight(.medium))
                    Text("Automatically open menu bar items on hover")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    private var groupingCard: some View {
        sectionCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label("Menu Bar Grouping", systemImage: "square.stack.3d.up")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(groupingStatusText)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.07))
                                .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
                        )
                }

                Button {
                    model.onSetGroupCollapsed?(!model.isGroupCollapsed)
                } label: {
                    Label(
                        model.isGroupCollapsed ? "Show Grouped Items" : "Hide Grouped Items",
                        systemImage: model.isGroupCollapsed ? "eye" : "eye.slash"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Divider()
                    .opacity(0.45)

                Toggle(isOn: Binding(
                    get: { model.isAutoCollapseEnabled },
                    set: { model.onSetAutoCollapseEnabled?($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Hide Grouped Items")
                            .font(.subheadline)
                        Text("Collapse again after leaving the menu bar")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Text(groupingTipText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var updatesCard: some View {
        sectionCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label("Updates", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(updateManager.isDeveloperModeEnabled ? "Developer" : "Stable")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(updateManager.isDeveloperModeEnabled ? .purple : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill((updateManager.isDeveloperModeEnabled ? Color.purple : Color.primary).opacity(0.10))
                                .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
                        )
                }

                if updateManager.isChecking || updateManager.isInstalling {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(updateManager.isInstalling ? "Installing update & relaunching…" : "Checking GitHub releases…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else if let candidate = updateManager.availableCandidate {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            candidate.isDowngradeToStable
                            ? "Stable v\(candidate.version.displayString) ready to install"
                            : "Update v\(candidate.version.displayString) available"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)

                        Button {
                            updateManager.installAvailableCandidate(showModalDialogs: false)
                        } label: {
                            Label(
                                candidate.isDowngradeToStable ? "Switch to Stable & Relaunch" : "Install & Relaunch",
                                systemImage: "arrow.down.circle.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )
                } else if let summary = updateManager.lastCheckSummary {
                    HStack(spacing: 6) {
                        Image(systemName: updateManager.lastCheckFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundColor(updateManager.lastCheckFailed ? .orange : .green)
                            .font(.caption)
                        Text(summary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }

                Button {
                    updateManager.checkForUpdates(userInitiated: true, showModalDialogs: false)
                } label: {
                    Text(updateManager.isChecking ? "Checking…" : "Check for Updates")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(updateManager.isChecking || updateManager.isInstalling)

                Divider()
                    .opacity(0.45)

                Toggle(isOn: Binding(
                    get: { updateManager.isAutomaticUpdatesEnabled },
                    set: { updateManager.isAutomaticUpdatesEnabled = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Automatic Updates")
                            .font(.subheadline)
                        Text("Download and install new releases automatically")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle(isOn: Binding(
                    get: { updateManager.isDeveloperModeEnabled },
                    set: { newValue in
                        updateManager.isDeveloperModeEnabled = newValue
                        if newValue {
                            updateManager.checkForUpdates(userInitiated: true, showModalDialogs: false)
                        } else if UpdateManager.currentAppVersion().isPrerelease {
                            updateManager.checkForUpdates(
                                userInitiated: true,
                                allowDowngradeToStable: true,
                                showModalDialogs: false
                            )
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Developer Mode (Experiments)")
                            .font(.subheadline)
                        Text("Test pre-release builds from experimental branches")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { model.isLaunchAtLoginEnabled },
                set: { model.onSetLaunchAtLoginEnabled?($0) }
            )) {
                Text("Launch at Login")
                    .font(.caption)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Spacer()

            Button {
                model.onQuit?()
            } label: {
                Label("Quit", systemImage: "power")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(.red)
        }
        .padding(.horizontal, 2)
    }

    private var channelBadgeTitle: String {
        UpdateManager.currentAppVersion().isPrerelease ? "Experiments" : "Stable"
    }

    private var groupingStatusText: String {
        if model.isGroupCollapsed {
            return "Hidden"
        }
        if model.groupedItemsCount > 0 {
            return "\(model.groupedItemsCount) Grouped"
        }
        return "Visible"
    }

    private var groupingTipText: String {
        if !model.isGroupCollapsed && model.groupedItemsCount == 0 {
            return "Hold ⌘ and drag icons to the left of the • divider next to Brain to group them."
        }
        return "Hold ⌘ and drag icons left of the • divider to include them in the hidden group."
    }

    private func sectionCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.thinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.primary.opacity(0.11), lineWidth: 0.75)
            )
    }
}
