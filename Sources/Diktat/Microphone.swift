import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

// Bluetooth microphones deliver pure digital silence while the headset switches
// mode. Sound on any channel means it is live, since AudioFeed records them all.
private final class SoundGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false

    func opens(on buffer: AVAudioPCMBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !open else { return false }
        open = (0..<Int(buffer.format.channelCount)).contains { buffer.carriesSound(onChannel: $0) }
        return open
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

// Holds the state needed by the AUHAL input callback. Released on the unit's
// serial queue only after AudioOutputUnitStop and AudioComponentInstanceDispose.
private final class RenderContext: @unchecked Sendable {
    let unit: AudioUnit
    let format: AVAudioFormat
    private let tap: AVAudioNodeTapBlock
    private let onError: @Sendable () -> Void
    private let reportedError = Once()

    init(unit: AudioUnit, format: AVAudioFormat, tap: @escaping AVAudioNodeTapBlock,
         onError: @escaping @Sendable () -> Void) {
        self.unit = unit
        self.format = format
        self.tap = tap
        self.onError = onError
    }

    func render(ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                timeStamp: UnsafePointer<AudioTimeStamp>,
                busNumber: UInt32,
                frameCount: UInt32) -> OSStatus {
        guard frameCount > 0 else { return noErr }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return kAudio_MemFullError
        }
        buffer.frameLength = frameCount
        let status = AudioUnitRender(unit, ioActionFlags, timeStamp, busNumber, frameCount, buffer.mutableAudioBufferList)
        guard status == noErr else {
            if reportedError.claim() { onError() }
            return status
        }
        let bytes = buffer.audioBufferList.pointee.mBuffers.mDataByteSize
        let rendered = bytes / UInt32(MemoryLayout<Float>.size)
        guard rendered > 0, rendered <= frameCount else { return noErr }
        buffer.frameLength = rendered
        let time = AVAudioTime(audioTimeStamp: timeStamp, sampleRate: format.sampleRate)
        tap(buffer, time)
        return noErr
    }
}

private let halInputCallback: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
    let context = Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue()
    return context.render(ioActionFlags: ioActionFlags, timeStamp: inTimeStamp,
                          busNumber: inBusNumber, frameCount: inNumberFrames)
}

private func makeFloatFormat(sampleRate: Double, channels: UInt32) -> AVAudioFormat? {
    guard sampleRate > 0, channels > 0 else { return nil }
    if channels <= 2 {
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                             channels: channels, interleaved: false)
    }
    guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) else {
        return nil
    }
    return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                         interleaved: false, channelLayout: layout)
}

// One input-only AUHAL unit and the serial queue that is the only place it is
// touched. Using AUHAL directly instead of AVAudioEngine avoids creating
// CADefaultDeviceAggregate, which stays alive for the life of the process and
// forces Bluetooth headsets into HFP whenever macOS makes them default input.
// Core Audio can also block while a headset switches mode; on this queue that
// stalls only this unit, never the app.
private final class CaptureUnit: @unchecked Sendable {
    private let queue = DispatchQueue(label: "no.franzvonderlippe.Diktat.microphone")
    // Touched only on the queue.
    private var unit: AudioUnit?
    private var device: InputDevice?
    private var format: AVAudioFormat?
    private var followsSystemDefault = false
    private var initialized = false
    private var started = false
    private var disposed = false
    private var renderFailed = false
    private var renderContext: Unmanaged<RenderContext>?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    // Runs work on the queue, or gives up after the limit so the caller can recover.
    func run<T: Sendable>(within seconds: Double, _ work: @escaping @Sendable (CaptureUnit) throws -> T) async throws -> T {
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                let result = Result { try work(self) }
                if once.claim() { continuation.resume(with: result) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if once.claim() {
                    continuation.resume(throwing: DiktatError(message: "Mikrofonen svarer ikke. Prøv igjen, eller velg en annen mikrofon i Innstillinger."))
                }
            }
        }
    }

    func openOnQueue(lastTry: Bool) throws -> (InputDevice, AVAudioFormat) {
        guard !disposed else { throw DiktatError(message: "Mikrofonen er ikke klar.") }
        let inputs = AudioDevices.inputs
        let wanted = lastTry ? AudioDevices.builtInMicrophone(in: inputs) : AudioDevices.chosen(from: inputs)
        guard let device = wanted ?? AudioDevices.systemDefault else {
            throw DiktatError(message: "Ingen tilgjengelig mikrofon.")
        }
        let followsDefault = !lastTry && AudioDevices.choice.isEmpty

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw DiktatError(message: "Ingen tilgjengelig mikrofon.")
        }
        var instance: AudioUnit?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance else {
            throw DiktatError(message: "Ingen tilgjengelig mikrofon.")
        }
        self.unit = unit

        var enableInput: UInt32 = 1
        var enableOutput: UInt32 = 0
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                   &enableInput, UInt32(MemoryLayout<UInt32>.size)) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                   &enableOutput, UInt32(MemoryLayout<UInt32>.size)) == noErr else {
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }

        var deviceID = device.id
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }

        var hardware = AudioStreamBasicDescription()
        var hardwareSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                   &hardware, &hardwareSize) == noErr,
              let format = makeFloatFormat(sampleRate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame) else {
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }

        var clientASBD = format.streamDescription.pointee
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                   &clientASBD, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr else {
            throw DiktatError(message: "Mikrofonens lydformat kan ikke konverteres.")
        }

        var maxFrames = max(AudioDevices.bufferFrameSize(device.id), 4096)
        _ = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                 &maxFrames, UInt32(MemoryLayout<UInt32>.size))

        self.device = device
        self.format = format
        self.followsSystemDefault = followsDefault
        return (device, format)
    }

    func startOnQueue(tap: @escaping AVAudioNodeTapBlock, onChanged: @escaping @Sendable () -> Void) throws {
        guard !disposed, let unit, let device, let format else {
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }
        let context = RenderContext(unit: unit, format: format, tap: tap) { [weak self] in
            self?.markRenderFailed(onChanged: onChanged)
        }
        let retained = Unmanaged.passRetained(context)
        var callback = AURenderCallbackStruct(inputProc: halInputCallback, inputProcRefCon: retained.toOpaque())
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                   &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr else {
            retained.release()
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }
        renderContext = retained

        guard AudioUnitInitialize(unit) == noErr else {
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }
        initialized = true

        guard AudioOutputUnitStart(unit) == noErr else {
            throw DiktatError(message: "Mikrofonen er ikke klar.")
        }
        started = true

        addListener(objectID: device.id, selector: kAudioDevicePropertyDeviceIsAlive,
                    scope: kAudioObjectPropertyScopeGlobal, onChanged: onChanged)
        addListener(objectID: device.id, selector: kAudioDevicePropertyNominalSampleRate,
                    scope: kAudioObjectPropertyScopeGlobal, onChanged: onChanged)
        addListener(objectID: device.id, selector: kAudioDevicePropertyStreamConfiguration,
                    scope: kAudioObjectPropertyScopeInput, onChanged: onChanged)
        if followsSystemDefault {
            addListener(objectID: AudioObjectID(kAudioObjectSystemObject),
                        selector: kAudioHardwarePropertyDefaultInputDevice,
                        scope: kAudioObjectPropertyScopeGlobal, onChanged: onChanged)
        }
    }

    func needsRebuildOnQueue() -> Bool {
        guard !disposed, started, !renderFailed, let unit, let device, let format else { return true }
        if followsSystemDefault, AudioDevices.systemDefault?.id != device.id { return true }
        if !AudioDevices.isAlive(device.id) { return true }
        if AudioDevices.nominalSampleRate(device.id) != format.sampleRate { return true }
        if AudioDevices.inputChannelCount(device.id) != format.channelCount { return true }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0,
                                &running, &size) == noErr, running == 0 {
            return true
        }
        return false
    }

    // Stops and disposes the unit once any in-flight work on the queue finishes.
    func teardown() {
        queue.async { [self] in
            cleanupOnQueue()
        }
    }

    private func markRenderFailed(onChanged: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !disposed else { return }
            renderFailed = true
            onChanged()
        }
    }

    private func addListener(objectID: AudioObjectID, selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope, onChanged: @escaping @Sendable () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.disposed else { return }
            onChanged()
        }
        if AudioObjectAddPropertyListenerBlock(objectID, &address, queue, block) == noErr {
            listeners.append((objectID, address, block))
        }
    }

    private func cleanupOnQueue() {
        guard !disposed else { return }
        disposed = true
        for (objectID, var address, block) in listeners {
            _ = AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block)
        }
        listeners.removeAll()
        if let unit {
            if started {
                _ = AudioOutputUnitStop(unit)
                started = false
            }
            if initialized {
                _ = AudioUnitUninitialize(unit)
                initialized = false
            }
            var empty = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
            _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                     &empty, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            _ = AudioComponentInstanceDispose(unit)
            self.unit = nil
        }
        renderContext?.release()
        renderContext = nil
    }
}

// The tap runs on the audio thread by design; AVFAudio just does not mark it Sendable.
private struct TapBox: @unchecked Sendable { let block: AVAudioNodeTapBlock }

// Owns the input for one recording. Rebuilds on a fresh unit if the active
// device disconnects, changes format, or follows a changing system default.
@MainActor
final class Microphone {
    private var capture: CaptureUnit?
    private var tap: AVAudioNodeTapBlock?
    private var onFailure: ((Error) -> Void)?
    private var restart: Task<Void, Never>?
    private var changes = 0
    // Which microphone is in use, and whether real sound has arrived from it yet.
    var onInput: ((InputDevice?, Bool) -> Void)?
    private var device: InputDevice?
    private var shownDevice: String?

    isolated deinit {
        capture?.teardown()
    }

    // Opens a capture unit on the chosen microphone and returns its format.
    func open() async throws -> AVAudioFormat {
        try await retrying { lastTry in try await openCapture(lastTry: lastTry) }
    }

    // A Bluetooth headset can need a few seconds to switch mode. Try again, and
    // on the last attempt use the Mac's own microphone rather than give up.
    private func retrying<T>(_ work: (_ lastTry: Bool) async throws -> T) async throws -> T {
        let attempts = 3
        for attempt in 1..<attempts {
            do { return try await work(false) } catch {}
            try await Task.sleep(for: .milliseconds(500 * attempt))
        }
        return try await work(true)
    }

    private func openCapture(lastTry: Bool) async throws -> AVAudioFormat {
        capture?.teardown()
        let unit = CaptureUnit()
        capture = unit
        do {
            let (device, format) = try await unit.run(within: 4) { capture in
                try capture.openOnQueue(lastTry: lastTry)
            }
            self.device = device
            return format
        } catch {
            unit.teardown()
            if capture === unit { capture = nil }
            throw error
        }
    }

    func start(tap: @escaping AVAudioNodeTapBlock, onFailure: @escaping (Error) -> Void) async throws {
        self.tap = tap
        self.onFailure = onFailure
        if let capture {
            do { try await run(on: capture); return } catch {}
        }
        try await connect()
    }

    private func connect() async throws {
        try await retrying { lastTry in
            guard tap != nil else { return }
            _ = try await openCapture(lastTry: lastTry)
            guard tap != nil, let capture else { return }
            try await run(on: capture)
        }
    }

    private func run(on unit: CaptureUnit) async throws {
        guard let tap else { throw DiktatError(message: "Ingen tilgjengelig mikrofon.") }
        let gate = SoundGate()
        let device = device
        // Keep the bars when the same microphone comes back; show its icon only for a new one.
        if device?.uid != shownDevice {
            shownDevice = device?.uid
            onInput?(device, false)
        }
        let heard: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.onInput?(device, true) }
        }
        let box = TapBox(block: Self.gated(tap, gate: gate, heard: heard))
        let changed: @Sendable () -> Void = { [weak self, weak unit] in
            let source = unit
            Task { @MainActor [weak self] in self?.scheduleRestart(for: source) }
        }
        do {
            try await unit.run(within: 4) { capture in
                try capture.startOnQueue(tap: box.block, onChanged: changed)
            }
        } catch {
            unit.teardown()
            if capture === unit { capture = nil }
            throw error
        }
    }

    // Built outside MainActor: the audio thread calls it, and an inherited
    // MainActor isolation would trap there (see AudioFeed.makeTap).
    private nonisolated static func gated(_ tap: @escaping AVAudioNodeTapBlock, gate: SoundGate,
                                          heard: @escaping @Sendable () -> Void) -> AVAudioNodeTapBlock {
        { buffer, time in
            if gate.opens(on: buffer) { heard() }
            tap(buffer, time)
        }
    }

    // Device changes arrive in bursts; rebuild once the route has settled. Only
    // the current unit counts, and a rebuild waits for the one before it.
    private func scheduleRestart(for source: CaptureUnit?) {
        guard let source, source === capture, tap != nil else { return }
        changes += 1
        let change = changes
        let previous = restart
        restart = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await previous?.value
            guard let self, self.changes == change else { return }
            await self.rebuildIfNeeded()
        }
    }

    private func rebuildIfNeeded() async {
        guard let capture, tap != nil else { return }
        let needsRebuild = (try? await capture.run(within: 2) { unit in unit.needsRebuildOnQueue() }) ?? true
        guard needsRebuild, self.capture === capture else { return }
        await rebuild()
    }

    private func rebuild() async {
        do { try await connect() } catch {
            guard tap != nil else { return }
            capture?.teardown()
            capture = nil
            tap = nil
            onFailure?(DiktatError(message: "Mikrofonen falt ut og kunne ikke startes igjen."))
        }
    }

    func stop() {
        restart?.cancel()
        restart = nil
        tap = nil
        capture?.teardown()
        capture = nil
    }
}
