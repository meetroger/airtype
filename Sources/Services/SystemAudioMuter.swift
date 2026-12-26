import AudioToolbox
import CoreAudio
import Foundation

/// Silences the current output and restores its previous mute state and volume.
@MainActor
final class SystemAudioMuter {
    private enum SavedState {
        case mute(OutputProperty<UInt32>, previous: UInt32)
        case volume(OutputProperty<Float32>, previous: Float32)
    }

    private struct Fade {
        let volume: OutputProperty<Float32>
        let target: Float32
        var lastValue: Float32
    }

    private var savedState: SavedState?
    private var fade: Fade?
    private var fadeTask: Task<Void, Never>?

    func mute() {
        guard savedState == nil, let device = Self.defaultOutputDevice() else { return }

        // Carry over the original level if another dictation interrupts the fade.
        if let fade, fade.volume.device == device, fade.volume.read() == fade.lastValue,
           fade.volume.write(0) {
            stopFade(restoreVolume: false)
            savedState = .volume(fade.volume, previous: fade.target)
            return
        }
        stopFade(restoreVolume: true)

        let mute = OutputProperty<UInt32>(device: device, selector: kAudioDevicePropertyMute)
        if mute.isSettable, let previous = mute.read(), mute.write(1) {
            savedState = .mute(mute, previous: previous)
        } else if let (volume, previous) = Self.writableVolume(for: device), volume.write(0) {
            savedState = .volume(volume, previous: previous)
        } else {
            debugLog("Default output device has no writable mute or volume control")
        }
    }

    func restore(fadeIn: Bool = true) {
        if !fadeIn { stopFade(restoreVolume: true) }
        guard let savedState else { return }
        self.savedState = nil

        switch savedState {
        case .mute(let mute, let previous):
            // Set a silent level before unmuting the device to avoid an audible jump.
            if fadeIn, previous == 0, mute.read() == 1,
               let (volume, level) = Self.writableVolume(for: mute.device), level > 0, volume.write(0) {
                if mute.write(previous) {
                    startFade(volume: volume, target: level)
                } else {
                    _ = volume.write(level)
                }
            } else {
                _ = mute.write(previous)
            }
        case .volume(let volume, let previous):
            if fadeIn, previous > 0, volume.read() == 0 {
                startFade(volume: volume, target: previous)
            } else {
                _ = volume.write(previous)
            }
        }
    }

    private func startFade(volume: OutputProperty<Float32>, target: Float32) {
        guard let level = volume.read() else {
            _ = volume.write(target)
            return
        }
        fade = Fade(volume: volume, target: target, lastValue: level)
        fadeTask = Task { [weak self] in
            let start = ContinuousClock.now
            let steps = 10
            for step in 1...steps {
                try? await Task.sleep(until: start + .milliseconds(step * 25), clock: .continuous)
                guard !Task.isCancelled, let self, var fade = self.fade else { return }
                // Respect volume changes made by the user during the fade.
                guard fade.volume.read() == fade.lastValue else {
                    self.stopFade(restoreVolume: false)
                    return
                }
                guard fade.volume.write(target * Float32(step) / Float32(steps)),
                      let actualLevel = fade.volume.read() else {
                    self.stopFade(restoreVolume: true)
                    return
                }
                // Hardware may quantize the volume to the device's supported steps.
                fade.lastValue = actualLevel
                self.fade = fade
            }
            self?.stopFade(restoreVolume: false)
        }
    }

    private func stopFade(restoreVolume: Bool) {
        fadeTask?.cancel()
        fadeTask = nil
        if restoreVolume, let fade, fade.volume.read() == fade.lastValue {
            _ = fade.volume.write(fade.target)
        }
        fade = nil
    }

    private static func writableVolume(for device: AudioDeviceID) -> (OutputProperty<Float32>, Float32)? {
        // Virtual volume also covers devices with per-channel controls.
        for selector in [kAudioDevicePropertyVolumeScalar, kAudioHardwareServiceDeviceProperty_VirtualMainVolume] {
            let volume = OutputProperty<Float32>(device: device, selector: selector)
            if volume.isSettable, let level = volume.read() {
                return (volume, level)
            }
        }
        return nil
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private struct OutputProperty<Value> {
        let device: AudioDeviceID
        let selector: AudioObjectPropertySelector

        private var address: AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
        }

        var isSettable: Bool {
            var address = address
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
        }

        func read() -> Value? {
            var address = address
            let value = UnsafeMutablePointer<Value>.allocate(capacity: 1)
            defer { value.deallocate() }
            var size = UInt32(MemoryLayout<Value>.size)
            let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, value)
            return status == noErr ? value.pointee : nil
        }

        func write(_ value: Value) -> Bool {
            var address = address
            var value = value
            let size = UInt32(MemoryLayout<Value>.size)
            return withUnsafePointer(to: &value) { pointer in
                AudioObjectSetPropertyData(device, &address, 0, nil, size, pointer) == noErr
            }
        }
    }
}
