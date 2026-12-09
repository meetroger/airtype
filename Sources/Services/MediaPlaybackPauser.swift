import AppKit
import CoreServices
import os

/// Pauses supported running players and resumes only playback AirType interrupted.
@MainActor
final class MediaPlaybackPauser {
    private let commands = PlaybackCommands()
    private var pendingPause: PauseRequest?

    func pause() {
        let request = PauseRequest()
        pendingPause = request

        let bundleIDs = ["com.apple.Music", "com.spotify.client", ChromeMediaPlayback.bundleID]
        for bundleID in bundleIDs {
            for runningApp in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
                let application = MediaApplication(runningApp: runningApp)
                Task { [weak self] in
                    // The permission prompt can outlast a dictation. It runs outside the command queue.
                    let allowed = await Task.detached { application.requestAccess() }.value
                    guard allowed, let self, self.pendingPause === request else { return }
                    self.commands.pause(application, bundleID: bundleID, request: request)
                }
            }
        }
    }

    func resume(completion: @escaping @MainActor @Sendable () -> Void) {
        pendingPause?.cancel()
        pendingPause = nil
        commands.resume(completion: completion)
    }

    func shutDown() {
        pendingPause?.cancel()
        pendingPause = nil
        commands.shutDown()
    }

    private struct Player {
        let application: MediaApplication
        let eventClass: AEEventClass

        private var playbackState: OSType? {
            // 'pPlS' is the player state property in the Music and Spotify scripting dictionaries.
            guard let specifier = MediaApplication.objectSpecifier(
                type: OSType(typeProperty), form: OSType(formPropertyID),
                data: NSAppleEventDescriptor(typeCode: 0x70506C53)
            ) else { return nil }
            return application.get(specifier)?.enumCodeValue
        }

        func pause() -> Bool {
            guard playbackState == 0x6B505350 else { return false } // kPSP (playing)
            let event = application.makeEvent(eventClass: eventClass, id: 0x50617573) // Paus
            return application.send(event) != nil
        }

        func resume() {
            guard playbackState == 0x6B505370 else { return } // kPSp (paused)
            let event = application.makeEvent(eventClass: eventClass, id: 0x506C6179) // Play
            _ = application.send(event)
        }
    }

    private final class PauseRequest: Sendable {
        private let cancelled = OSAllocatedUnfairLock(initialState: false)

        var isCancelled: Bool { cancelled.withLock { $0 } }

        func cancel() {
            cancelled.withLock { $0 = true }
        }
    }

    /// Confines playback state and Apple Event descriptors to one serial queue.
    private final class PlaybackCommands: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.airtype.media-playback", qos: .userInitiated)
        private var resumeActions: [() -> Void] = []

        func pause(_ application: MediaApplication, bundleID: String, request: PauseRequest) {
            queue.async {
                guard !request.isCancelled else { return }
                if bundleID == ChromeMediaPlayback.bundleID {
                    let browser = ChromeMediaPlayback(application: application)
                    let pausedTabs = browser.pause(isCancelled: { request.isCancelled })
                    if let pausedTabs {
                        self.resumeActions.append { browser.resume(pausedTabs) }
                    }
                    return
                }

                // Music uses 'hook' and Spotify uses 'spfy' for the same Play/Paus commands.
                let player = Player(application: application, eventClass: bundleID == "com.apple.Music" ? 0x686F6F6B : 0x73706679)
                if player.pause() {
                    self.resumeActions.append { player.resume() }
                }
            }
        }

        func resume(completion: @escaping @MainActor @Sendable () -> Void) {
            queue.async {
                self.resumePlayers()
                DispatchQueue.main.async { completion() }
            }
        }

        func shutDown() {
            queue.sync { resumePlayers() }
        }

        private func resumePlayers() {
            for resume in resumeActions { resume() }
            resumeActions.removeAll()
        }
    }
}

/// Sends Apple Events to an existing process without launching or focusing it.
struct MediaApplication: Sendable {
    let runningApp: NSRunningApplication

    private var target: NSAppleEventDescriptor {
        NSAppleEventDescriptor(processIdentifier: runningApp.processIdentifier)
    }

    func requestAccess() -> Bool {
        guard !runningApp.isTerminated else { return false }
        let target = target
        guard let address = target.aeDesc else { return false }
        return withExtendedLifetime(target) {
            AEDeterminePermissionToAutomateTarget(
                address, AEEventClass(typeWildCard), AEEventID(typeWildCard), true
            ) == noErr
        }
    }

    func get(_ specifier: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let event = makeEvent(eventClass: AEEventClass(kAECoreSuite), id: AEEventID(kAEGetData))
        event.setParam(specifier, forKeyword: AEKeyword(keyDirectObject))
        return send(event)?.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
    }

    func makeEvent(eventClass: AEEventClass, id: AEEventID) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: eventClass, eventID: id, targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
    }

    func send(_ event: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        guard let reply = sendForReply(event),
              (reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 else {
            return nil
        }
        return reply
    }

    func sendForReply(_ event: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        guard !runningApp.isTerminated else { return nil }
        return try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 0.5)
    }

    static func objectSpecifier(
        type: OSType, form: OSType, data: NSAppleEventDescriptor,
        in container: NSAppleEventDescriptor = .null()
    ) -> NSAppleEventDescriptor? {
        let specifier = NSAppleEventDescriptor.record()
        specifier.setParam(NSAppleEventDescriptor(typeCode: type), forKeyword: AEKeyword(keyAEDesiredClass))
        specifier.setParam(container, forKeyword: AEKeyword(keyAEContainer))
        specifier.setParam(NSAppleEventDescriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        specifier.setParam(data, forKeyword: AEKeyword(keyAEKeyData))
        return specifier.coerce(toDescriptorType: DescType(typeObjectSpecifier))
    }
}
