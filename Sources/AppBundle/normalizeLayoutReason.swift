// Stores the tiling position of a demoted background tab so the
// newly-active tab from the same app can take the exact same slot.
@MainActor
private var demotedTabSlots: [Int32: BindingData] = [:]

/// Saved binding data for windows on inactive macOS Spaces.
/// These windows are moved to the popup container during GC to
/// avoid disrupting the visible tiling layout, then restored
/// when the user switches back to that Space.
@MainActor
var suspendedWindowSlots: [UInt32: BindingData] = [:]

@MainActor
func normalizeLayoutReason() async throws {
    for workspace in Workspace.all {
        let windows: [Window] = workspace.allLeafWindowsRecursive
        try await _normalizeLayoutReason(workspace: workspace, windows: windows)
    }
    try await _normalizeLayoutReason(workspace: focus.workspace, windows: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self))
    try await validateStillPopups()
    demotedTabSlots = [:]
}

extension BindingData {
    /// A saved slot can go stale before it's consumed: the tree can be rebuilt in the meantime
    /// (e.g. restore/load-layout replaces every tiling container), detaching the container the
    /// slot points to, or shrinking its child list. Binding into a detached container silently
    /// loses the window, and inserting past the end of the child list crashes.
    @MainActor fileprivate var isStillValid: Bool {
        parent.nodeWorkspace != nil && (index == INDEX_BIND_LAST || index <= parent.children.count)
    }
}

@MainActor
private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        // Background tabs in native macOS tab groups are stored in
        // the popup container. Only promote them back to real
        // windows when they become visible on-screen (i.e. the
        // user switched to that tab).
        if !isWindowOnScreen(popup.windowId) { continue }
        let windowLevel = getWindowLevel(for: popup.windowId)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) {
            let suspendedSlot = suspendedWindowSlots.removeValue(forKey: popup.windowId)
            if let slot = suspendedSlot, slot.parent.kind != .macosPopupWindowsContainer, slot.isStillValid {
                // Restore window to its original tiling position
                // after returning from an inactive macOS Space.
                popup.unbindFromParent()
                popup.bind(to: slot.parent, adaptiveWeight: slot.adaptiveWeight, index: slot.index)
            } else if let slot = demotedTabSlots.removeValue(forKey: popup.macApp.pid), slot.isStillValid {
                popup.unbindFromParent()
                popup.bind(to: slot.parent, adaptiveWeight: slot.adaptiveWeight, index: slot.index)
            } else {
                try await popup.relayoutWindow(on: focus.workspace, .cancellable)
            }
            await tryOnWindowDetected(popup)
        }
    }
}

@MainActor
private func _normalizeLayoutReason(workspace: Workspace, windows: [Window]) async throws {
    for window in windows {
        let macWindow = window as! MacWindow
        let isMacosFullscreen = try await window.isMacosFullscreen(.cancellable)
        let isMacosMinimized = try await (!isMacosFullscreen).andAsync { @MainActor @Sendable in try await window.isMacosMinimized(.cancellable) }
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && window.macAppUnsafe.nsApp.isHidden
        // A window that is not on-screen, not minimized, not
        // fullscreen, and whose app is not hidden is a background
        // tab in a native macOS tab group. (Inactive-Space windows
        // are already suspended to the popup container by the GC
        // loop in refresh() before this runs.)
        let isBackgroundTab = !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp &&
            !isWindowOnScreen(macWindow.windowId)
        switch window.layoutReason {
            case .standard:
                guard let parent = window.parent else { continue }
                switch true {
                    case isMacosFullscreen:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case isMacosMinimized:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case isMacosWindowOfHiddenApp:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case isBackgroundTab:
                        // Save tiling position so the newly-active tab
                        // from the same app can take this exact slot.
                        let bindingData = window.unbindFromParent()
                        demotedTabSlots[macWindow.macApp.pid] = bindingData
                        window.bind(to: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
                    default: break
                }
            case .macos(let prevParentKind):
                if !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp {
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
                }
        }
    }
}

@MainActor
func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: NonLeafTreeNodeKind,
    workspace: Workspace,
    _ cm: CancellationMode,
) async throws {
    window.layoutReason = .standard
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .workspace:
            break // Not possible
        case .tilingContainer:
            try await window.relayoutWindow(on: workspace, cm, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            try await window.relayoutWindow(on: workspace, cm)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            try await window.relayoutWindow(on: workspace, cm)
    }
}
