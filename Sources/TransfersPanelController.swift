import AppKit
import SwiftUI

/// Hosts `TransfersView` in a floating utility panel: the one view onto the
/// `TransferMonitor`. ROUGH PROTOTYPE (2026-09-25) — built to see live data
/// and judge the floating-panel idea; the visual design is not settled.
///
/// Panel behavior (decided 2026-09-25 — the reasoning is in the notes'
/// "Transfers" section):
/// - User-summoned only (the menu's Transfers…). The app never shows it:
///   transfers are started by OTHER machines, so an automatic window would
///   be an interruption nobody asked for.
/// - Non-activating and floating: it sits above other apps' windows for
///   glancing while working elsewhere, and clicking it doesn't pull focus
///   from them.
/// - `hidesOnDeactivate = false`: an agent app is almost never the active
///   app, so the utility-panel default would keep hiding it.
/// - Joins every Space and floats over full-screen apps.
/// - Frame persisted; the first open centers.
///
/// Visibility is the monitor's `wanted` input: open streams, closed costs
/// no daemon traffic at all.
final class TransfersPanelController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let monitor: TransferMonitor

    /// Fired with `true` on show, `false` when the panel closes.
    var onVisibilityChange: ((Bool) -> Void)?

    private static let frameName = "TransfersPanel"
    private static let defaultContentSize = NSSize(width: 380, height: 260)

    init(monitor: TransferMonitor) {
        self.monitor = monitor
    }

    func show() {
        if panel == nil {
            let newPanel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
                                   styleMask: [.titled, .closable, .resizable,
                                               .utilityWindow, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
            newPanel.title = "Transfers"
            newPanel.contentViewController =
                NSHostingController(rootView: TransfersView(monitor: monitor))
            newPanel.isFloatingPanel = true
            newPanel.hidesOnDeactivate = false
            newPanel.becomesKeyOnlyIfNeeded = true
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            newPanel.isReleasedWhenClosed = false
            newPanel.setContentSize(Self.defaultContentSize)
            if !newPanel.setFrameUsingName(Self.frameName) {
                newPanel.center()
            }
            newPanel.setFrameAutosaveName(Self.frameName)
            newPanel.delegate = self
            panel = newPanel
        }
        // Front without activating the app — the panel's whole point.
        panel?.orderFrontRegardless()
        onVisibilityChange?(true)
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChange?(false)
    }
}
