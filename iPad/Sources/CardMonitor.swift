import AVFoundation
import Combine

/// Camera and microphone access: iPadOS treats a capture card's picture as a camera and its sound as a microphone.
enum CaptureAccess {
    static func request(_ type: AVMediaType) async -> Bool {
        if type == .audio {
            if AVAudioApplication.shared.recordPermission == .granted { return true }
            return await AVAudioApplication.requestRecordPermission()
        }
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }

    static var video: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }
    static var isUndecided: Bool { video == .notDetermined || AVAudioApplication.shared.recordPermission == .undetermined }
}

/// The capture card plugged into the iPad, if any. The iPad's own cameras are never listed.
@MainActor
final class CardMonitor: ObservableObject {
    nonisolated static let deviceTypes: [AVCaptureDevice.DeviceType] = [.external]

    struct Card: Equatable {
        let id: String
        let name: String
        /// Frame sizes with the rates the card offers at each, largest first.
        let modes: [Mode]
    }
    struct Mode: Equatable, Identifiable {
        let width: Int, height: Int
        let rates: [Double]
        var id: String { "\(width)x\(height)" }
        var label: String { "\(width) × \(height)" }
    }

    @Published private(set) var card: Card?

    private var observers: [NSObjectProtocol] = []
    private var refreshTask: Task<Void, Never>?

    init() {
        refresh()
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let device = n.object as? AVCaptureDevice
                log("Capture", "\(name == AVCaptureDevice.wasConnectedNotification ? "Connected" : "Disconnected"): \(device?.localizedName ?? "unknown device")")
                MainActor.assumeIsolated { self?.refreshSoon() }
            })
        }
    }

    /// Connecting raises several notifications in a row; settle before looking.
    private func refreshSoon() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { self?.refresh() }
        }
    }

    func refresh() {
        let device = AVCaptureDevice.DiscoverySession(deviceTypes: Self.deviceTypes, mediaType: .video, position: .unspecified).devices.first
        let found = device.map { Card(id: $0.uniqueID, name: $0.localizedName, modes: Self.modes(of: $0)) }
        guard found != card else { return }
        card = found
        if let found { AppSettings.shared.selectedVideoDeviceID = found.id }
        log("Capture", found.map { "Capture card: \($0.name), \($0.modes.count) sizes" } ?? "No capture card")
    }

    private static func modes(of device: AVCaptureDevice) -> [Mode] {
        var rates: [String: (Int, Int, Set<Double>)] = [:]
        for f in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let key = "\(d.width)x\(d.height)"
            var entry = rates[key] ?? (Int(d.width), Int(d.height), [])
            for r in f.videoSupportedFrameRateRanges { entry.2.insert(r.maxFrameRate.rounded()) }
            rates[key] = entry
        }
        return rates.values.map { Mode(width: $0.0, height: $0.1, rates: $0.2.sorted(by: >)) }
            .sorted { ($0.width * $0.height, $0.rates.first ?? 0) > ($1.width * $1.height, $1.rates.first ?? 0) }
    }
}
