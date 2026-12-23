import AppKit
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI
import SkyfallCore
import SkyfallOnboarding
import SkyfallSession

// ---------------------------------------------------------------------------
// The app: panels, state, menu bar extra, settings, pointer preview, focus
// test.
//
// Windows and behaviour (SPEC-gui.md):
// - Bar and card are non-activating NSPanels (.borderless, floating,
//   canJoinAllSpaces/fullScreenAuxiliary/stationary), transparent with a
//   SwiftUI material inside, sharingType .none so Skyfall never appears in
//   its own screen captures.
// - They never take focus: showing, updating and clicking keeps the user's
//   frontmost app frontmost. Only the typed-request field may become key,
//   and only while the user is typing (Esc closes it and returns focus).
// - Bar centred above the Dock/visible frame bottom of the target screen;
//   card centred above the bar; re-layout on screen changes. Dragging either
//   panel moves the pair; the offset from that default is remembered.
// ---------------------------------------------------------------------------

// MARK: - State

/// The single @Published the views read. The delegate folds the session's
/// event stream into it; a 1 Hz tick re-renders the elapsed timer while a
/// request is on screen.
@MainActor
final class SnapshotStore: ObservableObject {
    @Published var snapshot = SessionSnapshot()
}

// MARK: - Panels

/// The overlay panel: non-activating, borderless, floating, never captured
/// (sharingType .none). Bar, card and pointer panels share this class; the
/// request-field panel subclasses it to become key.
class OverlayPanel: NSPanel {
    init(content: NSView, frame: CGRect = .zero, allowCapture: Bool = false) {
        super.init(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        // .none so Skyfall never appears in its own screen captures. The
        // debug-only `--allow-capture` flag lifts that for the live-capture
        // design review; normal launches and release builds never set it.
        sharingType = allowCapture ? .readOnly : .none
        assert(sharingType == .none || allowCapture, "--allow-capture without the flag")
        isOpaque = false
        backgroundColor = .clear
        // The panel is as large as its content, so a shadow drawn inside it is
        // cut off into a faint rectangle: ShadowPanel draws it.
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The shadow of another panel, behind it as its child: it shows, hides and
/// moves with that panel. A panel of its own, so clicks beside the bar still
/// reach the app there.
final class ShadowPanel<Content: View>: OverlayPanel {
    let host: NSHostingView<Content>

    init(behind panel: NSPanel, allowCapture: Bool, content: Content) {
        host = NSHostingView(rootView: content)
        host.sizingOptions = []
        super.init(content: host, allowCapture: allowCapture)
        ignoresMouseEvents = true
        level = panel.level
        panel.addChildWindow(self, ordered: .below)
    }

    func surround(_ frame: NSRect) {
        setFrame(frame.insetBy(dx: -PanelShadow.margin, dy: -PanelShadow.margin), display: true)
    }
}

/// A shadow that fills a ShadowPanel.
struct PanelShadowBackdrop: View {
    var cornerRadius: CGFloat
    var body: some View { PanelShadow(cornerRadius: cornerRadius).padding(PanelShadow.margin) }
}

/// The typed-request field: the one panel allowed to become key (while the
/// user is typing).
final class RequestFieldPanel: NSPanel {
    init(content: NSView, allowCapture: Bool = false) {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating + 1
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        sharingType = allowCapture ? .readOnly : .none
        assert(sharingType == .none || allowCapture, "--allow-capture without the flag")
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        // Also while one of Skyfall's alerts is open.
        worksWhenModal = true
        contentView = content
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// An NSHostingView that accepts first mouse in non-activating panels.
/// Without this override, AppKit swallows the first click on a non-activating
/// panel and SwiftUI controls never receive it.
final class EventForwardingHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Positions the panels and keeps them positioned: the bar centred above the
/// Dock/visible frame bottom of the target screen, the card centred above the
/// bar, the pointer preview filling the target screen. A saved drag offset
/// shifts that default; both panels stay inside the visible frame.
@MainActor
final class PanelController {
    let barPanel: OverlayPanel
    let cardPanel: OverlayPanel
    let barShadow: ShadowPanel<FoldingBarShadow>
    let cardShadow: ShadowPanel<LiveCardShadow>
    let pointerPanel: OverlayPanel
    let ripplePanel: OverlayPanel
    let fieldPanel: RequestFieldPanel

    private let barHost: EventForwardingHostingView<FoldingBarView>
    /// Never shown: measures the unfolded bar, whatever the live one is doing.
    private let barSizer: NSHostingView<SkyfallBarView>
    /// The bar as last unfolded; it keeps its content while it folds.
    private var bar: SkyfallBarView
    private var barExpanded = false
    /// Folding: the panel keeps the bar's size until the orb is all that is left.
    private var foldTask: Task<Void, Never>?
    static let foldTime: Duration = .milliseconds(600)
    private let cardHost: EventForwardingHostingView<LiveCardView>
    /// Never shown: measures the card as it will be.
    private let cardSizer: NSHostingView<SkyfallCardView>
    /// The newest card, and the one on screen: that keeps its content while it closes.
    private var newestCard: SkyfallCardView
    private var card: SkyfallCardView
    private(set) var cardShown = false
    private var cardCloseTask: Task<Void, Never>?
    /// The highest card since the panel last fitted: one that shrinks still
    /// needs its old room for a moment.
    private var cardRoom: CGFloat = 0
    private var cardFitTask: Task<Void, Never>?
    /// Where the card rests. Its panel is larger.
    private(set) var cardFrame = NSRect.zero
    private let pointerHost: EventForwardingHostingView<PointerPreviewView>
    private let rippleHost: EventForwardingHostingView<RippleOverlayView>
    let rippleStore = RippleStore()

    /// Target pid (for the screen choice), updated with each snapshot.
    private var targetPid: Int32 = 0
    /// Offset from the default bar position, in screen points. Nil = default.
    private var hudOffset: NSPoint?
    /// Called after the HUD is laid out or dragged, so the typed-request
    /// field can stay attached to the bar.
    var onLayout: (() -> Void)?
    /// Local mouse monitor: a drag on the bar or card moves the pair, while
    /// clicks still reach SwiftUI controls.
    private var dragMonitor: Any?
    private var dragStart: NSPoint?
    private var dragLast: NSPoint?
    private var draggingHUD = false
    private let dragThreshold: CGFloat = 4

    private static let offsetXKey = "skyfall.hudOffsetX"
    private static let offsetYKey = "skyfall.hudOffsetY"

    init(allowCapture: Bool = false) {
        let barView = SkyfallBarView(
            snapshot: SessionSnapshot(),
            onReveal: { PanelController.revealRequested?() },
            onResume: { PanelController.resumeRequested?() },
            onUndo: { PanelController.undoRequested?() },
            onResetPosition: { PanelController.resetPositionRequested?() },
            onToggleMic: { PanelController.toggleMicRequested?() }
        )
        let cardView = SkyfallCardView(
            snapshot: SessionSnapshot(),
            confirm: { PanelController.confirmRequested?() },
            permit: { PanelController.permissionAnswered?($0) },
            answer: { PanelController.answerRequested?($0) },
            cancel: { PanelController.cancelRequested?() },
            undo: { PanelController.undoRequested?() },
            onStop: { PanelController.stopRequested?() }
        )
        bar = barView
        barSizer = NSHostingView(rootView: barView)
        barHost = EventForwardingHostingView(rootView: FoldingBarView(
            bar: barView, expanded: false,
            barSize: CGSize(width: BarMorph.orbSide, height: BarMorph.orbSide),
            orbCenter: CGPoint(x: BarMorph.orbSide / 2, y: BarMorph.orbSide / 2)
        ))
        // `relayout` sizes the panel; the view's own limits would hold it at the
        // unfolded size.
        barHost.sizingOptions = []
        card = cardView
        newestCard = cardView
        cardSizer = NSHostingView(rootView: cardView)
        let stage = CardStage(open: false, cardSize: CGSize(width: SkyfallCardView.width, height: 100), barHeight: 56)
        cardHost = EventForwardingHostingView(rootView: LiveCardView(card: cardView, stage: stage))
        cardHost.sizingOptions = []
        pointerHost = EventForwardingHostingView(rootView: PointerPreviewView(
            action: ProposedAction(kind: .click, label: nil, point: .zero, p: nil, needsConfirmation: false, stage: .rule)
        ))
        rippleHost = EventForwardingHostingView(rootView: RippleOverlayView(store: rippleStore))
        barPanel = OverlayPanel(content: barHost, allowCapture: allowCapture)
        cardPanel = OverlayPanel(content: cardHost, allowCapture: allowCapture)
        barShadow = ShadowPanel(behind: barPanel, allowCapture: allowCapture, content: FoldingBarShadow(
            expanded: false, barSize: barHost.rootView.barSize, orbCenter: barHost.rootView.orbCenter
        ))
        cardShadow = ShadowPanel(
            behind: cardPanel, allowCapture: allowCapture, content: LiveCardShadow(stage: stage)
        )
        pointerPanel = OverlayPanel(content: pointerHost, allowCapture: allowCapture)
        pointerPanel.ignoresMouseEvents = true
        ripplePanel = OverlayPanel(content: rippleHost, allowCapture: allowCapture)
        ripplePanel.ignoresMouseEvents = true
        fieldPanel = RequestFieldPanel(content: NSView(frame: .zero), allowCapture: allowCapture)
        hudOffset = Self.loadOffset()

        dragMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleHUDDrag(event)
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { self.relayout() }
        }
    }

    // The hooks the bar/card buttons and menu call into (the delegate wires
    // them to the session; static so the views' closures stay simple).
    static var stopRequested: (() -> Void)?
    static var revealRequested: (() -> Void)?
    static var confirmRequested: (() -> Void)?
    static var permissionAnswered: ((PermissionAnswer) -> Void)?
    static var answerRequested: ((Bool) -> Void)?
    static var cancelRequested: (() -> Void)?
    static var resumeRequested: (() -> Void)?
    static var undoRequested: (() -> Void)?
    static var resetPositionRequested: (() -> Void)?
    static var toggleMicRequested: (() -> Void)?

    func update(
        bar: SkyfallBarView, card: SkyfallCardView, pointer: PointerPreviewView?,
        targetPid: Int32, hasPointer: Bool
    ) {
        if bar.isExpanded {
            foldTask?.cancel()
            foldTask = nil
            self.bar = bar
            barSizer.rootView = bar
        } else if barExpanded {
            foldTask = Task { [weak self] in
                try? await Task.sleep(for: Self.foldTime)
                guard !Task.isCancelled, let self else { return }
                self.foldTask = nil
                self.relayout()
            }
        } else if foldTask == nil {
            self.bar = bar
        }
        barExpanded = bar.isExpanded
        newestCard = card
        // A request that is over leaves its card as it was, to close.
        if cardShown, card.snapshot.isActive() { self.card = card }
        if let pointer { pointerHost.rootView = pointer }
        self.targetPid = targetPid
        relayout(hasPointer: hasPointer)
    }

    /// The screen the overlay belongs to: the one with the target window, or
    /// the main screen.
    var targetScreen: NSScreen {
        if targetPid != 0, let screen = screenForWindow(of: targetPid) { return screen }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    func relayout(hasPointer: Bool? = nil) {
        let screen = targetScreen
        let frame = screen.frame
        let visible = screen.visibleFrame

        let orbSize = NSSize(width: BarMorph.orbSide, height: BarMorph.orbSide)
        let barSize = barExpanded || foldTask != nil ? barSizer.fittingSize : orbSize
        cardSizer.rootView = card
        let cardSize = cardSizer.fittingSize
        func place(_ size: NSSize, cardVisible: Bool) -> NSRect {
            let origin = NSPoint(
                x: frame.midX - size.width / 2 + (hudOffset?.x ?? 0),
                y: visible.minY + 14 + (hudOffset?.y ?? 0)
            )
            return NSRect(origin: Self.clampedBarOrigin(
                barSize: size, cardSize: cardSize, cardVisible: cardVisible,
                proposedBarOrigin: origin, visible: visible
            ), size: size)
        }
        let barFrame = place(barSize, cardVisible: cardShown)
        // Near a screen edge the orb does not rest in the middle of the bar.
        let orbFrame = place(orbSize, cardVisible: false)
        let radius = BarMorph.orbSide / 2
        let orbCenter = CGPoint(
            x: min(max(orbFrame.midX - barFrame.minX, radius), barSize.width - radius),
            y: min(max(barFrame.maxY - orbFrame.midY, radius), barSize.height - radius)
        )
        barHost.rootView = FoldingBarView(
            bar: bar, expanded: barExpanded, barSize: barSize, orbCenter: orbCenter
        )
        barShadow.host.rootView = FoldingBarShadow(
            expanded: barExpanded, barSize: barSize, orbCenter: orbCenter
        )
        barPanel.setFrame(barFrame, display: true)
        barShadow.surround(barFrame)

        // Card: centred above the bar (the arrow points down at it).
        placeCard(cardSize)
        let stage = CardStage(open: cardShown, cardSize: cardSize, barHeight: barFrame.height)
        cardHost.rootView = LiveCardView(card: card, stage: stage)
        cardShadow.host.rootView = LiveCardShadow(stage: stage)
        cardPanel.setFrame(cardPanelFrame, display: true)
        cardShadow.surround(cardPanel.frame)

        // Pointer preview: the whole target screen, click-through.
        if hasPointer ?? (pointerPanel.isVisible) {
            pointerPanel.setFrame(frame, display: true)
        }
        // Ripples share the pointer preview's screen and coordinate space.
        ripplePanel.setFrame(frame, display: true)
        onLayout?()
    }

    private func placeCard(_ size: NSSize) {
        cardFrame = NSRect(
            x: barPanel.frame.midX - size.width / 2, y: barPanel.frame.maxY + CardShape.gap,
            width: size.width, height: size.height
        )
        cardRoom = max(cardRoom, size.height)
        cardFitTask?.cancel()
        cardFitTask = nil
        guard cardRoom > size.height else { return }
        cardFitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.cardRoom = 0
            self.relayout()
        }
    }

    /// Around the card, and down behind the bar, where it comes from.
    private var cardPanelFrame: NSRect {
        NSRect(
            x: cardFrame.minX - CardShape.slack, y: barPanel.frame.minY,
            width: cardFrame.width + CardShape.slack * 2,
            height: cardFrame.minY - barPanel.frame.minY + cardRoom + CardShape.slack
        )
    }

    /// Drop a click ripple at `point` (the pointer preview's coordinate
    /// space) on the click-through overlay.
    func ripple(at point: CGPoint) {
        ripplePanel.setFrame(targetScreen.frame, display: true)
        ripplePanel.orderFrontRegardless()
        rippleStore.addRipple(at: point)
    }

    var isBarUnfolded: Bool { barExpanded && barPanel.isVisible }

    var hasCustomHUDPosition: Bool { hudOffset != nil }

    func resetHUDPosition() {
        hudOffset = nil
        UserDefaults.standard.removeObject(forKey: Self.offsetXKey)
        UserDefaults.standard.removeObject(forKey: Self.offsetYKey)
        relayout()
    }

    private func dragHUD(by delta: NSSize) {
        let visible = targetScreen.visibleFrame
        let proposed = NSPoint(
            x: barPanel.frame.origin.x + delta.width,
            y: barPanel.frame.origin.y + delta.height
        )
        let origin = Self.clampedBarOrigin(
            barSize: barPanel.frame.size, cardSize: cardFrame.size,
            cardVisible: cardShown, proposedBarOrigin: proposed, visible: visible
        )
        barPanel.setFrameOrigin(origin)
        cardFrame.origin = NSPoint(
            x: barPanel.frame.midX - cardFrame.width / 2, y: barPanel.frame.maxY + CardShape.gap
        )
        cardPanel.setFrameOrigin(cardPanelFrame.origin)
        let barSize = barPanel.frame.size
        let defaultOrigin = NSPoint(
            x: targetScreen.frame.midX - barSize.width / 2,
            y: visible.minY + 14
        )
        hudOffset = NSPoint(x: origin.x - defaultOrigin.x, y: origin.y - defaultOrigin.y)
        onLayout?()
    }

    private func persistOffset() {
        guard let hudOffset else { return }
        UserDefaults.standard.set(Double(hudOffset.x), forKey: Self.offsetXKey)
        UserDefaults.standard.set(Double(hudOffset.y), forKey: Self.offsetYKey)
    }

    /// Track a drag that starts on the bar or card. Clicks stay with SwiftUI;
    /// once the pointer moves past the threshold the pair follows the cursor
    /// and the mouse-up is swallowed so a button does not also fire.
    private func handleHUDDrag(_ event: NSEvent) -> NSEvent? {
        let onHUD = event.window === barPanel || event.window === cardPanel
        switch event.type {
        case .leftMouseDown:
            if onHUD {
                dragStart = NSEvent.mouseLocation
                dragLast = dragStart
                draggingHUD = false
            } else {
                dragStart = nil
                draggingHUD = false
            }
            return event
        case .leftMouseDragged:
            guard dragStart != nil, let last = dragLast else { return event }
            let now = NSEvent.mouseLocation
            if !draggingHUD {
                let start = dragStart ?? now
                if hypot(now.x - start.x, now.y - start.y) < dragThreshold {
                    return event
                }
                draggingHUD = true
            }
            dragHUD(by: NSSize(width: now.x - last.x, height: now.y - last.y))
            dragLast = now
            return nil
        case .leftMouseUp:
            let dragged = draggingHUD
            dragStart = nil
            dragLast = nil
            draggingHUD = false
            if dragged {
                persistOffset()
                return nil
            }
            return event
        default:
            return event
        }
    }

    private static func loadOffset() -> NSPoint? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: offsetXKey) != nil,
              defaults.object(forKey: offsetYKey) != nil else { return nil }
        return NSPoint(x: defaults.double(forKey: offsetXKey), y: defaults.double(forKey: offsetYKey))
    }

    /// Keep the bar, and the card above it, inside the visible frame.
    static func clampedBarOrigin(
        barSize: NSSize, cardSize: NSSize, cardVisible: Bool,
        proposedBarOrigin: NSPoint, visible: NSRect, margin: CGFloat = 8
    ) -> NSPoint {
        let bar = NSRect(origin: proposedBarOrigin, size: barSize)
        let card = NSRect(
            x: bar.midX - cardSize.width / 2,
            y: bar.maxY + 16,
            width: cardSize.width, height: cardSize.height
        )
        var cluster = cardVisible ? bar.union(card) : bar
        let bounds = visible.insetBy(dx: margin, dy: margin)
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        if cluster.width <= bounds.width {
            if cluster.minX < bounds.minX { dx = bounds.minX - cluster.minX }
            if cluster.maxX + dx > bounds.maxX { dx += bounds.maxX - (cluster.maxX + dx) }
        } else {
            dx = bounds.midX - cluster.midX
        }
        if cluster.height <= bounds.height {
            if cluster.minY < bounds.minY { dy = bounds.minY - cluster.minY }
            if cluster.maxY + dy > bounds.maxY { dy += bounds.maxY - (cluster.maxY + dy) }
        } else {
            dy = bounds.minY - cluster.minY
        }
        cluster.origin.x += dx
        cluster.origin.y += dy
        return NSPoint(x: proposedBarOrigin.x + dx, y: proposedBarOrigin.y + dy)
    }

    func showBar() { barPanel.orderFrontRegardless() }
    func hideBar() { barPanel.orderOut(nil) }

    /// The card comes out of the bar.
    func showCard() {
        guard !cardShown else { return }
        cardCloseTask?.cancel()
        cardCloseTask = nil
        card = newestCard
        if !cardPanel.isVisible {
            // Laid out closed first, or there is nothing to animate from.
            cardRoom = 0
            relayout()
            cardPanel.orderFrontRegardless()
            // It comes from behind the bar.
            if barPanel.isVisible { barPanel.orderFrontRegardless() }
            cardHost.layoutSubtreeIfNeeded()
            cardShadow.host.layoutSubtreeIfNeeded()
        }
        cardShown = true
        relayout()
    }

    /// And goes back into it.
    func hideCard() {
        guard cardShown else { return }
        cardShown = false
        relayout()
        cardCloseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(CardShape.closeTime + 0.1))
            guard !Task.isCancelled, let self else { return }
            self.cardCloseTask = nil
            self.cardPanel.orderOut(nil)
        }
    }
    func showPointer() { pointerPanel.orderFrontRegardless() }
    func hidePointer() { pointerPanel.orderOut(nil) }

    /// The screen whose on-screen window belongs to `pid` (CGWindowList needs
    /// no permissions for window bounds/owner).
    private func screenForWindow(of pid: Int32) -> NSScreen? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for window in info {
            guard let owner = window[kCGWindowOwnerPID as String] as? Int32, owner == pid else { continue }
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat, let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat, let h = bounds["Height"] as? CGFloat else { continue }
            let windowFrame = CGRect(x: x, y: y, width: w, height: h) // top-left origin
            for screen in NSScreen.screens {
                // Convert the window's top-left rect into the screen's
                // bottom-left frame.
                let appKitY = screen.frame.maxY - windowFrame.maxY
                if screen.frame.contains(CGRect(x: windowFrame.minX, y: appKitY, width: windowFrame.width, height: windowFrame.height)) {
                    return screen
                }
            }
        }
        return nil
    }
}

// MARK: - Request field

/// A card the person closed before its request was over: that stops the
/// request, and neither the card nor its result shows again.
struct ClosedCard {
    private var requestId: String?

    mutating func close(_ snapshot: SessionSnapshot) { requestId = snapshot.request?.id }

    func hides(_ snapshot: SessionSnapshot) -> Bool {
        requestId != nil && requestId == snapshot.request?.id
    }
}

/// Typing instead of speaking: the microphone is off and the bar offers a text
/// field where its status line was. It stays that way until Esc folds the bar
/// or the microphone goes on.
struct TypingMode {
    var isOn = false
    /// The person asked for the field while the last result was still showing.
    var asked = false
    /// The person asked for the field whatever else goes on: it also takes the
    /// place of a running request's status, and that request waits.
    var overRequest = false
    /// Handed over; the session has not reported the request yet.
    var sent = false

    /// The session refused the request, or has nothing to run it: the field
    /// comes back, also over a result that still shows.
    mutating func requestDidNotStart() {
        sent = false
        asked = true
    }

    /// The status line makes room for the field. A running request keeps it,
    /// and so does its result for a moment, unless that is a question: the
    /// typed text may be the answer.
    func takesStatusLine(_ snapshot: SessionSnapshot) -> Bool {
        guard isOn else { return false }
        guard !overRequest, snapshot.isActive() else { return true }
        return snapshot.response != nil && (asked || snapshot.proposedAction?.kind == .ask)
    }
}

/// The typed-request field: the one panel that may become key. It has no
/// surface of its own and lies over the bar's status line, so the bar seems to
/// turn into a text field.
@MainActor
final class RequestFieldController: NSObject, NSTextFieldDelegate {
    let panel: RequestFieldPanel
    let field: NSTextField
    private var previousFrontmost: NSRunningApplication?

    private(set) var isShown = false
    var isKey: Bool { isShown && panel.isKeyWindow }

    /// Return, with something typed.
    var submit: ((String) -> Void)?
    /// Esc.
    var cancel: (() -> Void)?
    /// The app in front is getting the keyboard back.
    var keyboardReturns: (() -> Void)?

    /// The field lies over the status line: an error is said in its place.
    func showError(_ message: String?) {
        guard message != shownError else { return }
        shownError = message
        field.placeholderAttributedString = NSAttributedString(
            string: message ?? Self.placeholder,
            attributes: [
                .foregroundColor: message == nil ? NSColor.placeholderTextColor : .systemRed,
                .font: NSFont.preferredFont(forTextStyle: .callout),
            ]
        )
    }

    private static let placeholder = "Type a request…"
    private var shownError: String?

    override init() {
        field = NSTextField(string: "")
        field.placeholderString = Self.placeholder
        field.font = .preferredFont(forTextStyle: .callout)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Request")
        panel = RequestFieldPanel(content: field)
        super.init()
        // Said outright, or the window server takes the clear pixels between
        // and beside the letters for holes and gives those clicks to the bar.
        panel.ignoresMouseEvents = false
        field.delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(becameKey), name: NSWindow.didBecomeKeyNotification, object: panel
        )
    }

    /// Also by a click right on the field, which does not go through `focus`.
    @objc private func becameKey() {
        previousFrontmost = NSWorkspace.shared.frontmostApplication
    }

    /// Show the field on the laid-out bar. It does not take the keyboard:
    /// after a request the person may be typing in the app by now.
    func show(over panels: PanelController, unfolding: Bool) {
        guard !isShown else { return }
        isShown = true
        place(over: panels)
        panel.alphaValue = unfolding ? 0 : 1
        panel.orderFrontRegardless()
        guard unfolding else { return }
        // Takes keys at once, and is seen when the bar has room for it.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            self?.fadeIn()
        }
    }

    private func fadeIn() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1
        }
    }

    /// A non-activating panel can become key without activating the app: the
    /// field takes key status, Finder stays frontmost.
    func focus() {
        guard isShown else { return }
        if !panel.isKeyWindow { panel.makeKey() }
        // Key status alone leaves the panel as first responder, and typing
        // would go nowhere. An editor already there keeps its caret.
        if field.currentEditor() == nil { panel.makeFirstResponder(field) }
    }

    /// Hide the field and give the keyboard back, if it still has it.
    func hide() {
        guard isShown else { return }
        let hadKeyboard = panel.isKeyWindow
        isShown = false
        panel.orderOut(nil)
        if hadKeyboard {
            previousFrontmost?.activate()
            keyboardReturns?()
        }
        previousFrontmost = nil
    }

    /// Keep the field on the bar while the HUD moves.
    func follow(_ panels: PanelController) {
        guard isShown else { return }
        place(over: panels)
    }

    private func place(over panels: PanelController) {
        let bar = panels.barPanel.frame
        let height = ceil(field.intrinsicContentSize.height)
        // A text field draws its text two points in.
        panel.setFrame(NSRect(
            x: bar.minX + BarMorph.statusX - 2, y: (bar.midY - height / 2).rounded(),
            width: BarMorph.statusWidth + 2, height: height
        ), display: true)
    }

    /// Return and Esc as commands, not key codes: an input method gets them
    /// first, to finish or drop the character it is composing.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return true }
            field.stringValue = ""
            // Before the request: its keystrokes must reach the app.
            hide()
            submit?(text)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            field.stringValue = ""
            hide()
            cancel?()
            return true
        default:
            return false
        }
    }
}

// MARK: - Focus test

/// `--focus-test`: launch with --demo, make Finder frontmost, show and update
/// the bar and card, click stop through the app's test hook; assert the
/// frontmost app never became Skyfall and both panels report
/// sharingType == .none.
/// Holds the frontmost-polling task so it can be cancelled at the end.
private final class PollingObservation {
    let task: Task<Void, Never>
    init(_ task: Task<Void, Never>) { self.task = task }
}

@MainActor
final class FocusTest {
    private let delegate: AppDelegate
    private var observations: [PollingObservation] = []
    private var failures: [String] = []

    init(delegate: AppDelegate) {
        self.delegate = delegate
    }

    func run() async {
        // Frontmost must be Finder before we start.
        let finder = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.apple.finder"
        }
        finder?.activate()
        try? await Task.sleep(nanoseconds: 800_000_000)
        checkFrontmost(phase: "before show", expect: finder?.localizedName ?? "Finder")
        delegate.resetHUDPositionForTest()

        // Poll the frontmost app for the whole run (NSWorkspace.frontmost-
        // Application is computed, not KVO-compliant).
        let polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.noteFrontmost()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        observations.append(PollingObservation(polling))

        // Show and update the panels (the demo timeline drives updates).
        delegate.testShowPanels()
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        checkFrontmost(phase: "after show + 2.5 s", expect: finder?.localizedName ?? "Finder")

        // Click stop through the test hook.
        delegate.testClickStop()
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        checkFrontmost(phase: "after stop click", expect: finder?.localizedName ?? "Finder")
        polling.cancel()

        // sharingType assertions.
        let panels = delegate.panelSharingTypes()
        for (name, sharing) in panels {
            print("  \(name): sharingType = \(sharing)")
            if sharing != .none { failures.append("\(name) sharingType is \(sharing), not .none") }
        }

        // Positioning: the bar centred above the Dock on the target screen,
        // the card centred above the bar.
        let (screen, bar, card, barVisible, cardVisible) = delegate.panelGeometry()
        let visible = screen.visibleFrame
        print("  screen: \(screen.frame) visible: \(visible)")
        print("  bar: \(bar) visible=\(barVisible)  card: \(card) visible=\(cardVisible)")
        if !barVisible { failures.append("bar panel is not visible") }
        if !cardVisible { failures.append("card panel is not visible") }
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1.5 }
        if !near(bar.midX, screen.frame.midX) {
            failures.append("bar midX \(bar.midX) is not the screen midX \(screen.frame.midX)")
        }
        if !near(bar.minY, visible.minY + 14) {
            failures.append("bar minY \(bar.minY) is not above the Dock (\(visible.minY + 14))")
        }
        if !near(card.midX, bar.midX) {
            failures.append("card midX \(card.midX) is not centred over the bar (\(bar.midX))")
        }
        if !near(card.minY, bar.maxY + 16) {
            failures.append("card minY \(card.minY) is not above the bar (\(bar.maxY + 16))")
        }

        report()
    }

    private var frontmostChanges: [String] = []

    private func noteFrontmost() {
        let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        if name == frontmostChanges.last { return }
        frontmostChanges.append(name)
        if name == "SkyfallApp" {
            failures.append("frontmost became Skyfall (\(frontmostChanges.suffix(3)))")
        }
    }

    private func checkFrontmost(phase: String, expect: String) {
        let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        print("  \(phase): frontmost = \(name)")
        if name != expect {
            failures.append("\(phase): frontmost is \(name), expected \(expect)")
        }
    }

    private func report() {
        print("focus test:")
        print("  frontmost observations: \(frontmostChanges)")
        if failures.isEmpty {
            print("  PASS")
            exit(0)
        } else {
            for failure in failures { print("  FAIL: \(failure)") }
            exit(1)
        }
    }
}

// MARK: - Spoken replies

/// Speaks the agent's answers out loud with the system voice. Opt-in via
/// Settings → Voice → "Speak replies"; the app speaks only when the setting
/// is on, and a new answer interrupts the previous one.
@MainActor
final class ReplySpeaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    /// The microphone hears the reply too: the session has to know what is
    /// being said, and nil when it is over.
    var onChange: ((String?) -> Void)?
    private var current: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        ended(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        ended(ObjectIdentifier(utterance))
    }

    private nonisolated func ended(_ id: ObjectIdentifier) {
        Task { @MainActor in
            // A newer reply may have cut this one off.
            guard let current, ObjectIdentifier(current) == id else { return }
            self.current = nil
            onChange?(nil)
        }
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        synthesizer.stopSpeaking(at: .immediate)
        let settings = VoiceSettings()
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * Float(settings.replySpeed)
        // nil, also for a voice that was removed, is the system's.
        utterance.voice = settings.replyVoice.flatMap(AVSpeechSynthesisVoice.init(identifier:))
        current = utterance
        onChange?(trimmed)
        synthesizer.speak(utterance)
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }
}

// MARK: - Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let demo: Bool
    private let azerbaijaniVoice = AzerbaijaniVoice()
    private let voiceHealth = VoiceHealth()
    private let replySpeaker = ReplySpeaker()
    private var voicePreview: Task<Void, Never>?
    private let focusTest: Bool
    private let logEvents: Bool
    /// Debug-only (live capture for the design review): leaves the panels'
    /// sharingType at its default so `screencapture` sees them, and forces
    /// Dark Mode with `--dark`.
    private let allowCapture: Bool
    private let darkAppearance: Bool
    private let lightAppearance: Bool
    /// Prints the panel frames once, for the capture region.
    private var captureFrameLogged = false
    /// `--request "text"`: submit once after launch and exit on responseDone
    /// (the headless real-session run, under memguard).
    private let requestText: String?
    private var requestSent = false
    /// `--onboarding-autopilot`: the scripted fresh-user onboarding run
    /// (debug-only; the gate ran in main.swift).
    private let autopilot: Bool

    let store = SnapshotStore()
    let panels: PanelController
    let field = RequestFieldController()
    var typing = TypingMode() {
        didSet {
            guard typing.overRequest != oldValue.overRequest else { return }
            (driver as? RealSession)?.holdForTyping(typing.overRequest)
        }
    }
    private var typeHotKey: GlobalHotKey?
    private var closedCard = ClosedCard()
    private var settings = SettingsController()
    private var history = HistoryController()
    private var liveSettings = LiveSettings()
    private let updates = UpdateController(model: .gitHub())
    private var updateMenuItem: NSMenuItem?
    private var focusTestRunner: FocusTest?
    /// Round 9: first-run onboarding (live launches only).
    private var onboarding: OnboardingController?

    // Session plumbing.
    private var session: SkyfallSession?
    private var driver: (any SessionDriver)?
    private var eventTask: Task<Void, Never>?
    private var tickTimer: Timer?
    private var subscriptions: [AnyCancellable] = []

    // Global Esc-Esc-Esc... (double tap within 600 ms) cancel monitor,
    // Esc while acting, and the global stop hotkey.
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastEsc: Date?

    init(
        demo: Bool, focusTest: Bool, logEvents: Bool = false, requestText: String? = nil,
        allowCapture: Bool = false, darkAppearance: Bool = false, lightAppearance: Bool = false,
        autopilot: Bool = false
    ) {
        self.demo = demo
        self.focusTest = focusTest
        self.logEvents = logEvents
        self.requestText = requestText
        self.allowCapture = allowCapture
        self.darkAppearance = darkAppearance
        self.lightAppearance = lightAppearance
        self.autopilot = autopilot
        self.panels = PanelController(allowCapture: allowCapture)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        PanelController.stopRequested = { [weak self] in self?.stopRequest() }
        PanelController.revealRequested = { [weak self] in self?.revealTarget() }
        PanelController.confirmRequested = { [weak self] in self?.confirmAction() }
        HardwareConfirmNSView.clicked = { [weak self] in
            (self?.driver as? RealSession)?.reportConfirmingClick($0)
        }
        PanelController.permissionAnswered = { [weak self] in self?.answerPermission($0) }
        PanelController.answerRequested = { [weak self] in self?.answerQuestion(yes: $0) }
        PanelController.cancelRequested = { [weak self] in self?.session?.cancelCurrentRequest() }
        PanelController.resumeRequested = { [weak self] in self?.resumeAction() }
        PanelController.undoRequested = { [weak self] in self?.undoAction() }
        PanelController.resetPositionRequested = { [weak self] in self?.panels.resetHUDPosition() }
        PanelController.toggleMicRequested = { [weak self] in self?.toggleMute() }
        panels.onLayout = { [weak self] in
            guard let self else { return }
            self.field.follow(self.panels)
            self.updateMenuState(snapshot: self.store.snapshot)
        }

        field.submit = { [weak self] text in self?.submitTyped(text) }
        field.cancel = { [weak self] in
            (self?.driver as? RealSession)?.typingEndedByEscape()
            self?.endTyping()
        }
        field.keyboardReturns = { [weak self] in (self?.driver as? RealSession)?.keyboardReturns() }
        settings.onThresholdChange = { [weak self] value in
            if let real = self?.driver as? RealSession { real.threshold = value }
        }
        // The keyboard stays in Settings.
        settings.onMicToggle = { [weak self] value in self?.setMicEnabled(value, focusField: false) }
        settings.onConfirmationPreferencesChange = { [weak self] confirmApps, confirmRoutine in
            guard let real = self?.driver as? RealSession else { return }
            real.confirmAppLaunches = confirmApps
            real.confirmRoutineActions = confirmRoutine
        }
        settings.policy = liveSettings.policy
        settings.onPolicyChange = { [weak self] policy in
            self?.requestPolicyChange(policy)
        }
        panels.rippleStore.look = settings.cursor
        settings.onCursorChange = { [weak self] look in
            guard let self else { return }
            self.panels.rippleStore.look = look
            self.renderPanels(snapshot: self.store.snapshot)
        }
        settings.onPointingChange = { [weak self] pointing in
            (self?.driver as? RealSession)?.pointing = pointing
        }
        settings.onAgentsChange = { [weak self] _ in self?.applyAgentSettings() }
        if !demo { applyAgentSettings() }
        settings.onCheckForUpdates = { [weak self] in self?.checkForUpdates() }
        settings.onActivationChange = { [weak self] activation in
            (self?.driver as? RealSession)?.setVoiceActivation(activation)
            // Hands-free would hear the room while a request is typed.
            if activation != .holdToTalk, self?.typing.isOn == true { self?.muteForTyping() }
        }
        settings.onTypeShortcutChange = { [weak self] _ in self?.installTypeShortcut() }
        settings.onVoiceEngineChange = { [weak self] _ in
            guard let self, !self.demo else { return }
            self.startSession(demo: false)
        }
        settings.store = store
        settings.onInputDeviceChange = { [weak self] in (self?.driver as? RealSession)?.inputDeviceChanged() }
        settings.onSpeechLanguageChange = { [weak self] in
            guard let self, self.driver is RealSession, self.settings.voiceEngine == .appleSpeechAnalyzer
            else { return }
            self.startSession(demo: false)
        }
        settings.onPreviewVoice = { [weak self] in self?.previewReplyVoice() }
        settings.onMicrophoneAllowed = { [weak self] in
            guard let self, self.settings.micEnabled else { return }
            self.session?.setMicEnabled(true)
        }
        settings.onOpenHistory = { [weak self] in self?.showActionLog() }
        // Entries may have become too old while Skyfall was not running.
        Task.detached(priority: .utility) { ActionLog.shared.expire() }

        installGlobalMonitor()
        // --focus-test is --demo plus assertions (the mock timeline).
        if demo && !focusTest {
            // Demo mode shows sample app icons in the settings view instead
            // of the scripted timeline.
            settings.demoMode = true
            settings.show()
        } else {
            startSession(demo: demo || focusTest)
        }
        installOnboarding()
        installMenuBar()
        installTypeShortcut()
        installUpdates()

        // --onboarding-autopilot: walk the onboarding steps without a user
        // and exit at the Permissions step.
        if autopilot {
            guard let onboarding else {
                FileHandle.standardError.write(Data("[autopilot] no onboarding controller\n".utf8))
                exit(1)
            }
            Task { @MainActor in await OnboardingAutopilot.run(controller: onboarding) }
        }

        // --request: submit the text once the session is up, then exit on
        // responseDone (a 4-minute watchdog keeps a hung model from hanging
        // the run).
        if let requestText, !demo {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self else { return }
                self.requestSent = true
                (self.driver as? RealSession)?.submitRequest(requestText)
            }
            Task {
                try? await Task.sleep(nanoseconds: 240_000_000_000)
                exit(1)
            }
        }

        if darkAppearance {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        if lightAppearance {
            NSApp.appearance = NSAppearance(named: .aqua)
        }

        // startSession owns the event task (fold into the store, log, exit
        // on responseDone); the sink below re-renders the panels on change.
        store.$snapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in self?.renderPanels(snapshot: snapshot) }
            .store(in: &subscriptions)

        panels.showBar()

        if focusTest {
            let runner = FocusTest(delegate: self)
            focusTestRunner = runner
            Task { await runner.run() }
        }
    }

    // MARK: Session

    /// Listen for coding agents, or stop.
    private func applyAgentSettings() {
        // From here on only reading is allowed: a task that runs ends.
        if settings.agents.access == .look { (driver as? RealSession)?.stopAgentTask() }
        settings.agentsModel.apply(settings.agents) { [weak self] call in
            guard let self, let real = self.driver as? RealSession else {
                return AgentReply("Skyfall is still starting.", isError: true)
            }
            return await real.answer(call, settings: self.settings.agents)
        }
    }

    private func startSession(demo: Bool) {
        (driver as? RealSession)?.stopAgentTask()
        eventTask?.cancel()
        let newDriver: any SessionDriver
        if demo {
            let demoSession = DemoSession()
            demoSession.looping = !focusTest // design review loops the timeline
            newDriver = demoSession
        } else {
            let real = RealSession(
                micEnabled: settings.micEnabled,
                modelsRoot: SkyfallCore.modelRoot(),
                voiceEngine: settings.voiceEngine
            )
            real.threshold = settings.threshold
            // Decide while the user is still finishing the sentence.
            real.speculativeDecide = true
            real.pointing = settings.pointing
            real.confirmAppLaunches = settings.confirmAppLaunches
            real.confirmRoutineActions = settings.confirmRoutineActions
            real.setVoiceActivation(settings.activation)
            // Click ripples: the live loop calls this off the main actor.
            real.clickFeedback = { [weak self] point in
                Task { @MainActor in
                    self?.panels.ripple(at: point)
                }
            }
            replySpeaker.onChange = { [weak real] text in
                if let text { real?.replyStarted(text) } else { real?.replyEnded() }
            }
            settings.onSpeakRepliesChange = { [weak real] in real?.speakRepliesChanged() }
            newDriver = real
        }
        let newSession = SkyfallSession(driver: newDriver)
        session = newSession
        driver = newDriver
        var initialSnapshot = SessionSnapshot()
        // The scripted demo simulates a live microphone so the waveform moves;
        // the real session starts muted until the voice engine reports in.
        if demo { initialSnapshot.micEnabled = true }
        initialSnapshot.policy = liveSettings.policy
        store.snapshot = initialSnapshot
        voiceHealth.reset()
        let checkVoice = !demo
        eventTask = Task { [weak self] in
            for await event in newSession.events {
                self?.store.snapshot.apply(event)
                // A microphone that was still starting when typing began.
                if case .state(.listening) = event, let self, self.typing.isOn, !self.settings.holdToTalk {
                    self.muteForTyping()
                }
                if case .responseDone = event, let self, self.closedCard.hides(self.store.snapshot) {
                    self.store.snapshot.dismissed = true
                }
                if case .requestStarted = event {
                    self?.typing.sent = false
                    self?.typing.asked = false
                }
                // The session may refuse "all apps" and go back to asking.
                if case .actingPolicy(let policy) = event, let self, !demo {
                    self.settings.policy = policy
                    self.settings.refresh()
                }
                if VoiceSettings().speakReplies {
                    self?.speakEvent(event)
                }
                if checkVoice, let self {
                    // Missing voice models / a silent microphone: say so on
                    // the bar, with the fix.
                    self.voiceHealth.process(
                        event, snapshot: &self.store.snapshot,
                        modelsRoot: SkyfallCore.modelRoot(),
                        engine: self.settings.voiceEngine
                    )
                }
                if self?.logEvents == true {
                    // stderr: unbuffered, so the log keeps its order even
                    // when the run exits through a pipe.
                    FileHandle.standardError.write(
                        Data("[\(Int(Date().timeIntervalSince1970))] [event] \(event)\n".utf8)
                    )
                }
                if case .responseDone(let status) = event {
                    // The onboarding Try-it step watches the first response
                    // while it is open.
                    self?.onboarding?.noteResponseDone()
                    if self?.requestSent == true {
                        print("[request] done: \(status)")
                        // A model still loaded at exit races its own teardown.
                        await (self?.driver as? RealSession)?.finishWarming()
                        exit(status == .failed ? 1 : 0)
                    }
                }
            }
        }
        Task { await newSession.start() }
    }

    /// Spoken replies: conversational proposals (answers, questions,
    /// decline reasons) are spoken as they arrive, and a completed action
    /// request gets a short spoken confirmation so enabling the setting is
    /// audible for action requests too.
    private func speakEvent(_ event: SessionEvent) {
        switch event {
        case .proposedAction(let proposed):
            switch proposed.kind {
            case .answer:
                if let text = proposed.text { replySpeaker.speak(text) }
            case .ask:
                if let question = proposed.question { replySpeaker.speak(question) }
            case .decline:
                if let reason = proposed.text { replySpeaker.speak(reason) }
            default:
                break
            }
        case .permissionRequest(let app):
            replySpeaker.speak(app.question)
        case .responseDone(let status):
            guard status == .completed, !store.snapshot.shownOnly,
                  let action = store.snapshot.proposedAction,
                  !Self.isConversational(action.kind)
            else { return }
            replySpeaker.speak("Done — \(Self.actionConfirmation(for: action))")
        default:
            break
        }
    }

    /// Say a sentence in the chosen voice. Skyfall must not take it for a
    /// request, so it does not listen meanwhile.
    private func previewReplyVoice() {
        voicePreview?.cancel()
        if settings.micEnabled { session?.setMicEnabled(false) }
        replySpeaker.speak("Hi, I'm Skyfall. This is how I sound.")
        voicePreview = Task { [weak self] in
            // It takes a moment to start, and the room a moment to be quiet.
            repeat {
                try? await Task.sleep(for: .milliseconds(400))
                if Task.isCancelled { return }
            } while self?.replySpeaker.isSpeaking == true
            guard let self, self.settings.micEnabled else { return }
            self.session?.setMicEnabled(true)
        }
    }

    private static func isConversational(_ kind: ActionKind) -> Bool {
        kind == .answer || kind == .ask || kind == .decline
    }

    /// A short spoken summary of a performed action. Never reads typed
    /// text or URLs aloud — those can be secrets.
    private static func actionConfirmation(for action: ProposedAction) -> String {
        switch action.kind {
        case .click: return "clicked \(action.label ?? "the item")"
        case .type: return "typed into the field"
        case .scroll: return "scrolled \(action.direction?.rawValue ?? "down")"
        case .key: return "pressed \(action.keys ?? "the keys")"
        case .open: return "opened \(action.app ?? action.label ?? "the app")"
        case .openURL: return "opened the link"
        case .point: return "pointed at \(action.label ?? "it")"
        case .highlight: return "highlighted the text"
        default: return "done"
        }
    }

    /// True when the text answered an open question: no request starts then.
    private func submitRequest(_ text: String) -> Bool {
        (driver as? RealSession)?.replaceRequest(text) ?? false
    }

    private func stopRequest() {
        session?.globalStop()
    }

    /// The card's close button. A finished request is put away, any other is
    /// stopped. Whoever types their requests can go on with the next one.
    func closeCard() {
        if store.snapshot.response != nil {
            store.snapshot.dismissed = true
            (driver as? RealSession)?.dismissQuestion()
        } else {
            closedCard.close(store.snapshot)
            stopRequest()
        }
        if typing.isOn {
            typeOverAnything()
        } else {
            renderPanels(snapshot: store.snapshot)
        }
    }

    private func confirmAction() {
        backToRequest()
        _ = session?.confirmPendingRequest()
    }

    private func answerPermission(_ answer: PermissionAnswer) {
        backToRequest()
        _ = session?.answerPermission(answer)
        settings.refresh()
    }

    private func answerQuestion(yes: Bool) {
        backToRequest()
        session?.answerQuestion(yes: yes)
    }

    private func resumeAction() {
        backToRequest()
        session?.resumeLiveRequest()
    }

    private func undoAction() {
        guard field.isKey else {
            _ = session?.undoLastAction()
            return
        }
        // The undo shortcut is for the app: give it the keyboard first.
        field.hide()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self else { return }
            _ = self.session?.undoLastAction()
            self.renderPanels(snapshot: self.store.snapshot)
        }
    }

    private func revealTarget() {
        guard let pid = store.snapshot.target?.pid, pid != ownPid else { return }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        // The one time Skyfall changes focus - on the user's click.
        app.activate()
    }

    private var ownPid: Int32 { ProcessInfo.processInfo.processIdentifier }

    // MARK: Panels

    private func renderPanels(snapshot: SessionSnapshot) {
        var bar = SkyfallBarView(
            snapshot: snapshot,
            onReveal: { [weak self] in self?.revealTarget() },
            onResume: { [weak self] in self?.resumeAction() },
            onUndo: { [weak self] in self?.undoAction() },
            onResetPosition: { [weak self] in self?.panels.resetHUDPosition() },
            onToggleMic: { [weak self] in self?.toggleMute() }
        )
        bar.typing = typing.takesStatusLine(snapshot)
        bar.onType = { [weak self] in self?.beginTyping() }
        let unfolding = !panels.isBarUnfolded
        var card = SkyfallCardView(
            snapshot: snapshot,
            confirm: { [weak self] in self?.confirmAction() },
            permit: { [weak self] in self?.answerPermission($0) },
            answer: { [weak self] in self?.answerQuestion(yes: $0) },
            cancel: { [weak self] in self?.session?.cancelCurrentRequest() },
            undo: { [weak self] in self?.undoAction() },
            onStop: { [weak self] in self?.stopRequest() },
            onClose: { [weak self] in self?.closeCard() }
        )
        card.typing = bar.typing
        field.showError(snapshot.statusIsError ? snapshot.statusText : nil)
        let pointer = PointerPreviewView.content(of: snapshot).map {
            PointerPreviewView(
                action: $0.action, phase: $0.phase, look: settings.cursor, requestID: snapshot.request?.id
            )
        }
        let hasPointer = pointer != nil
        panels.update(
            bar: bar, card: card, pointer: pointer,
            targetPid: snapshot.target?.pid ?? 0, hasPointer: hasPointer
        )
        if bar.isExpanded {
            panels.showBar()
        }
        if bar.typing, !typing.sent {
            field.show(over: panels, unfolding: unfolding)
        } else {
            field.hide()
        }
        if snapshot.isActive() {
            if closedCard.hides(snapshot) { panels.hideCard() } else { panels.showCard() }
            if hasPointer {
                panels.showPointer()
                // The proposal is on screen: the session records the preview
                // handoff and seals the utterance timeline (round 10).
                if let real = driver as? RealSession {
                    real.notePreviewRendered()
                }
            } else {
                panels.hidePointer()
            }
            startTick()
        } else {
            panels.hideCard()
            panels.hidePointer()
            stopTick()
        }
        // Menu state follows the snapshot.
        updateMenuState(snapshot: snapshot)

        // After the update, so the frames are the laid-out ones. stderr:
        // unbuffered, so the capture script can read them live.
        if allowCapture, !captureFrameLogged, snapshot.isActive(), !snapshot.steps.isEmpty {
            captureFrameLogged = true
            FileHandle.standardError.write(
                Data("[capture] bar=\(panels.barPanel.frame) card=\(panels.cardFrame)\n".utf8)
            )
        }
    }

    private func startTick() {
        guard tickTimer == nil else { return }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Re-render so the elapsed timer advances.
                self?.renderPanels(snapshot: self?.store.snapshot ?? SessionSnapshot())
            }
        }
    }

    private func stopTick() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    // MARK: Focus-test hooks

    func testShowPanels() {
        panels.showBar()
        panels.showCard()
        renderPanels(snapshot: store.snapshot)
    }

    func resetHUDPositionForTest() {
        panels.resetHUDPosition()
    }

    func testClickStop() {
        stopRequest()
    }

    func panelSharingTypes() -> [(String, NSWindow.SharingType)] {
        [
            ("bar", panels.barPanel.sharingType),
            ("card", panels.cardPanel.sharingType),
            ("pointer", panels.pointerPanel.sharingType),
            ("requestField", panels.fieldPanel.sharingType),
        ]
    }

    func panelGeometry() -> (screen: NSScreen, bar: CGRect, card: CGRect, barVisible: Bool, cardVisible: Bool) {
        (
            panels.targetScreen, panels.barPanel.frame, panels.cardFrame,
            panels.barPanel.isVisible, panels.cardPanel.isVisible
        )
    }

    // MARK: Global Esc double-tap

    private func installGlobalMonitor() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleHoldToTalk(event)
                // Esc. Held down it is still one press: the first may have
                // closed the text field, and the rest must not stop the request.
                guard event.type == .keyDown, event.keyCode == 53, !event.isARepeat else { return }
                self?.handleEscapeKey(modifiers: event.modifierFlags)
            }
        }
        // Local monitor for when one of Skyfall's own windows is key (settings,
        // typed-request field, history).
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                self?.handleHoldToTalk(event)
                guard event.type == .keyDown, event.keyCode == 53, !event.isARepeat else { return false }
                return self?.handleEscapeKey(modifiers: event.modifierFlags) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func handleHoldToTalk(_ event: NSEvent) {
        guard settings.holdToTalk, let real = driver as? RealSession else { return }
        let option = event.modifierFlags.contains(.option)
        if event.type == .flagsChanged, !option {
            real.setHoldToTalkPressed(false)
            return
        }
        guard event.keyCode == 49 else { return } // Space
        if event.type == .keyDown, option {
            real.setHoldToTalkPressed(true)
        } else if event.type == .keyUp {
            real.setHoldToTalkPressed(false)
        }
    }

    /// Global stop hotkey (⇧⌘Esc), Esc during a request that may act,
    /// and double-Esc when Skyfall only shows.
    @discardableResult
    private func handleEscapeKey(modifiers: NSEvent.ModifierFlags) -> Bool {
        let hotkey = modifiers.contains(.command) && modifiers.contains(.shift)
        if hotkey {
            stopRequest()
            return true
        }
        // Esc in the request field belongs to the field.
        if field.isKey { return false }
        if store.snapshot.policy != .showOnly && store.snapshot.isActive() {
            stopRequest()
            return true
        }
        let now = Date()
        if let last = lastEsc, now.timeIntervalSince(last) < 0.6 {
            lastEsc = nil
            stopRequest()
        } else {
            lastEsc = now
        }
        return false
    }

    // MARK: Menu bar extra

    private var statusItem: NSStatusItem?

    private func installMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Skyfall")
        let menu = NSMenu()
        menu.addItem(withTitle: "Show/Hide bar", action: #selector(toggleBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Reset HUD position", action: #selector(resetHUDPosition), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Mute microphone", action: #selector(toggleMute), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let policyMenu = NSMenu()
        for policy in ActingPolicy.allCases {
            let choice = policyMenu.addItem(
                withTitle: policy.title, action: #selector(choosePolicy(_:)), keyEquivalent: ""
            )
            choice.target = self
            choice.representedObject = policy.rawValue
        }
        menu.addItem(withTitle: Self.policyMenuTitle, action: nil, keyEquivalent: "").submenu = policyMenu
        menu.addItem(withTitle: "Stop", action: #selector(menuStop), keyEquivalent: "").target = self
        menu.addItem(withTitle: "History…", action: #selector(showActionLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        if !demo, !focusTest {
            menu.addItem(withTitle: "Azərbaycan dili · GPT Realtime…",
                         action: #selector(openAzerbaijaniVoice), keyEquivalent: "").target = self
        }
        // installTypeShortcut adds its shortcut.
        menu.addItem(withTitle: "Type a request…", action: #selector(openRequestField), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let settingsItem = menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        let updateItem = menu.addItem(withTitle: "", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        updateMenuItem = updateItem
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    private func updateMenuState(snapshot: SessionSnapshot) {
        guard let menu = statusItem?.menu else { return }
        if let mute = menu.item(withTitle: "Mute microphone")
            ?? menu.items.first(where: { $0.title.hasPrefix("Mute") || $0.title.hasPrefix("Unmute") }) {
            mute.title = snapshot.micEnabled ? "Mute microphone" : "Unmute microphone"
            mute.state = snapshot.micEnabled ? .off : .on
        }
        for choice in menu.item(withTitle: Self.policyMenuTitle)?.submenu?.items ?? [] {
            choice.state = choice.representedObject as? String == snapshot.policy.rawValue ? .on : .off
        }
        if let stopItem = menu.items.first(where: { $0.title == "Stop" }) {
            stopItem.isEnabled = snapshot.request != nil || snapshot.paused
        }
        if let resetItem = menu.items.first(where: { $0.title == "Reset HUD position" }) {
            resetItem.isEnabled = panels.hasCustomHUDPosition
        }
    }

    @objc private func toggleBar() {
        if panels.barPanel.isVisible {
            endTyping()
            panels.hideBar()
        } else {
            panels.showBar()
        }
    }

    @objc private func resetHUDPosition() {
        panels.resetHUDPosition()
        updateMenuState(snapshot: store.snapshot)
    }

    @objc func toggleMute() {
        setMicEnabled(!store.snapshot.micEnabled)
    }

    // MARK: Updates

    private func installUpdates() {
        let model = updates.model
        model.beforeInstall = { [weak self] in
            // Nothing may be clicked, typed or heard while the app is replaced.
            self?.session?.globalStop()
            self?.session?.setMicEnabled(false)
        }
        model.installFailed = { [weak self] in
            guard let self, self.settings.micEnabled else { return }
            self.session?.setMicEnabled(true)
        }
        model.$available
            .receive(on: DispatchQueue.main)
            .sink { [weak self] version in
                self?.updateMenuItem?.title = version.map { "Update to \($0)…" } ?? "Check for Updates…"
            }
            .store(in: &subscriptions)
        guard !demo, !focusTest, !autopilot, requestText == nil else { return }
        // A regular app has a window open: setup or Settings.
        updates.startAutomaticChecks { [weak self] in
            self?.store.snapshot.request == nil && NSApp.activationPolicy() != .regular
        }
    }

    @objc private func checkForUpdates() {
        updates.checkNow()
    }

    // MARK: Acting policy

    private static let policyMenuTitle = "When Skyfall finds an action"

    private func requestPolicyChange(_ policy: ActingPolicy) {
        let current = store.snapshot.policy
        // Turning every confirmation off is explained each time.
        guard policy != current,
              policy == .neverAsk || (policy == .always && !liveSettings.explanationSeen)
        else {
            applyPolicy(policy)
            return
        }
        settings.select(.actions)
        openSettings()
        let alert = NSAlert()
        if policy == .neverAsk {
            alert.messageText = "Turn off every confirmation?"
            alert.informativeText = """
            Skyfall will send, delete, buy and close things in any app without asking first. If it mishears you or picks the wrong button, you may not be able to undo it.

            Move the mouse or press a key to pause it. ⇧⌘Esc stops it.
            """
            // Return must not agree to this: Cancel comes first.
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Never Ask").hasDestructiveAction = true
        } else {
            alert.messageText = "Let Skyfall act in all apps?"
            alert.informativeText = """
            It will click and type without asking about each app. It still asks before sending, deleting or buying.

            Move the mouse or press a key to pause it. ⇧⌘Esc stops it.
            """
            alert.addButton(withTitle: "Allow in All Apps")
            alert.addButton(withTitle: "Cancel")
        }
        let agreed: NSApplication.ModalResponse =
            policy == .neverAsk ? .alertSecondButtonReturn : .alertFirstButtonReturn
        alert.alertStyle = .warning
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == agreed {
                self?.liveSettings.explanationSeen = true
                self?.applyPolicy(policy)
            } else {
                // The picker shows the choice that still holds.
                self?.settings.refresh()
            }
        }
        if let window = settings.sheetWindow {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    private func applyPolicy(_ policy: ActingPolicy) {
        liveSettings.policy = policy
        settings.policy = policy
        settings.refresh()
        store.snapshot.policy = policy
        // The session has the last word: its event corrects the above.
        session?.setActingPolicy(policy)
        updateMenuState(snapshot: store.snapshot)
    }

    @objc private func choosePolicy(_ sender: NSMenuItem) {
        guard let policy = (sender.representedObject as? String).flatMap(ActingPolicy.init) else { return }
        requestPolicyChange(policy)
    }

    @objc private func openAzerbaijaniVoice() {
        // Avoid running two recognizers against the same utterance.
        if store.snapshot.micEnabled { muteForTyping() }
        azerbaijaniVoice.show { [weak self] text in
            guard let self else { return }
            if TranslationTranscript.isStop(text) {
                self.stopRequest()
            } else {
                self.field.hide()
                self.submitTyped(text)
            }
        }
    }

    @objc private func menuStop() {
        azerbaijaniVoice.dismiss()
        stopRequest()
    }

    @objc private func showActionLog() {
        history.show()
    }

    /// The person's own choice, so the next start keeps it.
    private func setMicEnabled(_ enabled: Bool, focusField: Bool = true) {
        if !demo, !focusTest { VoiceSettings().voiceInput = enabled }
        guard enabled else {
            beginTyping(focus: focusField)
            // Asked for, so also when talking needs a key.
            muteForTyping()
            return
        }
        typing = TypingMode()
        settings.micEnabled = enabled
        // Reassign the entire snapshot so @Published fires. The session's
        // setMicEnabled updates its own snapshot but events don't carry
        // micEnabled, so the store would otherwise stay stale.
        var snapshot = store.snapshot
        snapshot.micEnabled = enabled
        store.snapshot = snapshot
        updateMenuState(snapshot: snapshot)
        if let session {
            session.setMicEnabled(enabled)
        } else if let real = driver as? RealSession {
            real.setMicEnabled(enabled)
        }
    }

    /// The shortcut from Settings, in every app and in the menu.
    private func installTypeShortcut() {
        guard !focusTest else { return }
        let shortcut = settings.typeShortcut
        // The old one goes first, or the new one may be refused.
        typeHotKey = nil
        typeHotKey = shortcut.hotKey { [weak self] in self?.typeOverAnything() }
        let item = statusItem?.menu?.items.first { $0.action == #selector(openRequestField) }
        item?.keyEquivalent = shortcut == .off ? "" : " "
        item?.keyEquivalentModifierMask = shortcut.menuModifiers
    }

    @objc private func openRequestField() {
        typeOverAnything()
    }

    /// ⌃Space and the menu: type now, whatever Skyfall is doing.
    private func typeOverAnything() {
        typing.overRequest = true
        typing.sent = false
        beginTyping()
    }

    /// The person goes on with the request under the field: it gets its status
    /// line, and the app the keyboard. What was typed stays in the field.
    private func backToRequest() {
        // Now, not with the next update: no step may type before that.
        if field.isKey { field.hide() }
        guard typing.overRequest else { return }
        typing.overRequest = false
        typing.asked = false
        renderPanels(snapshot: store.snapshot)
    }

    /// Turn the microphone off and the status line into a text field. With
    /// hold-to-talk nothing is heard without the key: the microphone stays on.
    private func beginTyping(focus: Bool = true) {
        // A click on the bar beside the field comes here too, again and again.
        let wasOn = typing.isOn
        typing.isOn = true
        typing.asked = typing.asked || focus
        if !wasOn, !settings.holdToTalk { muteForTyping() }
        renderPanels(snapshot: store.snapshot)
        if focus { field.focus() }
    }

    private func muteForTyping() {
        settings.micEnabled = false
        store.snapshot.micEnabled = false
        updateMenuState(snapshot: store.snapshot)
        if let real = driver as? RealSession {
            real.muteForTyping()
        } else {
            session?.setMicEnabled(false)
        }
    }

    private func submitTyped(_ text: String) {
        typing.sent = true
        typing.asked = false
        typing.overRequest = false
        if submitRequest(text) {
            typing.sent = false
            renderPanels(snapshot: store.snapshot)
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, self.typing.sent else { return }
            self.typing.requestDidNotStart()
            self.renderPanels(snapshot: self.store.snapshot)
        }
    }

    /// Esc: the bar folds. The microphone stays off.
    private func endTyping() {
        typing = TypingMode()
        renderPanels(snapshot: store.snapshot)
    }

    @objc private func openSettings() {
        settings.policy = store.snapshot.policy
        settings.threshold = (driver as? RealSession)?.threshold ?? 0.5
        let performance = (driver as? RealSession)?.performanceSummary
        settings.lastActionMs = performance?.lastMs
        settings.medianActionMs = performance?.medianMs
        settings.show()
    }

    // MARK: Onboarding

    /// First-run onboarding: shown at launch when the record says so (live
    /// launches only; demo and focus-test skip it). SKYFALL_ONBOARDING_RESET=1
    /// wipes the record first.
    private func installOnboarding() {
        guard !demo, !focusTest else { return }
        OnboardingState.resetIfNeeded()
        let state = OnboardingState()
        guard let controller = try? OnboardingController(state: state) else { return }
        onboarding = controller
        // Preview-only: the onboarding window is frontmost, so there is no
        // real app to act in, and the Try-it step promises nothing runs.
        controller.practiceSubmit = { [weak self] text in
            (self?.driver as? RealSession)?.submitRequest(text, previewOnly: true)
        }
        controller.openSettings = { [weak self] in self?.openSettings() }
        controller.modelsInstalled = { [weak self] in
            self?.refreshVoice()
            // Setup warms the model itself, in its Prepare step.
            if self?.onboarding?.isWindowVisible == false {
                (self?.driver as? RealSession)?.warmModel()
            }
        }
        // A new session: the old one keeps the removed model in memory.
        controller.modelsRemoved = { [weak self] in
            self?.stopRequest()
            self?.startSession(demo: false)
        }
        // An engine chosen in setup starts now, not at the next launch.
        state.$voiceEngine
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshVoice() }
            .store(in: &subscriptions)
        settings.models = controller
        if let step = controller.launchStep() { controller.show(startingAt: step) }
    }

    /// The session looks for its speech models once, when it starts. Setup
    /// installs them, or picks another engine, after that.
    private func refreshVoice() {
        let engine = VoiceSettings().engine
        guard VoiceHealth.missingVoiceParts(modelsRoot: SkyfallCore.modelRoot(), engine: engine).isEmpty
        else { return }
        if engine != settings.voiceEngine {
            settings.voiceEngine = engine
            settings.refresh()
            startSession(demo: false)
            return
        }
        VoiceHealth.clearMissing(&store.snapshot)
        if settings.micEnabled { session?.setMicEnabled(true) }
    }

}
