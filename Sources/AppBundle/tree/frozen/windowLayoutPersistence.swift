import AppKit
import Common
import Foundation

/// Persist the window layout (which window lives on which workspace, plus the exact tiling tree and
/// the visible/focused workspaces) to disk, and restore it on the next startup — so restarting
/// AeroSpace doesn't collapse every window onto one workspace.
///
/// Matching is by `windowId` (CGWindowID) first, which is stable across an AeroSpace-only restart as
/// long as the owning apps keep running. Windows whose id is gone (app relaunched / reboot — ids are
/// WindowServer-session-scoped) get a second chance: they are matched by bundle-id + title ladder
/// (exact -> substring -> case-insensitive) against live windows that are themselves new.
/// Gated by `config.restoreWindowsOnStartup`.

private let persistedLayoutVersion = 2

struct PersistedLayout: Codable {
    let version: Int
    let world: FrozenWorld
    let focusedWorkspace: String?

    init(world: FrozenWorld, focusedWorkspace: String?) {
        self.version = persistedLayoutVersion
        self.world = world
        self.focusedWorkspace = focusedWorkspace
    }

    var isSupportedVersion: Bool { version == persistedLayoutVersion }
}

private var windowLayoutStateUrl: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
    let suffix = isDebug ? "-debug" : ""
    return base.appending(path: "AeroSpace/window-layout\(suffix).json")
}

@MainActor private var lastSavedData: Data? = nil
@MainActor private var saveDebounceTask: Task<Void, Never>? = nil
/// Freshened before every debounced save; reused as-is by the synchronous termination flush.
@MainActor private var windowTitleCache: [UInt32: String] = [:]

@MainActor func captureFrozenWorld(titles: [UInt32: String] = [:]) -> FrozenWorld {
    let allWs = Workspace.all
    return FrozenWorld(
        workspaces: allWs.map { FrozenWorkspace($0, titles: titles) },
        monitors: monitors.map(FrozenMonitor.init),
        windowIds: allWs.flatMap { collectAllWindowIdsRecursive($0) }.toSet(),
    )
}

/// Titles come from AX, so they can only be fetched asynchronously.
@MainActor func gatherWindowTitles() async -> [UInt32: String] {
    var result: [UInt32: String] = [:]
    for window in Workspace.all.flatMap({ $0.allLeafWindowsRecursive }) {
        result[window.windowId] = try? await window.getTitle(.nonCancellable)
    }
    return result
}

/// Coalesce rapid layout changes into a single debounced write.
@MainActor func scheduleSaveWindowLayout() {
    guard config.restoreWindowsOnStartup else { return }
    saveDebounceTask?.cancel()
    saveDebounceTask = Task.startUnstructured { @MainActor in
        try? await Task.sleep(for: .seconds(1))
        if Task.isCancelled { return }
        windowTitleCache = await gatherWindowTitles()
        if Task.isCancelled { return }
        saveWindowLayoutNow()
    }
}

@MainActor func saveWindowLayoutNow() {
    guard config.restoreWindowsOnStartup else { return }
    let payload = PersistedLayout(
        world: captureFrozenWorld(titles: windowTitleCache),
        focusedWorkspace: focus.workspace.name,
    )
    guard let data = try? JSONEncoder.aeroSpaceDefault.encode(payload) else { return }
    if data == lastSavedData { return } // nothing changed since last write
    lastSavedData = data
    let url = windowLayoutStateUrl
    _ = Result { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
    try? data.write(to: url, options: .atomic)
}

/// Read the persisted layout from disk and restore it. Returns true if a layout was restored.
@MainActor @discardableResult
func restoreWindowLayoutOnStartup() async -> Bool {
    guard config.restoreWindowsOnStartup else { return false }
    guard let data = try? Data(contentsOf: windowLayoutStateUrl),
          let payload = try? JSONDecoder().decode(PersistedLayout.self, from: data),
          payload.isSupportedVersion
    else { return false }
    lastSavedData = data // don't immediately rewrite the same content
    let liveTitles = await gatherWindowTitles()
    return restoreFrozenWorld(payload.world, focusedWorkspace: payload.focusedWorkspace, liveTitles: liveTitles)
}

// MARK: - User-invoked save-layout / load-layout

/// Default file for `save-layout`/`load-layout` when --file is omitted. Distinct from
/// `windowLayoutStateUrl`, which is the automatic restart-survival state.
private var defaultUserLayoutUrl: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
    return base.appending(path: "AeroSpace/saved-layout.json")
}

/// The server process's cwd isn't the CLI client's cwd, so relative paths are resolved against $HOME.
private func resolveLayoutFileUrl(_ rawPath: String?) -> URL {
    guard let rawPath else { return defaultUserLayoutUrl }
    let expanded = NSString(string: rawPath).expandingTildeInPath
    return expanded.hasPrefix("/")
        ? URL(filePath: expanded)
        : FileManager.default.homeDirectoryForCurrentUser.appending(path: expanded)
}

extension FrozenContainer {
    fileprivate var allWindowIds: [UInt32] {
        children.flatMap { child -> [UInt32] in
            switch child {
                case .window(let w): [w.id]
                case .container(let c): c.allWindowIds
            }
        }
    }
}

extension FrozenWorkspace {
    fileprivate var allWindowIds: Set<UInt32> {
        (rootTilingNode.allWindowIds + floatingWindows.map(\.id) + macosUnconventionalWindows.map(\.id)).toSet()
    }
}

/// Backs the `save-layout` command. Returns the written path on success.
@MainActor func saveLayoutToFile(workspaceName: String?, path: String?) async -> Result<String, String> {
    let titles = await gatherWindowTitles()
    var world = captureFrozenWorld(titles: titles)
    var focused: String? = focus.workspace.name
    if let workspaceName {
        guard let ws = world.workspaces.first(where: { $0.name == workspaceName }) else {
            return .failure("Workspace '\(workspaceName)' not found")
        }
        world = FrozenWorld(workspaces: [ws], monitors: world.monitors, windowIds: ws.allWindowIds)
        focused = nil
    }
    let payload = PersistedLayout(world: world, focusedWorkspace: focused)
    let url = resolveLayoutFileUrl(path)
    do {
        let data = try JSONEncoder.aeroSpaceDefault.encode(payload)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return .success(url.path)
    } catch {
        return .failure("Failed to write layout to \(url.path): \(error.localizedDescription)")
    }
}

/// Backs the `load-layout` command. Single-workspace loads skip the visible/focused-workspace
/// epilogue so they don't yank focus around.
@MainActor func loadLayoutFromFile(workspaceName: String?, path: String?) async -> Result<Void, String> {
    let url = resolveLayoutFileUrl(path)
    guard let data = try? Data(contentsOf: url) else {
        return .failure("Can't read layout file \(url.path)")
    }
    guard let payload = try? JSONDecoder().decode(PersistedLayout.self, from: data) else {
        return .failure("Can't parse layout file \(url.path)")
    }
    guard payload.isSupportedVersion else {
        return .failure("Unsupported layout file version \(payload.version) (expected \(persistedLayoutVersion))")
    }
    var world = payload.world
    let singleWorkspace = workspaceName != nil
    if let workspaceName {
        guard let ws = world.workspaces.first(where: { $0.name == workspaceName }) else {
            return .failure("Workspace '\(workspaceName)' not found in \(url.path)")
        }
        world = FrozenWorld(workspaces: [ws], monitors: [], windowIds: ws.allWindowIds)
    }
    let liveTitles = await gatherWindowTitles()
    restoreFrozenWorld(
        world,
        focusedWorkspace: singleWorkspace ? nil : payload.focusedWorkspace,
        liveTitles: liveTitles,
        applyMonitorsAndFocus: !singleWorkspace,
    )
    return .success(())
}

/// Resolves frozen windows to live windows. CGWindowID match wins. For frozen windows whose id no
/// longer exists, fall back to bundle-id + title ladder (pfilipp/aerospace-layout-manager semantics):
/// exact title -> substring -> case-insensitive exact -> case-insensitive substring ->
/// (only if the saved title is empty) first window of the bundle.
/// Live windows whose id appears in the snapshot are reserved for their own frozen entry, and every
/// live window can be claimed at most once, so two frozen windows never resolve to the same live one.
@MainActor private struct FrozenWindowResolver {
    private let byId: [UInt32: Window]
    private let byBundle: [String: [Window]]
    private let frozenIds: Set<UInt32>
    private let liveTitles: [UInt32: String]
    private var claimed: Set<UInt32> = []

    init(frozenIds: Set<UInt32>, liveTitles: [UInt32: String]) {
        // Capture the live tree up front, before any unbinding. This is independent of where a window
        // is currently bound (so re-tiling/orphan moves don't lose it) and works both in the real app
        // and in unit tests (where windows aren't in MacWindow.allWindowsMap).
        let liveWindows = Workspace.all.flatMap { $0.allLeafWindowsRecursive }
        byId = Dictionary(liveWindows.map { ($0.windowId, $0) }, uniquingKeysWith: { first, _ in first })
        byBundle = liveWindows.filter { $0.app.rawAppBundleId != nil }.grouped { $0.app.rawAppBundleId! }
        self.frozenIds = frozenIds
        self.liveTitles = liveTitles
    }

    mutating func resolve(_ frozen: FrozenWindow) -> Window? {
        if let window = byId[frozen.id] { return claim(window) }
        // Second chance: the saved id is gone (app relaunched / reboot). Only windows that are
        // themselves new (their id isn't in the snapshot) are candidates — a window whose id IS in
        // the snapshot already has its own frozen entry.
        guard let bundleId = frozen.bundleId, let sameBundle = byBundle[bundleId] else { return nil }
        let candidates = sameBundle.filter { !claimed.contains($0.windowId) && !frozenIds.contains($0.windowId) }
        guard let first = candidates.first else { return nil }
        let savedTitle = frozen.title ?? ""
        if savedTitle.isEmpty { return claim(first) }
        let ladder: [(_ live: String, _ saved: String) -> Bool] = [
            { live, saved in live == saved },
            { live, saved in live.contains(saved) },
            { live, saved in live.lowercased() == saved.lowercased() },
            { live, saved in live.lowercased().contains(saved.lowercased()) },
        ]
        for matches in ladder {
            if let window = candidates.first(where: { matches(liveTitles[$0.windowId] ?? "", savedTitle) }) {
                return claim(window)
            }
        }
        return nil
    }

    private mutating func claim(_ window: Window) -> Window? {
        claimed.insert(window.windowId).inserted ? window : nil
    }
}

/// Restore a frozen world into the live tree. Disk-free so it can be unit tested. Modeled on
/// `restoreClosedWindowsCacheIfNeeded` but with no per-window guard and tolerant of windows that no
/// longer exist; orphaned windows (present live but absent from the snapshot) are re-tiled onto the
/// workspace they were on so they're never left unbound.
///
/// `applyMonitorsAndFocus: false` skips the visible-workspace-per-monitor and focused-workspace
/// epilogue — used by single-workspace loads, which shouldn't yank focus around.
@MainActor @discardableResult
func restoreFrozenWorld(
    _ world: FrozenWorld,
    focusedWorkspace: String?,
    liveTitles: [UInt32: String] = [:],
    applyMonitorsAndFocus: Bool = true,
) -> Bool {
    let monitorsByCorner = monitors.grouped { $0.rect.topLeftCorner }
    var resolver = FrozenWindowResolver(frozenIds: world.windowIds, liveTitles: liveTitles)

    for frozenWorkspace in world.workspaces {
        let workspace = Workspace.get(byName: frozenWorkspace.name)
        _ = monitorsByCorner[frozenWorkspace.monitor.topLeftCorner]?.singleOrNil()?.setActiveWorkspace(workspace)
        for frozen in frozenWorkspace.floatingWindows {
            resolver.resolve(frozen)?.bindAsFloatingWindow(to: workspace)
        }
        for frozen in frozenWorkspace.macosUnconventionalWindows {
            resolver.resolve(frozen)?.bindAsFloatingWindow(to: workspace)
        }
        let prevRoot = workspace.rootTilingContainer
        let potentialOrphans = prevRoot.allLeafWindowsRecursive
        prevRoot.unbindFromParent()
        restoreTreeRecursiveTolerant(frozenWorkspace.rootTilingNode, parent: workspace, index: INDEX_BIND_LAST, resolver: &resolver)
        for window in (potentialOrphans - workspace.rootTilingContainer.allLeafWindowsRecursive) {
            window.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        }
    }

    if applyMonitorsAndFocus {
        for monitor in world.monitors {
            _ = monitorsByCorner[monitor.topLeftCorner]?.singleOrNil()?
                .setActiveWorkspace(Workspace.get(byName: monitor.visibleWorkspace))
        }
        if let focusedName = focusedWorkspace {
            _ = Workspace.get(byName: focusedName).focusWorkspace()
        }
    }
    return true
}

/// Rebuild a tiling subtree from a frozen snapshot, skipping windows that no longer exist (so a single
/// closed window doesn't truncate the rest of the container).
@MainActor
private func restoreTreeRecursiveTolerant(
    _ frozen: FrozenContainer,
    parent: NonLeafTreeNodeObject,
    index: Int,
    resolver: inout FrozenWindowResolver,
) {
    let container = TilingContainer(
        parent: parent,
        adaptiveWeight: frozen.weight,
        frozen.orientation,
        frozen.layout,
        index: index,
    )
    var boundIndex = 0
    for child in frozen.children {
        switch child {
            case .window(let frozenWindow):
                guard let window = resolver.resolve(frozenWindow) else { continue } // skip missing
                window.bind(to: container, adaptiveWeight: frozenWindow.weight, index: boundIndex)
                boundIndex += 1
            case .container(let frozenChild):
                restoreTreeRecursiveTolerant(frozenChild, parent: container, index: boundIndex, resolver: &resolver)
                boundIndex += 1
        }
    }
}
