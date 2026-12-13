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

    init() {
        refresh()
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            },
            nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func refresh() {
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
        videoDevices = vList

        let aDiscovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        audioDevices = aDiscovery.devices.map {
            CaptureAudioDeviceInfo(id: $0.uniqueID, name: $0.localizedName, modelID: $0.modelID)
        }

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
        log("Capture", "Refreshed devices: \(videoDevices.count) video (\(videoDevices.map(\.name).joined(separator: ", "))), \(audioDevices.count) audio")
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
