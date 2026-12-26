import Foundation

/// What a viewer window shows. Its identity is the source (capture card, file or simulator profile), not the launch:
/// SwiftUI's `openWindow(value:)` brings an existing window with an equal value to the front instead of opening a
/// second one, so clicking "Launch" twice (or two clicks racing) focuses the one viewer.
struct ViewerLaunchTarget: Hashable, Codable, Identifiable {
    let id: String
    let kind: SourceKind
    let title: String
    let deviceID: String?
    let videoFilePath: String?
    let simulatorProfile: SimulatorProfile?

    init(kind: SourceKind, title: String, deviceID: String? = nil, videoFilePath: String? = nil, simulatorProfile: SimulatorProfile? = nil) {
        self.id = Self.sourceKey(kind: kind, deviceID: deviceID, videoFilePath: videoFilePath, simulatorProfile: simulatorProfile)
        self.kind = kind
        self.title = title
        self.deviceID = deviceID
        self.videoFilePath = videoFilePath
        self.simulatorProfile = simulatorProfile
    }

    static func sourceKey(kind: SourceKind, deviceID: String?, videoFilePath: String?, simulatorProfile: SimulatorProfile?) -> String {
        switch kind {
        case .uvcCard: return "uvc:" + (deviceID ?? "")
        case .videoFile: return "file:" + (videoFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? "")
        case .simulator: return "sim:" + (simulatorProfile?.rawValue ?? "")
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Second line of defence against duplicate viewers: one live viewer per source. A capture card can only feed one
/// session anyway; a second window on it would fight the first for the device.
@MainActor
enum ViewerRegistry {
    private static var open: Set<String> = []

    /// True if the caller now owns the source; false if another viewer already shows it.
    static func claim(_ id: String) -> Bool { open.insert(id).inserted }
    static func release(_ id: String) { open.remove(id) }
    static func isOpen(_ id: String) -> Bool { open.contains(id) }
}
