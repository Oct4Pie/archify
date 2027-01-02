import SwiftUI

enum ArchifyUI {
    static let contentWidth: CGFloat = 920
    static let pagePadding: CGFloat = 28
    static let sectionSpacing: CGFloat = 18
    static let cardRadius: CGFloat = 12
}

struct ArchifyPage<Content: View>: View {
    /// The page fits the window instead of scrolling, so a list with
    /// `ArchifyRowList(fills: true)` takes the room that is left.
    var fillsHeight = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if fillsHeight {
                if #available(macOS 13.0, *) {
                    // Fits the window while a list of a few rows does,
                    // and scrolls once it doesn't, such as when a run
                    // adds its results above the list.
                    ViewThatFits(in: .vertical) {
                        stack
                            .frame(maxHeight: .infinity, alignment: .top)
                            .environment(\.archifyPageFills, true)
                        ScrollView {
                            stack
                        }
                    }
                } else {
                    ScrollView {
                        stack
                    }
                }
            } else {
                ScrollView {
                    stack
                }
            }
        }
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: ArchifyUI.sectionSpacing) {
            content()
        }
        .frame(maxWidth: ArchifyUI.contentWidth, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
        .padding(ArchifyUI.pagePadding)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct ArchifyPageFillsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the page fits the window, so a filling list has a height
    /// to fill instead of a scrolling page.
    var archifyPageFills: Bool {
        get { self[ArchifyPageFillsKey.self] }
        set { self[ArchifyPageFillsKey.self] = newValue }
    }
}

struct ArchifyPageHeader: View {
    let title: String
    let subtitle: String
    var tone = ArchifyTone.blue

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ArchifyPyramid(tone: tone)
                .frame(width: 46, height: 46)
                .padding(.top, -2)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title.weight(.bold))
                    .archifyWide()
                Text(subtitle)
                    .font(.body)
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.bottom, 2)
    }
}

struct ArchifyCard<Content: View>: View {
    let title: String?
    let subtitle: String?
    let systemImage: String?
    @ViewBuilder let content: () -> Content

    init(
        title: String? = nil,
        subtitle: String? = nil,
        systemImage: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if title != nil || subtitle != nil {
                HStack(alignment: .top, spacing: 10) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        if let title {
                            Text(title)
                                .font(.headline)
                        }
                        if let subtitle {
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundStyle(Color.primary.opacity(0.84))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }

            content()
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: ArchifyUI.cardRadius, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: ArchifyUI.cardRadius, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
        )
    }
}

enum ArchifyNoticeKind {
    case info
    case success
    case warning
    case destructive

    var icon: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .destructive: return "exclamationmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .info: return .accentColor
        case .success: return .green
        case .warning: return .orange
        case .destructive: return .red
        }
    }
}

struct ArchifyNotice: View {
    let title: String
    let message: String
    var kind: ArchifyNoticeKind = .info
    /// Shows a close button when set.
    var onDismiss: (() -> Void)?
    /// Offers a way to the Undo page.
    var canUndo = false
    /// Buttons below the message.
    var actions: AnyView?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: kind.icon)
                    .foregroundStyle(kind.color)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.84))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                if canUndo {
                    Button("Undo…") { UndoViewModel.shared.isRequested = true }
                        .controlSize(.small)
                }

                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
            }
            // Lined up with the text.
            if let actions { actions.padding(.leading, 26) }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(kind.color.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(kind.color.opacity(0.18), lineWidth: 1)
        )
    }
}

struct ArchifyEmptyState: View {
    let title: String
    let message: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Color.primary.opacity(0.84))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 430)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

/// What is being done to an app, with a clock that shows it isn't stuck.
struct ArchifyWorkStatus: View {
    let work: OptimizeWork

    var body: some View {
        TimelineView(.periodic(from: work.started, by: 1)) { context in
            Text(work.status(at: context.date))
                .monospacedDigit()
                .foregroundStyle(Color.primary.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
        // Read once when asked for, not every second.
        .accessibilityElement(children: .combine)
    }
}

struct ArchifyProgressCard: View {
    let title: String
    let detail: String
    var progress: Double?
    /// The app being changed, to say what is being done to it and for how long.
    private let work: OptimizeWork?
    /// Observed so the card redraws when the work is paused or canceled.
    @ObservedObject private var observedControl: RunControl
    private let showsControls: Bool

    /// - Parameter control: When set, shows Pause/Resume and Cancel.
    init(
        title: String,
        detail: String,
        progress: Double? = nil,
        work: OptimizeWork? = nil,
        control: RunControl? = nil
    ) {
        self.work = work
        self.title = title
        self.detail = detail
        self.progress = progress
        self.observedControl = control ?? RunControl.inactive
        self.showsControls = control != nil
    }

    private var control: RunControl? {
        showsControls ? observedControl : nil
    }

    var body: some View {
        ArchifyCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if control?.state == .paused {
                        Image(systemName: "pause.circle.fill")
                            .foregroundStyle(.orange)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(stateTitle)
                        .font(.headline)
                    Spacer()
                    if let progress {
                        Text(String(format: "%.0f%%", progress * 100))
                            .monospacedDigit()
                            .foregroundStyle(Color.primary.opacity(0.84))
                    }
                    if let control {
                        RunControlButtons(control: control)
                    }
                }

                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                }

                if !stateDetail.isEmpty {
                    Text(stateDetail)
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.84))
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                if let work, control?.state != .stopping {
                    ArchifyWorkStatus(work: work)
                        .font(.caption)
                }
            }
        }
    }

    private var stateTitle: String {
        switch control?.state {
        case .paused: return "Paused"
        case .stopping: return "Stopping…"
        default: return title
        }
    }

    private var stateDetail: String {
        switch control?.state {
        case .paused:
            return detail.isEmpty
                ? "Resume to continue where it left off."
                : "Paused after: \(detail). Resume to continue where it left off."
        case .stopping:
            return "Finishing the current item so nothing is left half-changed."
        default:
            return detail
        }
    }
}

/// Pause/Resume and Cancel buttons bound to a `RunControl`.
struct RunControlButtons: View {
    @ObservedObject var control: RunControl

    var body: some View {
        HStack(spacing: 6) {
            if control.state == .paused {
                Button {
                    control.resume()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                }
                .keyboardShortcut(.space, modifiers: [])
            } else {
                Button {
                    control.pause()
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
                .disabled(control.state != .running)
            }

            Button("Cancel", role: .cancel) {
                control.cancel()
            }
            .disabled(control.state == .stopping || control.state == .idle)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

struct ArchifyStatusPill: View {
    let text: String
    let systemImage: String
    let color: Color

    var body: some View {
        // Colored text this small is hard to read on a light background.
        Label {
            Text(text)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(color)
        }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(color.opacity(0.1))
            )
    }
}

struct ArchifyMetric: View {
    let title: String
    let value: String
    var emphasis: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Color.primary.opacity(0.84))
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(emphasis ?? .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A disclosure row whose whole label toggles it. On macOS, SwiftUI's
/// `DisclosureGroup` only responds to its small chevron, so clicking the
/// title text appeared to do nothing.
struct ArchifyDisclosure<Label: View, Content: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label

    init(
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder label: @escaping () -> Label
    ) {
        _isExpanded = isExpanded
        self.content = content
        self.label = label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    label()
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                content()
            }
        }
    }
}

extension ArchifyDisclosure where Label == Text {
    init(
        _ title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(isExpanded: isExpanded, content: content) {
            Text(title)
        }
    }
}

struct ArchifyLogView: View {
    let text: String
    var emptyMessage: String = "Activity will appear here."

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? emptyMessage : text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .frame(minHeight: 110, maxHeight: 210)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }
}

struct ArchifyLabeledValue: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(Color.primary.opacity(0.84))
                .frame(width: 120, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
    }
}

struct ArchifySearchField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(
                    Color(nsColor: .separatorColor).opacity(0.6),
                    lineWidth: 1
                )
        )
    }
}

struct ArchifyPathSelector: View {
    let title: String
    let help: String
    let systemImage: String
    @Binding var path: String
    let choose: () -> Void

    private var displayName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))

                Text(path.isEmpty ? help : displayName)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !path.isEmpty {
                    Text(path)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 12)

            Button(path.isEmpty ? "Choose…" : "Change…", action: choose)
                .buttonStyle(.bordered)
                .accessibilityLabel(path.isEmpty ? "Choose \(title)" : "Change \(title)")
        }
    }
}

/// An ⓘ button that explains something in a popover, so options can keep
/// short labels.
struct ArchifyInfoButton: View {
    let title: String
    let message: String
    @State private var isShown = false

    var body: some View {
        Button {
            isShown.toggle()
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(message)
        .accessibilityLabel("About \(title)")
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(width: 320, alignment: .leading)
        }
    }
}

/// A toggle with a short label and an ⓘ that explains it.
struct ArchifyOptionToggle: View {
    let title: String
    let info: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 4) {
            Toggle(title, isOn: $isOn)
            ArchifyInfoButton(title: title, message: info)
        }
    }
}

/// How many files optimizing works on at once.
struct ArchifySpeedControl: View {
    @AppStorage(OptimizeSpeed.key) private var parallelFiles = ApplicationThinner.defaultParallelFiles
    private func description(_ value: Int) -> String { value == 1 ? "1 file at once" : "\(value) files at once" }

    var body: some View {
        let range = OptimizeSpeed.range
        let value = min(max(parallelFiles, range.lowerBound), range.upperBound)
        HStack(spacing: 8) {
            Text("Speed")
                .fixedSize()
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { parallelFiles = Int($0.rounded()) }
                ),
                in: Double(range.lowerBound)...Double(max(range.upperBound, range.lowerBound + 1)),
                step: 1
            )
            .frame(minWidth: 72, idealWidth: 140, maxWidth: 140)
            .disabled(range.upperBound == range.lowerBound)
            .accessibilityLabel("Speed")
            .accessibilityValue(description(value))
            Text(description(value))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Color.primary.opacity(0.84))
                .frame(minWidth: 84, alignment: .leading)
            ArchifyInfoButton(
                title: "Speed",
                message: "How many files Archify works on at the same time while it optimizes. "
                    + "More is faster but leaves less of your Mac for other work. "
                    + "A change applies from the next app, so you can adjust it during a run."
            )
        }
    }
}

/// A list of rows in a rounded box. Short lists show every row. Long
/// ones scroll in their own box, either up to `maxHeight` or, with
/// `fills`, in all the height an `ArchifyPage(fillsHeight: true)` leaves.
struct ArchifyRowList<Data: RandomAccessCollection, Row: View>: View where Data.Element: Identifiable {
    let data: Data
    var maxHeight: CGFloat?
    var fills = false
    /// Roughly how tall each row is, to size a short list's box.
    var rowHeight: CGFloat = 46
    /// The rows don't come and go by themselves, so only those in view are
    /// made. A native list first prepares all of them, which takes half a
    /// second for a few thousand.
    var isFixed = false
    @ViewBuilder let row: (Data.Element) -> Row
    @Environment(\.archifyPageFills) private var pageFills

    var body: some View {
        Group {
            if fills && pageFills {
                // A small ideal height, so the page fits the window while
                // a few rows do; the list takes whatever room is left.
                scrollingList
                    .frame(minHeight: 120, idealHeight: 120, maxHeight: .infinity)
            } else if fills {
                // The page scrolls, so the list gets a box of its own.
                scrollingList
                    .frame(height: min(CGFloat(data.count) * rowHeight + 12, maxHeight ?? 420))
            } else if let maxHeight {
                scrollingList
                    .frame(height: min(CGFloat(data.count) * rowHeight + 12, maxHeight))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(data) { element in
                        row(element)
                            .padding(.horizontal, 12)
                        if element.id != data.last?.id {
                            Divider().padding(.leading, 12)
                        }
                    }
                }
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.03))
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
    }

    /// A native list, which keeps its scroll position steady while rows
    /// change.
    @ViewBuilder
    private var scrollingList: some View {
        if isFixed { fixedList } else { nativeList }
    }

    private var fixedList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(data) { element in
                    row(element)
                        .padding(.horizontal, 14)
                        .overlay(alignment: .bottom) {
                            if element.id != data.last?.id { Divider().padding(.horizontal, 14) }
                        }
                }
            }
            .padding(.vertical, 4)
        }
        .background(Color.primary.opacity(0.03))
    }

    private var nativeList: some View {
        List {
            ForEach(data) { element in
                if #available(macOS 13, *) {
                    // Otherwise a line starts at the first label in its row.
                    row(element).alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                } else {
                    row(element)
                }
            }
        }
        .listStyle(.inset)
        .archifyClearList()
        .background(Color.primary.opacity(0.03))
    }
}

extension View {
    /// Keeps a page's main action at the bottom of the window while the
    /// page scrolls.
    func archifyActionBar<Bar: View>(isShown: Bool = true, @ViewBuilder _ bar: () -> Bar) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if isShown {
                VStack(spacing: 0) {
                    Divider()
                    bar()
                        .frame(maxWidth: ArchifyUI.contentWidth)
                        .padding(.horizontal, ArchifyUI.pagePadding)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity)
                }
                .background(ArchifyBarBackground())
            }
        }
    }
}

/// A step that takes the whole page, such as choosing what goes. Its title
/// and the bar with its one action stay put; the content gets the rest.
struct ArchifyReviewScreen<Content: View, Bar: View>: View {
    let title: String
    let message: String
    let back: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let bar: () -> Bar
    @AccessibilityFocusState private var isTitleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(action: back) {
                Label("Back", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title.weight(.bold))
                    .archifyWide()
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isTitleFocused)
                Text(message)
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .fixedSize(horizontal: false, vertical: true)
            }

            content()
                .environment(\.archifyPageFills, true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: ArchifyUI.contentWidth)
        .padding(.horizontal, ArchifyUI.pagePadding)
        .padding(.top, 20)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .archifyActionBar(bar)
        .onAppear { isTitleFocused = true }
    }
}

extension View {
    /// Shows a review in place of the page. The page keeps its state
    /// underneath, so Back returns to it as it was.
    func archifyReview<Item: Identifiable, Screen: View>(
        item: Binding<Item?>, @ViewBuilder screen: (Item) -> Screen
    ) -> some View {
        let isOpen = item.wrappedValue != nil
        return opacity(isOpen ? 0 : 1)
            .disabled(isOpen)
            .allowsHitTesting(!isOpen)
            .accessibilityHidden(isOpen)
            .overlay {
                if let item = item.wrappedValue { screen(item).id(item.id) }
            }
            // Another page was opened. What is listed may not hold later.
            .onDisappear { if item.wrappedValue != nil { item.wrappedValue = nil } }
    }
}

/// The checkbox that shows whether a list row is selected. `isMixed` shows
/// a dash, for a row where only some of its parts are selected.
struct ArchifySelectionMark: View {
    let isSelected: Bool
    var isMixed = false

    var body: some View {
        Image(systemName: isMixed ? "minus.square.fill" : isSelected ? "checkmark.square.fill" : "square")
            .foregroundStyle(isSelected || isMixed ? Color.accentColor : Color.secondary)
            .font(.title3)
            .accessibilityHidden(true)
    }
}
