import Foundation

@MainActor private var lastKnownNativeFocusedWindowId: UInt32? = nil

/// Stamped every time a window is garbage collected. Used to refuse macOS's automatic
/// cross-workspace focus jumps right after a window destruction (see updateFocusCache).
@MainActor var lastWindowDestroyedDate: Date = .distantPast
@MainActor var lastWindowDestroyedPid: pid_t? = nil

/// Any app's cross-workspace focus grab is refused briefly after a window destruction.
let crossAppDestroyFocusSuppressionTtl: TimeInterval = 0.5
/// The destroyed window's own app gets a longer refusal window: macOS's auto-activation of a
/// same-app window on another workspace can reach us late — the refresh session first does a
/// getNativeFocusedWindow AX round-trip to the activated app, which can take hundreds of ms
/// against a slow app (e.g. Chrome) — easily blowing past the short TTL.
let sameAppDestroyFocusSuppressionTtl: TimeInterval = 2.0

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?, now: Date = Date()) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        // A matched 'on-window-detected' rule with 'no-focus = true' recently fired for this
        // window. Refuse to adopt its native focus grab (adoption is what flips the visible
        // workspace via setFocus -> setActiveWorkspace) and push native focus back to the window
        // the user was working in.
        if let nativeFocused, let entry = noFocusSuppression[nativeFocused.windowId] {
            if entry.deadline <= now {
                noFocusSuppression[nativeFocused.windowId] = nil // Lazily drop expired entries
            } else {
                // Intentionally memorize the SUPPRESSED id (not the restore id), mirroring the
                // window-destroy suppression below. The async bounce lands later; the next refresh
                // then adopts the restore window through the normal path, where setFocus is a
                // no-op because the model never left it. Memorizing the restore id instead would
                // re-enter this branch (and re-issue nativeFocus) on every refresh until the
                // bounce lands - a focus war with the app.
                lastKnownNativeFocusedWindowId = nativeFocused.windowId
                (nativeFocused.app as? MacApp)?.lastNativeFocusedWindowId = nativeFocused.windowId
                // The user may have re-focused another window since detection: the live model
                // focus (never contaminated, since we refuse adoption) beats the remembered id.
                let bounceTarget: Window? = focus.windowOrNil
                    ?? entry.restoreWindowId.flatMap { Window.get(byId: $0) }
                if let bounceTarget, bounceTarget.windowId != nativeFocused.windowId {
                    _ = bounceTarget.focusWindow()
                    bounceTarget.nativeFocus()
                }
                return
            }
        }
        // macOS auto-activates same-app windows on other workspaces when the last window
        // of that app is closed on the current workspace. Don't follow it.
        if let nativeFocused,
           let nativeFocusedWs = nativeFocused.toLiveFocusOrNil()?.workspace,
           nativeFocusedWs != focus.workspace,
           isDestroyFocusSuppressionActive(pid: nativeFocused.app.pid, now: now)
        {
            lastKnownNativeFocusedWindowId = nativeFocused.windowId
            (nativeFocused.app as? MacApp)?.lastNativeFocusedWindowId = nativeFocused.windowId
            // Reassert native focus for the window the user stayed on — otherwise the keyboard
            // keeps talking to the (hidden) window on the other workspace.
            if let bounceTarget = focus.windowOrNil, bounceTarget.windowId != nativeFocused.windowId {
                bounceTarget.nativeFocus()
            }
            return
        }
        _ = nativeFocused?.focusWindow()
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    // Safe cast (was macAppUnsafe) so unit tests can drive updateFocusCache with TestWindow.
    // In production, real windows always belong to a MacApp.
    (nativeFocused?.app as? MacApp)?.lastNativeFocusedWindowId = nativeFocused?.windowId
}

@MainActor private func isDestroyFocusSuppressionActive(pid: pid_t, now: Date) -> Bool {
    let sinceDestroy = lastWindowDestroyedDate.distance(to: now)
    return sinceDestroy < crossAppDestroyFocusSuppressionTtl ||
        pid == lastWindowDestroyedPid && sinceDestroy < sameAppDestroyFocusSuppressionTtl
}

/// Fast-path counterpart of the window-destroy suppression above, called straight from the
/// NSWorkspace didActivateApplication notification. When the destroyed window's own app grabs
/// native focus (macOS's auto-activation), push native focus back to the window the user is on
/// without waiting for the (slow) refresh session.
@MainActor func fastBounceAfterWindowDestroy(activatedPid: pid_t, now: Date = Date()) {
    guard activatedPid == lastWindowDestroyedPid,
          lastWindowDestroyedDate.distance(to: now) < sameAppDestroyFocusSuppressionTtl,
          let bounceTarget = focus.windowOrNil,
          bounceTarget.app.pid != activatedPid
    else { return }
    bounceTarget.nativeFocus()
}

// MARK: - 'no-focus' suppression ([[on-window-detected]] rules with no-focus = true)

struct NoFocusSuppressionEntry {
    let restoreWindowId: UInt32?
    let pid: pid_t
    let deadline: Date
}

let noFocusSuppressionTtl: TimeInterval = 1.0
/// windowId of the detected window -> suppression entry.
/// Expired entries are dropped lazily in updateFocusCache.
@MainActor var noFocusSuppression: [UInt32: NoFocusSuppressionEntry] = [:]

/// Called from onWindowDetected when a matched rule has 'no-focus = true'.
/// For noFocusSuppressionTtl seconds, native focus grabs by `window` are refused and bounced
/// back to the remembered window (see updateFocusCache).
/// Re-arming (multiple matched rules, or AX re-registration re-firing on-window-detected for an
/// old window) is harmless: the entry is simply refreshed.
@MainActor func armNoFocusSuppression(for window: Window, now: Date = Date()) {
    let modelFocusedId = focus.windowOrNil?.windowId
    // If the detected window has already grabbed the model focus (activation raced detection),
    // the pre-steal focus lives in prevFocus. Otherwise the current focus is the restore target.
    let restoreWindowId: UInt32? = modelFocusedId == window.windowId
        ? prevFocus?.windowOrNil?.windowId
        : modelFocusedId
    noFocusSuppression[window.windowId] = NoFocusSuppressionEntry(
        restoreWindowId: restoreWindowId,
        pid: window.app.pid,
        deadline: now.addingTimeInterval(noFocusSuppressionTtl),
    )
    // The steal already happened before the rule armed. updateFocusCache won't re-fire for this
    // window (lastKnownNativeFocusedWindowId already adopted it), so undo the grab right away.
    if modelFocusedId == window.windowId, let restore = restoreWindowId.flatMap({ Window.get(byId: $0) }) {
        _ = restore.focusWindow()
        restore.nativeFocus()
    }
}

/// Arms no-focus suppression straight off the AX windowCreated notification, BEFORE the window is
/// registered in the tree. Detection rides on the heavy refresh (plus on-window-detected callbacks)
/// and can lag the window's appearance by hundreds of ms — without pre-arming, the app can steal
/// focus unopposed in that gap. Only rules decidable from the app alone pre-arm (app-id / app-name
/// matchers); window-title / workspace conditioned rules and command matchers arm at detection as
/// usual. Detection later refreshes the entry (and its TTL).
@MainActor func preArmNoFocusSuppression(windowId: UInt32, pid: pid_t, appBundleId: String?, appName: String?, now: Date = Date()) {
    if noFocusSuppression[windowId] != nil { return }
    let matches = config.onWindowDetected.contains { callback in
        guard callback.noFocus, case .legacy(let matcher) = callback.matcher else { return false }
        return matcher.matchesAppBeforeDetection(bundleId: appBundleId, appName: appName)
    }
    guard matches else { return }
    let restoreWindowId = focus.windowOrNil?.windowId
    noFocusSuppression[windowId] = NoFocusSuppressionEntry(
        restoreWindowId: restoreWindowId,
        pid: pid,
        deadline: now.addingTimeInterval(noFocusSuppressionTtl),
    )
}

extension LegacyWindowDetectedCallbackMatcher {
    /// Whether this matcher is fully decidable from the app alone (no Window in the tree yet)
    /// AND matches the given app. Window-title / workspace conditions force a "no".
    @MainActor fileprivate func matchesAppBeforeDetection(bundleId: String?, appName: String?) -> Bool {
        if windowTitleRegexSubstring != nil || workspace != nil {
            return false
        }
        if let startupMatcher = duringAeroSpaceStartup, startupMatcher != isStartup {
            return false
        }
        if let appId, appId != bundleId {
            return false
        }
        if let regex = appNameRegexSubstring, (appName ?? "").contains(caseInsensitiveRegex: regex) != true {
            return false
        }
        return true
    }
}

/// Fast-path bounce, called straight from the notification handlers (per-app AX
/// kAXFocusedWindowChangedNotification and NSWorkspace didActivateApplicationNotification)
/// WITHOUT waiting for a refresh session. The refresh path still bounces via updateFocusCache,
/// but it first does an AX round-trip to the stealing app (getNativeFocusedWindow) which can
/// take hundreds of ms on a busy app — this path reacts in the notification itself.
/// Match by windowId when the AX event carries the window, or by pid on app activation.
@MainActor func fastBounceNoFocusSuppression(windowId: UInt32?, pid: pid_t?, now: Date = Date()) {
    let suppressedWindowId: UInt32? = if let windowId, noFocusSuppression[windowId] != nil {
        windowId
    } else if let pid {
        noFocusSuppression.first { $0.value.pid == pid }?.key
    } else {
        nil
    }
    guard let suppressedWindowId, let entry = noFocusSuppression[suppressedWindowId] else { return }
    if entry.deadline <= now {
        noFocusSuppression[suppressedWindowId] = nil
        return
    }
    // Same target selection as the updateFocusCache bounce: live model focus beats the remembered
    // id — unless the model already adopted the suppressed window, then fall back to the memory.
    let modelFocus = focus.windowOrNil
    let bounceTarget: Window? = (modelFocus?.windowId != suppressedWindowId ? modelFocus : nil)
        ?? entry.restoreWindowId.flatMap { Window.get(byId: $0) }
    guard let bounceTarget, bounceTarget.windowId != suppressedWindowId else { return }
    _ = bounceTarget.focusWindow()
    bounceTarget.nativeFocus()
}

/// Test-only. Resets focusCache module state between unit tests.
@MainActor func resetFocusCacheState() {
    lastKnownNativeFocusedWindowId = nil
    noFocusSuppression = [:]
    lastWindowDestroyedDate = .distantPast
    lastWindowDestroyedPid = nil
}
