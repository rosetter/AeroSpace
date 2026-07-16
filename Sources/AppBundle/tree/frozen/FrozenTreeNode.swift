import AppKit
import Common

enum FrozenTreeNode: Sendable, Codable {
    case container(FrozenContainer)
    case window(FrozenWindow)
}

struct FrozenContainer: Sendable, Codable {
    let children: [FrozenTreeNode]
    let layout: Layout
    let orientation: Orientation
    let weight: CGFloat

    @MainActor init(_ container: TilingContainer, titles: [UInt32: String] = [:]) {
        children = container.children.map {
            switch $0.nodeCases {
                case .window(let w): .window(FrozenWindow(w, titles: titles))
                case .tilingContainer(let c): .container(FrozenContainer(c, titles: titles))
                case .workspace,
                     .floatingWindowsContainer,
                     .macosMinimizedWindowsContainer,
                     .macosHiddenAppsWindowsContainer,
                     .macosFullscreenWindowsContainer,
                     .macosPopupWindowsContainer:
                    illegalChildParentRelation(child: $0, parent: container)
            }
        }
        layout = container.layout
        orientation = container.orientation
        weight = getWeightOrNil(container) ?? 1
    }
}

struct FrozenWindow: Sendable, Codable {
    let id: UInt32
    let weight: CGFloat
    // Identity for second-chance matching when the CGWindowID is gone (CGWindowIDs are
    // WindowServer-session-scoped, so app relaunch and reboot both invalidate them).
    // title is nil in snapshots that never leave memory (e.g. the lock screen cache).
    let bundleId: String?
    let title: String?

    @MainActor init(_ window: Window, titles: [UInt32: String] = [:]) {
        id = window.windowId
        weight = getWeightOrNil(window) ?? 1
        bundleId = window.app.rawAppBundleId
        title = titles[window.windowId]
    }
}

@MainActor private func getWeightOrNil(_ node: TreeNode) -> CGFloat? {
    ((node.parent as? TilingContainer)?.orientation).map { node.getWeight($0) }
}
