import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwiftUI

/// An immutable, bounded AX anchor captured immediately before our paste.
/// The range stays at the original insertion, never follows another caret.
final class EditLearningField: @unchecked Sendable {
    let target: DictationTarget
    let inserted: String
    let prefix: String
    let suffix: String
    let start: Int
    let outsideLength: Int
    private let role: String

    private init(target: DictationTarget, inserted: String, prefix: String, suffix: String,
                 start: Int, outsideLength: Int, role: String) {
        self.target = target; self.inserted = inserted; self.prefix = prefix
        self.suffix = suffix; self.start = start; self.outsideLength = outsideLength
        self.role = role
    }

    static func capture(target: DictationTarget, inserted: String) -> EditLearningField? {
        func skip(_ reason: String) -> EditLearningField? {
            debugLog("Edit learning: editor unavailable (\(reason), app=\(target.application.bundleIdentifier ?? "unknown"))")
            return nil
        }
        guard !inserted.isEmpty, inserted.utf16.count <= EditCorrectionExtractor.maxTextLength else {
            return skip("insertion outside tracking limits")
        }
        guard let role = safeRole(target) else { return skip("unavailable or protected field") }
        guard target.focusMatches(), let element = target.element else { return skip("focus changed") }
        guard role == kAXTextAreaRole || role == kAXTextFieldRole ||
                (role == kAXGroupRole && isTextEditorGroup(element)) else {
            return skip("unsupported editor role")
        }
        guard let value = DictationTarget.attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID(),
              let count = count(target) else { return skip("no text count or selected range") }
        var selection = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &selection),
              selection.location >= 0, selection.length >= 0,
              selection.length <= EditCorrectionExtractor.maxTextLength,
              selection.location <= count, selection.length <= count - selection.location else {
            return skip("invalid selected range")
        }
        let start = max(0, selection.location - 128)
        let end = min(count, selection.location + selection.length + 128)
        guard let text = read(target, range: CFRange(location: start, length: end - start)),
              let before = Range(NSRange(location: 0, length: selection.location - start), in: text),
              let after = Range(NSRange(location: selection.location - start + selection.length,
                  length: end - selection.location - selection.length), in: text) else {
            return skip("cannot read the surrounding text range")
        }
        return EditLearningField(target: target, inserted: inserted, prefix: String(text[before]),
            suffix: String(text[after]), start: start, outsideLength: count - (end - start), role: role)
    }

    func snapshot() -> EditLearningSession.Reading {
        guard Self.safeRole(target) == role else { return .unsafe }
        guard target.focusMatches() else { return .focusLost }
        guard let count = Self.count(target) else { return .failed }
        if count == 0 { return .cleared }
        let length = count - outsideLength
        guard length >= 0, length <= 4096, start <= count, length <= count - start else { return .unsafe }
        guard let text = Self.read(target, range: CFRange(location: start, length: length)) else { return .failed }
        // Verify again after reading: no reading from a field that lost ownership.
        guard Self.safeRole(target) == role else { return .unsafe }
        guard target.focusMatches() else { return .focusLost }
        return .text(text)
    }

    private static func safeRole(_ target: DictationTarget) -> String? {
        let denied = ["1password", "bitwarden", "lastpass", "keychain", "keepass", "dashlane", "passwords"]
        let bundle = target.application.bundleIdentifier?.lowercased() ?? ""
        guard let element = target.element, AXIsProcessTrusted(), !IsSecureEventInputEnabled(), !target.application.isTerminated,
              !denied.contains(where: { bundle.contains($0) }),
              DictationTarget.attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              (DictationTarget.attribute(element, "AXProtectedContent") as? Bool) != true else { return nil }
        return DictationTarget.attribute(element, kAXRoleAttribute) as? String
    }

    private static func isTextEditorGroup(_ element: AXUIElement) -> Bool {
        // Web composers can expose text APIs through an AXGroup. Require an
        // editing affordance and a bounded range API even when the field is empty.
        var parameterized: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(element, &parameterized) == .success,
              (parameterized as? [String])?.contains(kAXStringForRangeParameterizedAttribute) == true else { return false }
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success,
           settable.boolValue { return true }
        var attributes: CFArray?
        return AXUIElementCopyAttributeNames(element, &attributes) == .success &&
            (attributes as? [String])?.contains(kAXPlaceholderValueAttribute) == true
    }
    private static func count(_ target: DictationTarget) -> Int? {
        guard let element = target.element else { return nil }
        return (DictationTarget.attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
    }
    private static func read(_ target: DictationTarget, range: CFRange) -> String? {
        guard let element = target.element, range.length <= 4096 else { return nil }
        if range.length == 0 { return "" }
        var range = range
        guard let value = AXValueCreate(.cfRange, &range) else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element,
            kAXStringForRangeParameterizedAttribute as CFString, value, &result) == .success else { return nil }
        return result as? String
    }
}

@MainActor
final class EditLearningTracker {
    static let shared = EditLearningTracker(store: .shared, settings: .shared)
    var validate: ([LearnedWordPair]) async -> [LearnedWordPair] = { _ in [] }
    var onProposal: (([LearnedWordPair], @escaping ([LearnedWordPair]) -> Void) -> Void)?
    private let store: EditLearningStore
    private let settings: Settings
    private var task: Task<Void, Never>?
    private var session: EditLearningSession?
    private var token: UUID?
    private var validationTask: Task<Void, Never>?
    private var batchesAwaitingValidation: [[LearnedWordPair]] = []

    init(store: EditLearningStore, settings: Settings) { self.store = store; self.settings = settings }

    func start(_ field: EditLearningField) {
        settle()
        guard settings.automaticEditLearningEnabled else { return }
        debugLog("Edit learning: tracking insertion (app=\(field.target.application.bundleIdentifier ?? "unknown"))")
        let id = UUID()
        token = id
        session = EditLearningSession(inserted: field.inserted, prefix: field.prefix,
            suffix: field.suffix, now: ProcessInfo.processInfo.systemUptime)
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000)
            while !Task.isCancelled {
                guard let self, self.token == id else { return }
                guard self.settings.automaticEditLearningEnabled else { self.abandon(); return }
                let reading = await Task.detached(priority: .utility) { field.snapshot() }.value
                guard !Task.isCancelled, self.token == id, var session = self.session else { return }
                guard self.settings.automaticEditLearningEnabled else { self.abandon(); return }
                let outcome = session.observe(reading, now: ProcessInfo.processInfo.systemUptime)
                self.session = session
                if case .finished(let pairs) = outcome {
                    self.logFinish(session, pairs: pairs, reason: reading.endReason)
                    self.stopObserving()
                    self.propose(pairs)
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    func settle() {
        let previousSession = session
        stopObserving()
        if let previousSession, case .finished(let pairs) = previousSession.finish() {
            logFinish(previousSession, pairs: pairs, reason: "settled")
            propose(pairs)
        }
    }

    func abandon() {
        stopObserving()
        validationTask?.cancel()
        validationTask = nil
        batchesAwaitingValidation.removeAll()
    }

    private func stopObserving() {
        token = nil; session = nil; task?.cancel(); task = nil
    }

    private func logFinish(_ session: EditLearningSession, pairs: [LearnedWordPair], reason: String) {
        debugLog("Edit learning: observation ended (\(reason), pasteVerified=\(session.baselineSeen), edited=\(session.hasEdits), candidates=\(pairs.count))")
    }

    private func propose(_ pairs: [LearnedWordPair]) {
        guard settings.automaticEditLearningEnabled, !pairs.isEmpty else { return }
        let candidates = store.eligiblePairs(pairs, manualRules: settings.correctionPairs)
        guard !candidates.isEmpty else {
            debugLog("Edit learning: all candidates already covered by saved or manual rules")
            return
        }
        batchesAwaitingValidation.append(candidates)
        guard validationTask == nil else { return }
        validationTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            while settings.automaticEditLearningEnabled, !batchesAwaitingValidation.isEmpty {
                let batch = batchesAwaitingValidation.removeFirst()
                let eligible = store.eligiblePairs(batch, manualRules: settings.correctionPairs)
                guard !eligible.isEmpty else { continue }
                let passed = await validate(eligible)
                guard !Task.isCancelled else { return }
                guard settings.automaticEditLearningEnabled else { break }
                let proposed = store.eligiblePairs(eligible.filter { passed.contains($0) },
                                                   manualRules: settings.correctionPairs)
                guard !proposed.isEmpty else { continue }
                onProposal?(proposed) { [weak self] selected in
                    guard let self, settings.automaticEditLearningEnabled else { return }
                    store.learn(proposed.filter { selected.contains($0) }, manualRules: settings.correctionPairs)
                }
            }
            batchesAwaitingValidation.removeAll()
            validationTask = nil
        }
    }
}

/// Asks before saving a replacement without taking keyboard focus from the editor.
@MainActor
final class EditLearningNoticeController {
    static let shared = EditLearningNoticeController()
    private class NoticePanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private struct Proposal {
        let id = UUID()
        let pairs: [LearnedWordPair]
        let accept: ([LearnedWordPair]) -> Void
    }
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var proposals: [Proposal] = []

    func show(_ pairs: [LearnedWordPair], onAccept: @escaping ([LearnedWordPair]) -> Void) {
        guard !pairs.isEmpty, !proposals.contains(where: { $0.pairs == pairs }) else { return }
        proposals.append(Proposal(pairs: pairs, accept: onAccept))
        if panel == nil { presentNext() }
    }

    private func presentNext() {
        guard let proposal = proposals.first else { return }
        let width: CGFloat = 500
        let height: CGFloat = 76 + CGFloat(proposal.pairs.count - 1) * 24
        let panel = NoticePanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: EditLearningNoticeView(
            pairs: proposal.pairs,
            onAccept: { [weak self] selected in self?.resolve(proposal.id, selected: selected) },
            onSkip: { [weak self] in self?.resolve(proposal.id) }
        ).frame(width: width, height: height)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)))
        if let frame = FocusedScreenLocator.current()?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - width / 2, y: frame.minY + 28))
        }
        self.panel = panel
        panel.orderFrontRegardless()
        debugLog("Edit learning: showed confirmation for \(proposal.pairs.count) candidate(s)")
        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.resolve(proposal.id)
        }
    }

    private func resolve(_ id: UUID, selected: [LearnedWordPair] = []) {
        guard let proposal = proposals.first, proposal.id == id else { return }
        closePanel()
        proposals.removeFirst()
        if !selected.isEmpty { proposal.accept(selected) }
        presentNext()
    }

    func hide() {
        closePanel()
        proposals.removeAll()
    }

    private func closePanel() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct EditLearningNoticeView: View {
    let pairs: [LearnedWordPair]
    let onAccept: ([LearnedWordPair]) -> Void
    let onSkip: () -> Void
    @State private var excluded: Set<Int> = []

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(pairs.count == 1 ? "Learn this correction?" : "Learn these corrections?")
                    .font(.system(size: 12, weight: .semibold))
                ForEach(pairs.indices, id: \.self) { index in
                    let pair = pairs[index]
                    let label = Text("\(pair.from) → \(pair.to)").font(.system(size: 12))
                    if pairs.count == 1 {
                        label
                    } else {
                        Toggle(isOn: Binding(
                            get: { !excluded.contains(index) },
                            set: { if $0 { excluded.remove(index) } else { excluded.insert(index) } }
                        )) { label }
                            .toggleStyle(.checkbox)
                    }
                }
            }
            Spacer(minLength: 0)
            Button("Skip", action: onSkip)
            Button("Learn") { onAccept(pairs.indices.filter { !excluded.contains($0) }.map { pairs[$0] }) }
                .buttonStyle(.borderedProminent)
                .disabled(excluded.count == pairs.count)
        }
        .padding(14)
    }
}
