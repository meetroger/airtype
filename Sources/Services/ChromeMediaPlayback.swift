import CoreServices
import Foundation

/// Controls HTML audio and video in Chrome through its opt-in Apple Events support.
struct ChromeMediaPlayback {
    static let bundleID = "com.google.Chrome"

    struct PausedTabs {
        let session: UUID
        let tabIDs: Set<String>
    }

    private struct Tab {
        let id: String
        let specifier: NSAppleEventDescriptor
    }

    let application: MediaApplication

    func pause(isCancelled: () -> Bool) -> PausedTabs? {
        let session = UUID()
        var pausedTabIDs = Set<String>()
        for tab in tabs() {
            guard !isCancelled() else { break }
            // If Chrome times out, the script may still have paused the media.
            // Try recovery in that tab too. The session marker makes it a no-op if it never ran.
            let deadline = Int64(Date().timeIntervalSince1970 * 1_000) + 450
            let reply = execute(Self.pauseScript(session: session, deadline: deadline), in: tab)
            if let reply, (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0) != 0 {
                continue
            }
            if reply == nil || reply?.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.booleanValue == true {
                pausedTabIDs.insert(tab.id)
            }
        }
        return pausedTabIDs.isEmpty ? nil : PausedTabs(session: session, tabIDs: pausedTabIDs)
    }

    func resume(_ paused: PausedTabs) {
        // A tab can move to another window, so resolve its stable ID afresh.
        for tab in tabs() where paused.tabIDs.contains(tab.id) {
            _ = execute(Self.resumeScript(session: paused.session), in: tab)
        }
    }

    private func tabs() -> [Tab] {
        elements(ofType: 0x6377696E, in: .null()).flatMap { window in // cwin
            elements(ofType: 0x43725462, in: window).compactMap { specifier in // CrTb
                guard let id = specifier.paramDescriptor(forKeyword: AEKeyword(keyAEKeyData))?.stringValue else {
                    return nil
                }
                return Tab(id: id, specifier: specifier)
            }
        }
    }

    private func elements(ofType type: OSType, in container: NSAppleEventDescriptor) -> [NSAppleEventDescriptor] {
        var all = OSType(kAEAll)
        // Chrome's Cocoa scripting resolver expects an absolute ordinal for “every window/tab”.
        guard let ordinal = NSAppleEventDescriptor(
            descriptorType: DescType(typeAbsoluteOrdinal), bytes: &all, length: MemoryLayout<OSType>.size
        ), let specifier = MediaApplication.objectSpecifier(
            type: type, form: OSType(formAbsolutePosition), data: ordinal, in: container
        ), let reply = application.get(specifier), reply.descriptorType == DescType(typeAEList) else { return [] }
        return (0..<reply.numberOfItems).compactMap { reply.atIndex($0 + 1) }
    }

    private func execute(_ script: String, in tab: Tab) -> NSAppleEventDescriptor? {
        // 'CrSuExJa' is Chrome's execute command, with JavaScript in the 'JvSc' parameter.
        let event = application.makeEvent(eventClass: 0x43725375, id: 0x45784A61)
        event.setParam(tab.specifier, forKeyword: AEKeyword(keyDirectObject))
        event.setParam(NSAppleEventDescriptor(string: script), forKeyword: 0x4A765363)
        return application.sendForReply(event)
    }

    static func pauseScript(session: UUID, deadline: Int64) -> String {
        #"""
        (() => {
            if (Date.now() > \#(deadline) || !['http:', 'https:', 'file:'].includes(location.protocol)) {
                return false;
            }
            const entries = [];
            const listeners = new AbortController();
            for (const element of document.querySelectorAll('audio, video')) {
                if (element.paused || element.ended || !element.currentSrc || element.srcObject) continue;
                const entry = { element, source: element.currentSrc, resumed: false };
                element.addEventListener('play', () => { entry.resumed = true; }, {
                    once: true, signal: listeners.signal
                });
                element.pause();
                entries.push(entry);
            }
            if (entries.length === 0) return false;
            globalThis['airtype-media-\#(session.uuidString)'] = {
                page: location.href.split('#')[0], entries, listeners
            };
            return true;
        })()
        """#
    }

    static func resumeScript(session: UUID) -> String {
        #"""
        (() => {
            const key = 'airtype-media-\#(session.uuidString)';
            const state = globalThis[key];
            if (!state) return;
            delete globalThis[key];
            state.listeners.abort();
            if (state.page !== location.href.split('#')[0]) return;

            for (const { element, source, resumed } of state.entries) {
                if (!resumed && element.isConnected && element.paused && !element.ended &&
                    element.currentSrc === source) {
                    // play() resumes the existing element without seeking.
                    element.play().catch(() => {});
                }
            }
        })()
        """#
    }
}
