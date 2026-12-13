import AppKit
@preconcurrency import ApplicationServices
import Observation

/// Holds only short word pairs for the current app session. The active observation never retargets.
@MainActor @Observable
final class CorrectionSuggestions {
    private(set) var items: [CorrectionReview] = []
    var requestedReview: CorrectionReview?
    @ObservationIgnored private var dismissed: [DictionaryCorrection] = []
    @ObservationIgnored private var lastPrompt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var observation: NativeCorrectionObservation?
    @ObservationIgnored var onItemsChanged: (() -> Void)?

    func observe(_ probe: CorrectionProbe, saveAfterPause: Bool, receive: @escaping (CorrectionReview) -> Void) {
        stop()
        observation = NativeCorrectionObservation(probe: probe, saveAfterPause: saveAfterPause) { [weak self] review in
            self?.observation = nil
            if let review { receive(review) }
        }
    }

    func finishBeforeNextDictation() { observation?.complete(.nextDictation) }

    func finishBeforePasteLast() { observation?.complete(.pasteLast) }

    func stop() {
        if let observation {
            CorrectionDiagnostics.log.notice("observation: cancelled")
            observation.cancel()
            self.observation = nil
        }
    }

    func clear() {
        stop()
        items.removeAll()
        requestedReview = nil
        dismissed.removeAll()
        lastPrompt.removeAll()
        onItemsChanged?()
    }

    func offer(_ review: CorrectionReview, library: DictionaryLibrary) -> CorrectionReview? {
        let rule = review.preferredRule
        let trigger = DictionaryPhrase(rule.from)
        guard !dismissed.contains(where: { DictionaryPhrase($0.from) == trigger && $0.to == rule.to }) else {
            CorrectionDiagnostics.log.notice("suggestion: already dismissed this session")
            return nil
        }
        guard !library.corrections.contains(where: { DictionaryPhrase($0.from) == trigger }) else {
            CorrectionDiagnostics.log.notice("suggestion: Dictionary already has a rule for this trigger")
            return nil
        }
        if let pending = items.first(where: { DictionaryPhrase($0.preferredRule.from) == trigger }) {
            guard pending.preferredRule.to == rule.to, pending.requiresReview == review.requiresReview,
                  pending.canSaveAutomatically == review.canSaveAutomatically else {
                CorrectionDiagnostics.log.notice("suggestion: different rule already pending for this trigger")
                return nil
            }
            // Reuse the pending row instead of adding a duplicate. Present only on
            // fresh evidence from a later dictation, never on a timer alone.
            return pending
        }
        items.insert(review, at: 0)
        CorrectionDiagnostics.log.notice("suggestion: ready in Dictionary, reviewRequired=\(review.requiresReview)")
        if items.count > 5 { lastPrompt.removeValue(forKey: items.removeLast().id) }
        onItemsChanged?()
        return review
    }

    func canPresent(_ review: CorrectionReview) -> Bool {
        items.contains(review) && (lastPrompt[review.id].map { ContinuousClock.now >= $0 + .seconds(20) } ?? true)
    }

    func didPresent(_ review: CorrectionReview) {
        lastPrompt[review.id] = .now
    }

    func dismiss(_ review: CorrectionReview) {
        remove(review)
        suppress(review.preferredRule)
    }

    func suppress(_ rule: DictionaryCorrection) {
        dismissed.append(rule)
        if dismissed.count > 50 { dismissed.removeFirst() }
    }

    func remove(_ review: CorrectionReview) {
        items.removeAll { $0 == review }
        lastPrompt.removeValue(forKey: review.id)
        onItemsChanged?()
    }

    func removeSaved(using library: DictionaryLibrary) {
        if !items.isEmpty {
            let saved = Set(library.corrections.map { DictionaryPhrase($0.from) })
            items.removeAll { saved.contains(DictionaryPhrase($0.preferredRule.from)) }
            let pending = Set(items.map(\.id))
            lastPrompt = lastPrompt.filter { pending.contains($0.key) }
        }
        onItemsChanged?()
    }
}

@MainActor
private final class NativeCorrectionObservation {
    enum Completion: String { case pause, focusChanged, appChanged, deadline, nextDictation, pasteLast }

    private let probe: CorrectionProbe
    private let saveAfterPause: Bool
    private let finish: (CorrectionReview?) -> Void
    private var observer: AXObserver?
    private var activation: (any NSObjectProtocol)?
    private var deadline: Task<Void, Never>?
    private var focusCheck: Task<Void, Never>?
    private var pauseCheck: Task<Void, Never>?
    private var sawEditNotification = false
    private var active = false

    init?(probe: CorrectionProbe, saveAfterPause: Bool, finish: @escaping (CorrectionReview?) -> Void) {
        self.probe = probe
        self.saveAfterPause = saveAfterPause
        self.finish = finish
        let root = AXUIElementCreateApplication(probe.processID)
        var value: AXObserver?
        let created = AXObserverCreate(probe.processID, Self.changed, &value)
        var observesFocus = false
        if created == .success, let value {
            let context = Unmanaged.passUnretained(self).toOpaque()
            let editEvents = AXObserverAddNotification(value, probe.element, kAXValueChangedNotification as CFString, context)
            if editEvents != .success {
                CorrectionDiagnostics.log.notice("observation: edit notifications unavailable, using final snapshot, error=\(editEvents.rawValue)")
            }
            observesFocus = true
            for notification in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
                let status = AXObserverAddNotification(value, root, notification as CFString, context)
                if status != .success {
                    observesFocus = false
                    CorrectionDiagnostics.log.notice("observation: could not subscribe to \(notification, privacy: .public), error=\(status.rawValue)")
                }
            }
        } else {
            CorrectionDiagnostics.log.notice("observation: Accessibility observer unavailable, checking focus only, error=\(created.rawValue)")
        }
        guard probe.isFocused() else {
            CorrectionDiagnostics.log.notice("observation: focus changed before start")
            return nil
        }
        active = true
        if created == .success, let value {
            observer = value
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(value), .commonModes)
        }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, pid != self.probe.processID else { return }
                self.complete(.appChanged)
            }
        }
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.complete(.deadline)
        }
        // Some web editors provide text without focus events. Check only identity, not
        // contents, and never read a different field. The same deadline caps the checks.
        if !observesFocus {
            focusCheck = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self else { return }
                    if !self.probe.isFocused() { self.complete(.focusChanged); return }
                }
            }
        }
        CorrectionDiagnostics.log.notice("observation: started, 30-second window")
    }

    isolated deinit { cancel() }

    func cancel() {
        active = false
        deadline?.cancel()
        focusCheck?.cancel()
        pauseCheck?.cancel()
        if let observer {
            CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer))
            self.observer = nil
        }
        if let activation {
            NSWorkspace.shared.notificationCenter.removeObserver(activation)
            self.activation = nil
        }
    }

    func complete(_ reason: Completion) {
        guard active else { return }
        cancel()
        // Re-read the exact field once at the end, even if focus has just left. Some
        // editors omit AXValueChanged, and Undo must always beat a prior candidate.
        let result = probe.readFinalEdit().flatMap { edited in
            CorrectionCandidate.evaluate(original: probe.span.inserted, edited: edited) { rejection in
                CorrectionDiagnostics.log.notice("edit: rejected reason=\(rejection.rawValue, privacy: .public)")
            }
        }
        deliver(result, reason: reason)
    }

    private func schedulePauseCheck() {
        guard active, saveAfterPause else { return }
        pauseCheck?.cancel()
        pauseCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.active, self.probe.isFocused(),
                  let edited = self.probe.readFinalEdit(), self.probe.isFocused(),
                  let candidate = CorrectionCandidate.evaluate(original: self.probe.span.inserted, edited: edited),
                  candidate.canSaveAutomatically else { return }
            // Stop only for a clear fix. An incomplete edit or an Undo in the
            // editor can still settle normally at the original completion points.
            self.cancel()
            self.deliver(candidate, reason: .pause)
        }
    }

    private func deliver(_ result: CorrectionReview?, reason: Completion) {
        CorrectionDiagnostics.log.notice("observation: ended reason=\(reason.rawValue, privacy: .public) editNotification=\(self.sawEditNotification) candidate=\(result != nil)")
        finish(result)
    }

    private nonisolated static let changed: AXObserverCallback = { _, _, notification, context in
        guard let context else { return }
        let isValueChange = notification as String == kAXValueChangedNotification
        let observation = Unmanaged<NativeCorrectionObservation>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated {
            if isValueChange {
                if !observation.sawEditNotification { CorrectionDiagnostics.log.notice("observation: received Accessibility edit notification") }
                observation.sawEditNotification = true
                observation.schedulePauseCheck()
            } else if !observation.probe.isFocused() {
                observation.complete(.focusChanged)
            }
        }
    }
}
