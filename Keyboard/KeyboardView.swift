import SwiftUI

/// The whole keyboard: one compact row (delete, dictation control, return), plus a banner
/// row that appears only when there is something to say. It is a dictation surface, not
/// a typing keyboard; the globe key returns to Apple's.
struct KeyboardView: View {
    static let rowHeight: CGFloat = 52
    static let bannerHeight: CGFloat = 40
    static let padding: CGFloat = 8

    static func height(showsBanner: Bool) -> CGFloat {
        rowHeight + padding * 2 + (showsBanner ? bannerHeight + padding : 0)
    }

    let dictation: DictationController
    let showsGlobe: Bool
    let onGlobe: () -> Void
    let onDelete: () -> Void
    let onReturn: () -> Void
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        VStack(spacing: Self.padding) {
            if dictation.banner != nil {
                BannerRow(dictation: dictation)
                    .frame(height: Self.bannerHeight)
            }
            controlRow
                .frame(height: Self.rowHeight)
        }
        .padding(Self.padding)
        .onChange(of: dictation.banner != nil, initial: true) { _, showsBanner in
            onHeightChange(Self.height(showsBanner: showsBanner))
        }
    }

    @ViewBuilder private var controlRow: some View {
        HStack(spacing: 8) {
            switch dictation.phase {
            case .preparing, .idle:
                if showsGlobe {
                    Key(systemImage: "globe", label: "Next keyboard", width: 46, action: onGlobe)
                }
                RepeatingKey(systemImage: "delete.left", label: "Delete", width: 56, action: onDelete)
                Button { dictation.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: dictation.willEditSelection ? "wand.and.stars" : "mic.fill")
                            .font(.system(size: 20, weight: .semibold))
                        Text(idleTitle)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(dictation.willEditSelection ? Color.orange : Color.accentColor, in: Capsule())
                }
                .disabled(dictation.phase == .preparing)
                .opacity(dictation.phase == .preparing ? 0.5 : 1)
                .accessibilityLabel(dictation.willEditSelection ? "Dictate an edit" : "Start dictation")
                Key(systemImage: "return", label: "Return", width: 56, action: onReturn)
            case .starting, .recording:
                RoundButton(systemImage: "xmark", tint: Color(.systemGray3), label: "Cancel") { dictation.cancel() }
                VStack(spacing: 2) {
                    Waveform(levels: dictation.levels, tint: modeTint)
                    HStack(spacing: 5) {
                        Image(systemName: dictation.currentIsEdit ? "wand.and.stars" : "mic.fill")
                        Text(dictation.currentIsEdit ? "Editing selection" : "Dictating")
                        Text(Self.time(dictation.elapsed))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(modeTint)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                RoundButton(
                    systemImage: "checkmark",
                    tint: modeTint,
                    label: dictation.currentIsEdit ? "Apply edit" : "Finish dictation"
                ) { dictation.toggle() }
            case .transcribing, .cleaningUp:
                RoundButton(systemImage: "xmark", tint: Color(.systemGray3), label: "Cancel") { dictation.cancel() }
                HStack(spacing: 10) {
                    ProgressView()
                    Text(processingTitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                Color.clear.frame(width: Self.rowHeight, height: Self.rowHeight)
            }
        }
    }

    /// Edit Mode is shown in a different colour so the two modes are hard to confuse.
    private var modeTint: Color {
        dictation.currentIsEdit ? .orange : .accentColor
    }

    private var processingTitle: String {
        if dictation.phase == .transcribing { return "Transcribing…" }
        return dictation.currentIsEdit ? "Rewriting selection…" : "Cleaning up…"
    }

    private var idleTitle: String {
        if dictation.phase == .preparing { return "Getting ready…" }
        return dictation.willEditSelection ? "Dictate an edit" : "Tap to dictate"
    }

    static func time(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Banner

private struct BannerRow: View {
    let dictation: DictationController

    var body: some View {
        if let banner = dictation.banner {
            HStack(spacing: 8) {
                Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(banner.isError ? Color.orange : Color.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    Text(banner.text + Self.countdown(for: banner, now: timeline.date))
                        .font(.footnote)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let title = banner.actionTitle {
                    Button(title) { dictation.performBannerAction() }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                Button { dictation.dismissBanner() } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

extension BannerRow {
    /// " Retrying in 12s." while a rate limit is clearing, so the wait is visible.
    static func countdown(for banner: DictationController.Banner, now: Date) -> String {
        guard let retryAt = banner.retryAt else { return "" }
        let seconds = Int(retryAt.timeIntervalSince(now).rounded(.up))
        let time = seconds >= 90 ? "\(seconds / 60) min" : "\(max(seconds, 0))s"
        if case .retry = banner.action {
            return seconds > 0 ? (seconds < 120 ? " Retrying in \(time)." : " Try again in \(time).") : " Retrying…"
        }
        return seconds > 0 ? " Cleanup is back in \(time)." : " Cleanup is available again."
    }
}

// MARK: - Controls

private struct RoundButton: View {
    let systemImage: String
    let tint: Color
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: KeyboardView.rowHeight, height: KeyboardView.rowHeight)
                .background(tint, in: Circle())
        }
        .accessibilityLabel(label)
    }
}

private struct Waveform: View {
    let levels: [Float]
    var tint: Color = .accentColor
    private static let bars = 30

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<Self.bars, id: \.self) { index in
                Capsule()
                    .fill(tint)
                    .frame(width: 3, height: height(at: index))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.linear(duration: 0.1), value: levels.count)
        .accessibilityHidden(true)
    }

    private func height(at index: Int) -> CGFloat {
        let offset = levels.count - Self.bars + index
        guard offset >= 0 else { return 3 }
        // Speech peaks are small; a square root makes quiet speech visible.
        return 3 + CGFloat(min(1, Double(levels[offset]).squareRoot())) * 26
    }
}

// MARK: - Keys

private struct KeyShape: ViewModifier {
    var width: CGFloat?

    func body(content: Content) -> some View {
        content
            .font(.system(size: 17))
            .foregroundStyle(.primary)
            .frame(maxWidth: width == nil ? .infinity : nil, maxHeight: .infinity)
            .frame(width: width)
            .background(Color(.systemGray4).opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
    }
}

private struct Key: View {
    var title: String?
    var systemImage: String?
    let label: String
    var width: CGFloat?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage { Image(systemName: systemImage) } else { Text(title ?? "") }
            }
            .modifier(KeyShape(width: width))
        }
        .accessibilityLabel(label)
    }
}

/// A key that repeats while held, like the system delete key.
private struct RepeatingKey: View {
    let systemImage: String
    let label: String
    var width: CGFloat?
    let action: () -> Void

    @State private var repeating: Task<Void, Never>?

    var body: some View {
        Image(systemName: systemImage)
            .modifier(KeyShape(width: width))
            .opacity(repeating == nil ? 1 : 0.6)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard repeating == nil else { return }
                        action()
                        repeating = Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            while !Task.isCancelled {
                                action()
                                try? await Task.sleep(for: .milliseconds(80))
                            }
                        }
                    }
                    .onEnded { _ in
                        repeating?.cancel()
                        repeating = nil
                    }
            )
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}
