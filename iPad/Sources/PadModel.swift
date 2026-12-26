import Combine
import SwiftUI
import UIKit

/// What the app is showing: the home screen, or a viewer for the card, a recording or a test pattern.
@MainActor
final class PadModel: ObservableObject {
    let monitor = CardMonitor()
    @Published private(set) var session: ViewerSession?
    /// Shown on the home screen after the card is pulled out mid-game.
    @Published var notice: String?

    private var cancellables: Set<AnyCancellable> = []
    /// The card the user closed the viewer on; it isn't started again until it's been unplugged.
    private var closedCardID: String?

    init() {
        PadDefaults.register()
        UIDevice.current.isBatteryMonitoringEnabled = true
        log("App", "CastLight for iPad started on \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        // Compile the shaders now so the picture is there as soon as the card is.
        DispatchQueue.global(qos: .userInitiated).async {
            if let device = MTLCreateSystemDefaultDevice() { _ = try? MetalVideoRenderer.loadLibrary(device) }
        }
        monitor.$card
            .removeDuplicates()
            .sink { [weak self] card in self?.cardChanged(card) }
            .store(in: &cancellables)
        PadAutomation.run(with: self)
    }

    private func cardChanged(_ card: CardMonitor.Card?) {
        if let card {
            notice = nil
            guard closedCardID != card.id, session?.target.kind != .uvcCard, !PadAutomation.isActive else { return }
            play(card)
        } else {
            closedCardID = nil
            if session?.target.kind == .uvcCard {
                end()
                notice = "The capture card was unplugged."
            }
        }
    }

    func play(_ card: CardMonitor.Card) {
        closedCardID = nil
        open(ViewerLaunchTarget(kind: .uvcCard, title: card.name, deviceID: card.id))
    }

    func playFile(_ url: URL) {
        open(ViewerLaunchTarget(kind: .videoFile, title: url.deletingPathExtension().lastPathComponent, videoFilePath: url.path))
    }

    func playTestPattern(_ profile: SimulatorProfile = .gta30In60_1080p) {
        open(ViewerLaunchTarget(kind: .simulator, title: "Test pattern", simulatorProfile: profile))
    }

    func open(_ target: ViewerLaunchTarget) {
        end()
        notice = nil
        let next = ViewerSession(target: target)
        session = next
        next.start()
        // Playing on a controller never touches the iPad, so without this the screen would lock mid-game.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    /// The user closed the viewer.
    func close() {
        if session?.target.kind == .uvcCard { closedCardID = monitor.card?.id }
        end()
    }

    private func end() {
        session?.stop()
        session = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            // A few seconds to finish writing a recording before iPadOS suspends the app.
            let task = UIApplication.shared.beginBackgroundTask(withName: "Finish recording")
            session?.setForeground(false)
            Task {
                try? await Task.sleep(for: .seconds(4))
                UIApplication.shared.endBackgroundTask(task)
            }
        case .active:
            monitor.refresh()
            session?.setForeground(true)
        default:
            break
        }
    }
}

/// Starting values that suit the iPad where they differ from the Mac's. Anything the user changes wins.
enum PadDefaults {
    static func register() {
        UserDefaults.standard.register(defaults: [
            "matchDisplayRefresh": false,
        ])
    }
}
