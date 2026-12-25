import AppKit
import SwiftUI

// MARK: - Colours

enum HistoryInboxColors {
    static let separator = AppTheme.Border.subtle
    static let hover = AppTheme.Surface.subtle
    static let selection = AppTheme.Surface.card
    static let checkboxFill = AppTheme.Surface.control
}

// MARK: - Day Heading

struct HistoryDayHeading: View {
    let section: HistoryDaySection

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(section.title)
                .font(.headline)
                .foregroundStyle(AppTheme.Text.primary)
            Spacer(minLength: 8)
            Text(summary)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(AppTheme.Text.muted)
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var summary: AttributedString {
        var text = AttributedString(localized: "^[\(section.items.count) recording](inflect: true)")
        let duration = section.totalDuration
        if duration >= 1 {
            text += AttributedString(" · " + HistoryFormat.totalDuration(duration))
        }
        return text
    }
}

// MARK: - Day Group

/// A short run of rows in one card. Scrolling lists use `historyCardSlice` on each row instead.
struct HistoryDayGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .appGroupedCard()
    }
}

/// One row's part of a day's card, so each row can be its own item in a lazy list.
private struct HistoryCardSlice: ViewModifier {
    let isFirst: Bool
    let isLast: Bool

    private let radius = AppTheme.Radius.xlarge

    func body(content: Content) -> some View {
        content
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: isFirst ? radius : 0,
                    bottomLeadingRadius: isLast ? radius : 0,
                    bottomTrailingRadius: isLast ? radius : 0,
                    topTrailingRadius: isFirst ? radius : 0,
                    style: .continuous
                )
            )
            .background {
                // The whole card runs past the row's open edges and is cut to the row, so slices meet without seams.
                AppGroupedCardBackground(cornerRadius: radius)
                    .padding(.top, isFirst ? 0 : -radius * 2)
                    .padding(.bottom, isLast ? 0 : -radius * 2)
                    .mask {
                        Rectangle()
                            .padding(.horizontal, -6)
                            .padding(.top, isFirst ? -6 : 0)
                            .padding(.bottom, isLast ? -6 : 0)
                    }
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func historyCardSlice(isFirst: Bool, isLast: Bool) -> some View {
        modifier(HistoryCardSlice(isFirst: isFirst, isLast: isLast))
    }
}

// MARK: - Row

/// One recording row for History, Quick History and the Dashboard; optional callbacks add actions.
struct HistoryTranscriptRow: View {
    let transcription: Transcription
    var showsSeparator = false
    var isSelected = false
    var isSelecting = false
    var isHighlighted = false
    var onToggleCheck: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onPaste: (() -> Void)? = nil
    /// A single click. History and the Dashboard open the recording; Quick History highlights it.
    let onTap: () -> Void
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isRowHovered = false
    @State private var isCopyHovered = false
    @State private var isCopyPressed = false
    @State private var didCopy = false

    private var isHovered: Bool { isRowHovered || isCopyHovered || isCopyPressed }

    private var state: HistoryEntryState { transcription.historyEntryState }
    private var failed: Bool { state == .failed || state == .canceled }

    private var lines: (title: String, preview: String) {
        if failed {
            let title = state == .failed ? String(localized: "Couldn’t transcribe") : String(localized: "Canceled")
            let preview = transcription.availableHistoryAudioURL != nil
                ? String(localized: "The audio was kept, so you can try again.")
                : ""
            return (title, preview)
        }
        let rowLines = transcription.historyRowLines
        return (rowLines.original, rowLines.enhanced)
    }

    var body: some View {
        let lines = self.lines

        HStack(alignment: .top, spacing: 12) {
            icon

            VStack(alignment: .leading, spacing: 3) {
                Text(lines.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(failed ? state.tint : AppTheme.Text.primary)
                    .lineLimit(1)
                if !lines.preview.isEmpty {
                    Text(lines.preview)
                        .font(.callout)
                        .foregroundStyle(AppTheme.Text.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            let showsCopy = isHovered || didCopy

            ZStack(alignment: .trailing) {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(transcription.timestamp, format: .dateTime.hour().minute())
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.Text.secondary)

                    Text(transcription.duration > 0 ? HistoryFormat.clock(transcription.duration) : " ")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.Text.muted)
                        .frame(height: 22)
                }
                .frame(minWidth: 40, alignment: .trailing)
                .opacity(showsCopy ? 0 : 1)
                .offset(x: showsCopy ? -4 : 0)
                .allowsHitTesting(false)

                if showsCopy {
                    copyPillVisual
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .trailing)))

                    CopyNativeButton(
                        isEnabled: isEnabled,
                        toolTip: String(localized: "Copy transcription"),
                        accessibilityLabel: didCopy
                            ? String(localized: "Copied")
                            : String(localized: "Copy transcription"),
                        onHover: { isCopyHovered = $0 },
                        onPressChange: { isCopyPressed = $0 },
                        onClick: copy
                    )
                    .frame(width: 28, height: 28)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(rowFill)
        .background(
            RowHoverTracker(isEnabled: isEnabled) { hovering in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    isRowHovered = hovering
                }
            }
        )
        .overlay(alignment: .top) {
            if showsSeparator && !isHovered && !isSelected && !isHighlighted {
                Rectangle()
                    .fill(HistoryInboxColors.separator)
                    .frame(height: 1)
                    .padding(.leading, 58)
                    .padding(.trailing, 14)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded { onPaste?() },
            including: onPaste == nil ? .none : .all
        )
        .contextMenu {
            Button("Open Details", action: onOpen)
            if let onPaste {
                Button("Paste", action: onPaste)
            }
            Button("Copy", action: copy)
            if let onToggleCheck {
                Button(isSelected ? "Deselect" : "Select", action: onToggleCheck)
            }
            if let audioURL = transcription.availableHistoryAudioURL {
                Button("Show in Finder") {
                    HistoryDetailActions.revealInFinder(audioURL)
                }
            }
            if let onDelete {
                Divider()
                Button("Delete…", role: .destructive, action: onDelete)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(lines.title)
        .accessibilityAddTraits(isSelected || isHighlighted ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onTap)
        .accessibilityAction(named: "Open details", onOpen)
        .accessibilityAction(named: isSelected ? "Deselect" : "Select") { onToggleCheck?() }
    }

    private var rowFill: Color {
        if isSelected || isHighlighted { return HistoryInboxColors.selection }
        return isHovered ? HistoryInboxColors.hover : .clear
    }

    @ViewBuilder
    private var icon: some View {
        if let onToggleCheck {
            Button(action: onToggleCheck) {
                iconContent
            }
            .buttonStyle(.plain)
            .help(isSelected ? "Deselect" : "Select")
            .accessibilityLabel(isSelected ? "Deselect" : "Select")
        } else {
            iconContent
                .accessibilityHidden(true)
        }
    }

    private var iconContent: some View {
        ZStack {
            // The checkbox is smaller than the icon spot, centred in it, so rows don't shift.
            if isSelected {
                Circle()
                    .fill(AppTheme.Accent.primary)
                    .frame(width: 20, height: 20)
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AppTheme.Text.onAccent)
            } else if isSelecting {
                Circle()
                    .fill(HistoryInboxColors.checkboxFill)
                    .frame(width: 20, height: 20)
                Circle()
                    .strokeBorder(AppTheme.Border.control, lineWidth: 1.5)
                    .frame(width: 20, height: 20)
            } else if failed {
                Circle()
                    .fill(state.tint.opacity(0.14))
                Image(systemName: "exclamationmark")
                    .font(.body.weight(.heavy))
                    .foregroundStyle(state.tint)
            } else {
                AppCardBackground(isSelected: false, cornerRadius: AppTheme.Radius.large)
                modeGlyph
            }
        }
        .frame(width: 32, height: 32)
        .contentShape(Circle())
    }

    @ViewBuilder
    private var modeGlyph: some View {
        if let icon = transcription.recordedHistoryModeIcon {
            ModeIconView(icon: icon, size: icon.kind == .emoji ? 17 : 13)
        } else {
            Image(systemName: "waveform")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
        }
    }

    private var copyPillVisual: some View {
        ZStack {
            Image(systemName: "doc.on.doc")
                .font(.caption.weight(.semibold))
                .scaleEffect(didCopy ? 0.5 : 1)
                .opacity(didCopy ? 0 : 1)
            Image(systemName: "checkmark")
                .font(.caption.weight(.bold))
                .scaleEffect(didCopy ? 1 : 0.5)
                .opacity(didCopy ? 1 : 0)
        }
        .foregroundStyle(didCopy ? AppTheme.Status.positive : AppTheme.Text.secondary)
        .frame(width: 28, height: 28)
        .modifier(CopyPillGlassBackground(isHovered: isCopyHovered))
        .scaleEffect(isCopyPressed ? 0.92 : 1)
        .opacity(isCopyPressed ? 0.85 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isCopyPressed)
    }

    private func copy() {
        ClipboardManager.copyToClipboard(transcription.preferredHistoryText)
        CopyFeedback.flash(
            $didCopy,
            showing: reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82),
            hiding: reduceMotion ? nil : .easeInOut(duration: 0.25)
        )
    }
}

/// Native AppKit click target for the row copy button so clicks are handled directly via
/// AppKit hit-testing without competing with SwiftUI row tap / scroll / glass gestures.
private struct CopyNativeButton: NSViewRepresentable {
    let isEnabled: Bool
    let toolTip: String
    let accessibilityLabel: String
    let onHover: (Bool) -> Void
    let onPressChange: (Bool) -> Void
    let onClick: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onClick: onClick)
    }

    func makeNSView(context: Context) -> NativeButton {
        let button = NativeButton()
        button.isBordered = false
        button.title = ""
        button.bezelStyle = .regularSquare
        button.setButtonType(.momentaryChange)
        button.isTransparent = true
        button.focusRingType = .none
        button.target = context.coordinator
        button.action = #selector(Coordinator.handleClick)
        apply(to: button, coordinator: context.coordinator)
        return button
    }

    func updateNSView(_ button: NativeButton, context: Context) {
        apply(to: button, coordinator: context.coordinator)
    }

    private func apply(to button: NativeButton, coordinator: Coordinator) {
        coordinator.onClick = onClick
        button.isEnabled = isEnabled
        button.toolTip = toolTip
        button.setAccessibilityLabel(accessibilityLabel)
        button.onHover = onHover
        button.onPressChange = onPressChange
        button.onClick = onClick
    }

    final class Coordinator: NSObject {
        var onClick: () -> Void

        init(onClick: @escaping () -> Void) {
            self.onClick = onClick
        }

        @objc func handleClick() {
            onClick()
        }
    }

    final class NativeButton: NSButton {
        var onHover: ((Bool) -> Void)?
        var onPressChange: ((Bool) -> Void)?
        var onClick: (() -> Void)?

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingAreas.isEmpty else { return }
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                    owner: self
                )
            )
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                DispatchQueue.main.async { [weak self] in
                    self?.onHover?(false)
                    self?.onPressChange?(false)
                }
            }
        }

        override func mouseEntered(with event: NSEvent) {
            onHover?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHover?(false)
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let window else { return }
            onPressChange?(true)
            var isInside = true
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                let pt = convert(next.locationInWindow, from: nil)
                isInside = bounds.contains(pt)
                onPressChange?(isInside)
                if next.type == .leftMouseUp {
                    break
                }
            }
            onPressChange?(false)
            if isInside {
                onClick?()
            }
        }
    }
}

/// Non-interactive glass circle so Liquid Glass's own interactive gesture recognizer does not
/// compete with Button click handling inside a tappable row.
private struct CopyPillGlassBackground: ViewModifier {
    let isHovered: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .background(Circle().fill(isHovered ? AppTheme.Surface.card : .clear))
                .glassEffect(.regular, in: Circle())
        } else {
            content.background(
                Circle().fill(isHovered ? AppTheme.Surface.card : AppTheme.Surface.controlActive)
            )
        }
    }
}

/// Tracks pointer presence over the entire row rect via AppKit `NSTrackingArea` so hover stays
/// stable across child buttons, glass effects, scroll containers, and non-activating panels.
private struct RowHoverTracker: NSViewRepresentable {
    let isEnabled: Bool
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        view.setTrackingEnabled(isEnabled, deferred: true)
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onChange = onChange
        view.setTrackingEnabled(isEnabled, deferred: true)
    }

    final class TrackingView: NSView {
        var onChange: ((Bool) -> Void)?
        private var isTrackingEnabled = true
        private var isCurrentlyHovered = false

        func setTrackingEnabled(_ enabled: Bool, deferred: Bool) {
            isTrackingEnabled = enabled
            if !enabled {
                reportHover(false, deferred: deferred)
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingAreas.isEmpty else { return }
            let inside = isMouseInsideVisibleRect()
            var options: NSTrackingArea.Options = [
                .mouseEnteredAndExited,
                .activeAlways,
                .inVisibleRect,
            ]
            if inside {
                options.insert(.assumeInside)
            }
            addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self))
            if inside {
                reportHover(true, deferred: true)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                reportHover(false, deferred: true)
            }
        }

        override func mouseEntered(with event: NSEvent) {
            guard isTrackingEnabled, let window, window.isVisible, window.isOnActiveSpace else { return }
            reportHover(true, deferred: false)
        }

        override func mouseExited(with event: NSEvent) {
            reportHover(false, deferred: false)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        private func isMouseInsideVisibleRect() -> Bool {
            guard isTrackingEnabled, let window, window.isVisible, window.isOnActiveSpace else {
                return false
            }
            let windowPoint = window.mouseLocationOutsideOfEventStream
            let localPoint = convert(windowPoint, from: nil)
            return visibleRect.contains(localPoint)
        }

        private func reportHover(_ hovering: Bool, deferred: Bool) {
            let resolved = isTrackingEnabled && hovering
            guard resolved != isCurrentlyHovered else { return }
            isCurrentlyHovered = resolved
            if deferred {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.onChange?(self.isCurrentlyHovered)
                }
            } else {
                onChange?(resolved)
            }
        }
    }
}
