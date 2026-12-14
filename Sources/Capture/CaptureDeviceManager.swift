import Foundation
import AVFoundation
import CoreMedia
import Combine

struct CaptureVideoDeviceInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let manufacturer: String
    let modelID: String
    let isExternal: Bool
    let formats: [CaptureFormatMode]
}

struct CaptureAudioDeviceInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let modelID: String
}

struct CaptureFormatMode: Identifiable, Hashable {
    let id: String
    let width: Int
    let height: Int
    let maxFPS: Double
    let availableFPS: [Double]
    let pixelFormats: [OSType]

    var resolutionLabel: String { "\(width)×\(height)" }
    var summaryLabel: String {
        let fpsList = availableFPS.map { $0.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int($0))" : String(format: "%.2f", $0) }.joined(separator: "/")
        let fmts = pixelFormats.map(fourCCString).joined(separator: ", ")
        return "\(width)×\(height) @ \(fpsList) fps [\(fmts)]"
    }
}

/// Discovers connected UVC HDMI capture cards and matching USB audio devices, including hot-plug events.
@MainActor
final class CaptureDeviceManager: ObservableObject {
    @Published private(set) var videoDevices: [CaptureVideoDeviceInfo] = []
    @Published private(set) var audioDevices: [CaptureAudioDeviceInfo] = []

    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// Hot-plug notifications arrive in bursts (and some audio devices, e.g. Bluetooth or display audio, reconnect
    /// repeatedly). They are coalesced, and only real changes to the device lists are logged and published.
    static let debounceSeconds = 0.4
    private var pendingRefresh: Task<Void, Never>?
    private var pendingEvents: [String] = []
    private var quietEvents: [String: Int] = [:]
    private var quietSince = Date()
    private var hasRefreshed = false
    /// Number of device rescans so far (tests).
    private(set) var refreshCount = 0

    init() {
        refresh(reason: "startup")
        let nc = NotificationCenter.default
        func observe(_ name: Notification.Name, _ verb: String) -> NSObjectProtocol {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let dev = n.object as? AVCaptureDevice
                let label = dev.map { "\($0.localizedName) [\($0.hasMediaType(.video) ? "video" : "audio")]" } ?? "unknown device"
                Task { @MainActor [weak self] in self?.deviceEvent("\(verb) \(label)") }
            }
        }
        observers = [
            observe(AVCaptureDevice.wasConnectedNotification, "connected"),
            observe(AVCaptureDevice.wasDisconnectedNotification, "disconnected")
        ]
    }

    private func deviceEvent(_ event: String) {
        pendingEvents.append(event)
        pendingRefresh?.cancel()
        pendingRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.debounceSeconds * 1e9))
            guard !Task.isCancelled, let self else { return }
            let events = self.pendingEvents
            self.pendingEvents.removeAll()
            self.refresh(reason: events.joined(separator: ", "))
        }
    }

    /// Names added to / removed from a device list.
    nonisolated static func diff(old: [String], new: [String]) -> (added: [String], removed: [String]) {
        let o = Set(old), n = Set(new)
        return (new.filter { !o.contains($0) }, old.filter { !n.contains($0) })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func refresh(reason: String = "manual") {
        refreshCount += 1
        let videoTypes: [AVCaptureDevice.DeviceType] = [.external, .builtInWideAngleCamera, .continuityCamera]
        let vDiscovery = AVCaptureDevice.DiscoverySession(deviceTypes: videoTypes, mediaType: .video, position: .unspecified)
        var vList: [CaptureVideoDeviceInfo] = []
        for dev in vDiscovery.devices {
            let modes = Self.groupFormats(dev.formats)
            vList.append(CaptureVideoDeviceInfo(
                id: dev.uniqueID,
                name: dev.localizedName,
                manufacturer: dev.manufacturer,
                modelID: dev.modelID,
                isExternal: dev.deviceType == .external,
                formats: modes
            ))
        }
        // Prefer external UVC capture cards at the top.
        vList.sort { ($0.isExternal ? 0 : 1, $0.name) < ($1.isExternal ? 0 : 1, $1.name) }

        let aDiscovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        let aList = aDiscovery.devices.map {
            CaptureAudioDeviceInfo(id: $0.uniqueID, name: $0.localizedName, modelID: $0.modelID)
        }

        let vDiff = Self.diff(old: videoDevices.map(\.name), new: vList.map(\.name))
        let aDiff = Self.diff(old: audioDevices.map(\.name), new: aList.map(\.name))
        let changed = vList != videoDevices || aList != audioDevices
        if vList != videoDevices { videoDevices = vList }   // don't re-render the lobby for no-op refreshes
        if aList != audioDevices { audioDevices = aList }

        // Auto-select external capture card + matching audio device when settings are empty or disconnected.
        let settings = AppSettings.shared
        if settings.selectedVideoDeviceID.isEmpty || !videoDevices.contains(where: { $0.id == settings.selectedVideoDeviceID }) {
            if let preferred = videoDevices.first(where: { $0.isExternal }) ?? videoDevices.first {
                settings.selectedVideoDeviceID = preferred.id
            }
        }
        if settings.selectedAudioDeviceID.isEmpty || !audioDevices.contains(where: { $0.id == settings.selectedAudioDeviceID }) {
            if let vDev = videoDevices.first(where: { $0.id == settings.selectedVideoDeviceID }),
               let match = matchAudioDevice(for: vDev) {
                settings.selectedAudioDeviceID = match.id
            }
        }
        logRefresh(reason: reason, changed: changed, vDiff: vDiff, aDiff: aDiff)
    }

    private func logRefresh(reason: String, changed: Bool, vDiff: (added: [String], removed: [String]),
                            aDiff: (added: [String], removed: [String])) {
        let summary = "\(videoDevices.count) video (\(videoDevices.map(\.name).joined(separator: ", "))), "
            + "\(audioDevices.count) audio (\(audioDevices.map(\.name).joined(separator: ", ")))"
        if !hasRefreshed || reason == "manual" {
            hasRefreshed = true
            log("Capture", "Devices: \(summary)")
            return
        }
        if changed {
            var parts: [String] = []
            if !vDiff.added.isEmpty { parts.append("+video " + vDiff.added.joined(separator: ", ")) }
            if !vDiff.removed.isEmpty { parts.append("−video " + vDiff.removed.joined(separator: ", ")) }
            if !aDiff.added.isEmpty { parts.append("+audio " + aDiff.added.joined(separator: ", ")) }
            if !aDiff.removed.isEmpty { parts.append("−audio " + aDiff.removed.joined(separator: ", ")) }
            log("Capture", "Devices changed (\(parts.isEmpty ? "same names, new IDs/formats" : parts.joined(separator: "; "))) → \(summary)")
            return
        }
        // Notification without any change to what we list (a device that blipped, or one we don't list).
        // Log at most once a minute, with counts, instead of a line per event.
        quietEvents[reason, default: 0] += 1
        if Date().timeIntervalSince(quietSince) >= 60 {
            let list = quietEvents.sorted { $0.value > $1.value }.map { "\($0.key) ×\($0.value)" }.joined(separator: "; ")
            log("Capture", "Device notifications with no change in the last minute: \(list)")
            quietEvents.removeAll()
            quietSince = Date()
        }
    }

    func matchAudioDevice(for video: CaptureVideoDeviceInfo) -> CaptureAudioDeviceInfo? {
        if let exact = audioDevices.first(where: { $0.name.localizedCaseInsensitiveContains(video.name) || video.name.localizedCaseInsensitiveContains($0.name) }) {
            return exact
        }
        // Match USB VID/PID substring if present in modelID (e.g., "VendorID_11145 ProductID_21385" vs "2B89:5389").
        let tokens = video.name.split(separator: " ").map(String.init)
        for token in tokens where token.count >= 3 {
            if let hit = audioDevices.first(where: { $0.name.localizedCaseInsensitiveContains(token) }) {
                return hit
            }
        }
        return nil
    }

    func device(for id: String) -> CaptureVideoDeviceInfo? {
        videoDevices.first { $0.id == id } ?? videoDevices.first(where: \.isExternal) ?? videoDevices.first
    }

    private static func groupFormats(_ formats: [AVCaptureDevice.Format]) -> [CaptureFormatMode] {
        struct Key: Hashable { let w: Int; let h: Int }
        var map: [Key: (fps: Set<Double>, pix: [OSType])] = [:]
        for f in formats {
            let desc = f.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            let key = Key(w: Int(dims.width), h: Int(dims.height))
            var entry = map[key] ?? (Set<Double>(), [])
            for r in f.videoSupportedFrameRateRanges {
                entry.fps.insert((r.maxFrameRate * 100).rounded() / 100)
            }
            if !entry.pix.contains(sub) { entry.pix.append(sub) }
            map[key] = entry
        }
        return map.map { key, val in
            let sortedFPS = val.fps.sorted(by: >)
            return CaptureFormatMode(
                id: "\(key.w)x\(key.h)",
                width: key.w,
                height: key.h,
                maxFPS: sortedFPS.first ?? 30,
                availableFPS: sortedFPS,
                pixelFormats: val.pix
            )
        }
        .sorted { ($0.width * $0.height, $0.maxFPS) > ($1.width * $1.height, $1.maxFPS) }
    }
}
