import Foundation
import SwiftUI
import AVFoundation

enum SourceKind: String, Codable, Hashable {
    case uvcCard
    case simulator
    case videoFile
}

enum PixelFormatPreference: String, CaseIterable, Identifiable, Codable {
    case autoBestChroma
    case yuv422
    case yuv420
    var id: String { rawValue }
    var label: String {
        switch self {
        case .autoBestChroma: "Automatic (best colour detail)"
        case .yuv422: "4:2:2 (full colour detail)"
        case .yuv420: "4:2:0 (less USB bandwidth)"
        }
    }
}

enum ScalingMode: String, CaseIterable, Identifiable, Codable {
    case fit, zoom, stretch
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: "Fit"
        case .zoom: "Fill (crops the edges)"
        case .stretch: "Stretch"
        }
    }
}

enum DisplayRotation: Int, CaseIterable, Identifiable, Codable {
    case deg0 = 0, deg90 = 90, deg180 = 180, deg270 = 270
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .deg0: "None"
        case .deg90: "90° right"
        case .deg180: "180°"
        case .deg270: "90° left"
        }
    }
}

enum UpscalerMode: String, CaseIterable, Identifiable, Codable {
    case off, metalFXSpatial, fsr1, nvidiaNIS, videoToolboxPlusMetalFX
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off (plain scaling)"
        case .metalFXSpatial: "MetalFX"
        case .fsr1: "AMD FSR 1"
        case .nvidiaNIS: "NVIDIA NIS (recommended)"
        case .videoToolboxPlusMetalFX: "Apple ML + MetalFX (for 720p)"
        }
    }
}

enum FrameGenEngineMode: String, CaseIterable, Identifiable, Codable {
    case off
    case autoSmart
    case appleML
    case metalOpticalFlowQuality
    case fastMetalOpticalFlow
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .autoSmart: "Automatic (recommended)"
        case .appleML: "Apple ML (up to 1080p)"
        case .metalOpticalFlowQuality: "Optical flow, quality"
        case .fastMetalOpticalFlow: "Optical flow, fast"
        }
    }
    var shortLabel: String {
        switch self {
        case .off: "Off"
        case .autoSmart: "Auto"
        case .appleML: "Apple ML"
        case .metalOpticalFlowQuality: "Optical Flow"
        case .fastMetalOpticalFlow: "Fast Flow"
        }
    }
}

enum FrameGenTargetMode: String, CaseIterable, Identifiable, Codable {
    case thirtyFPSOnly
    case alwaysDouble
    var id: String { rawValue }
    var label: String {
        switch self {
        case .thirtyFPSOnly: "30 fps games only (recommended)"
        case .alwaysDouble: "Everything, 60 fps to 120 too"
        }
    }
}

enum VideoRange: String, CaseIterable, Identifiable, Codable {
    case auto, limited, full
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Automatic"
        case .limited: "Limited (TV, Xbox \"Standard\")"
        case .full: "Full (PC RGB)"
        }
    }
}

enum EDRExpansion: String, CaseIterable, Identifiable, Codable {
    case off, subtle, medium, strong
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off (SDR)"
        case .subtle: "Subtle"
        case .medium: "Medium"
        case .strong: "Strong"
        }
    }
    var peak: Float {
        switch self {
        case .off: 1.0
        case .subtle: 1.5
        case .medium: 2.5
        case .strong: 4.0
        }
    }
}

enum LUTPreset: String, CaseIterable, Identifiable, Codable {
    case none
    case viceWarmth
    case filmicContrast
    case vividHDR
    case deepOLED
    case customFile
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: "Original"
        case .viceWarmth: "Warm"
        case .filmicContrast: "Film"
        case .vividHDR: "Vivid"
        case .deepOLED: "Deep blacks"
        case .customFile: "Custom .cube file"
        }
    }
}

enum RecordingCodec: String, CaseIterable, Identifiable, Codable {
    case hevc
    case h264
    case proRes422
    case proRes422HQ
    var id: String { rawValue }
    var label: String {
        switch self {
        case .hevc: "HEVC (small files)"
        case .h264: "H.264 (plays anywhere)"
        case .proRes422: "ProRes 422 (for editing)"
        case .proRes422HQ: "ProRes 422 HQ (reference, about 3.3 GB a minute)"
        }
    }
    var isProRes: Bool { self == .proRes422 || self == .proRes422HQ }
    var avCodec: AVVideoCodecType {
        switch self {
        case .hevc: .hevc
        case .h264: .h264
        case .proRes422: .proRes422
        case .proRes422HQ: .proRes422HQ
        }
    }
}

enum SimulatorProfile: String, CaseIterable, Identifiable, Codable {
    case gta30In60_1080p
    case native1440p30
    case native1080p60
    case crisp720p30
    var id: String { rawValue }
    var label: String {
        switch self {
        case .gta30In60_1080p: "1080p60 HDMI (30 fps Game Repeat)"
        case .native1440p30: "1440p30 Native (QHD Fidelity)"
        case .native1080p60: "1080p60 Native (Performance)"
        case .crisp720p30: "720p30 (Test VT ML + MetalFX)"
        }
    }
    var resolution: (width: Int, height: Int) {
        switch self {
        case .gta30In60_1080p, .native1080p60: (1920, 1080)
        case .native1440p30: (2560, 1440)
        case .crisp720p30: (1280, 720)
        }
    }
    var captureFPS: Double {
        switch self {
        case .gta30In60_1080p, .native1440p30: self == .gta30In60_1080p ? 60 : 30
        case .native1080p60: 60
        case .crisp720p30: 30
        }
    }
    var gameFPS: Double {
        switch self {
        case .gta30In60_1080p, .native1440p30, .crisp720p30: 30
        case .native1080p60: 60
        }
    }
}

/// The three ways to play, in plain words. Each sets how motion is handled; picture settings are separate.
enum PlayMode: String, CaseIterable, Identifiable {
    case fastest, balanced, smoothest
    var id: String { rawValue }
    var title: String {
        switch self {
        case .fastest: "Fastest"
        case .balanced: "Balanced"
        case .smoothest: "Smoothest"
        }
    }
    /// One line for the mode cards.
    var tagline: String {
        switch self {
        case .fastest: "Lowest delay"
        case .balanced: "30 fps games doubled to 60"
        case .smoothest: "Even pacing, a bit more delay"
        }
    }
    /// Longer help, from the live measurements in docs/PLAN.md.
    var detail: String {
        switch self {
        case .fastest: "No extra frames. About 20–30 ms from capture to screen."
        case .balanced: "Adds a frame between each pair in 30 fps games; menus and 60 fps games pass straight through. About 55–60 ms while it's adding frames."
        case .smoothest: "Like Balanced, and shows every frame for exactly the same time. Adds up to a frame of delay."
        }
    }
    /// What the mode sets. Fastest leaves the frame-gen target alone (it doesn't apply with frame gen off).
    var motion: MotionSettings {
        switch self {
        case .fastest: MotionSettings(frameGen: .off, target: .thirtyFPSOnly, pacing: false, drawOnArrival: true)
        case .balanced: MotionSettings(frameGen: .autoSmart, target: .thirtyFPSOnly, pacing: false, drawOnArrival: true)
        case .smoothest: MotionSettings(frameGen: .autoSmart, target: .thirtyFPSOnly, pacing: true, drawOnArrival: true)
        }
    }

    static func matching(_ m: MotionSettings) -> PlayMode? {
        guard m.drawOnArrival else { return nil }
        if m.frameGen == .off { return m.pacing ? nil : .fastest }
        return allCases.first { $0.motion == m }
    }

    var symbol: String {
        switch self {
        case .fastest: "bolt"
        case .balanced: "circle.lefthalf.filled"
        case .smoothest: "water.waves"
        }
    }
}

struct MotionSettings: Equatable {
    var frameGen: FrameGenEngineMode
    var target: FrameGenTargetMode
    var pacing: Bool
    var drawOnArrival: Bool
}

/// Persistent user settings backed by UserDefaults.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    // Capture device preferences
    @AppStorage("selectedVideoDeviceID") var selectedVideoDeviceID = ""
    @AppStorage("selectedAudioDeviceID") var selectedAudioDeviceID = ""
    @AppStorage("preferredWidth") var preferredWidth = 1920
    @AppStorage("preferredHeight") var preferredHeight = 1080
    @AppStorage("preferredFPS") var preferredFPS = 60.0
    @AppStorage("pixelFormatPreference") var pixelFormatPreference: PixelFormatPreference = .autoBestChroma
    @AppStorage("simulatorProfile") var simulatorProfile: SimulatorProfile = .gta30In60_1080p
    @AppStorage("lastVideoFilePath") var lastVideoFilePath = ""

    // Picture & Upscaling
    @AppStorage("upscaler") var upscaler: UpscalerMode = .nvidiaNIS
    @AppStorage("scaling") var scaling: ScalingMode = .fit
    @AppStorage("rotation") var rotation: DisplayRotation = .deg0
    @AppStorage("overscanPercent") var overscanPercent: Double = 0.0
    @AppStorage("videoRange") var videoRange: VideoRange = .auto
    @AppStorage("chromaUpsampling") var chromaUpsampling = true
    @AppStorage("deband") var deband = true
    @AppStorage("sharpness") var sharpness = 5
    @AppStorage("ambientBars") var ambientBars = true
    @AppStorage("edrExpansion") var edrExpansion: EDRExpansion = .off

    // Color Grading / LUTs & Split Comparison
    @AppStorage("lutPreset") var lutPreset: LUTPreset = .none
    @AppStorage("lutIntensity") var lutIntensity: Double = 1.0
    @AppStorage("customLUTPath") var customLUTPath = ""
    @AppStorage("splitScreenEnabled") var splitScreenEnabled = false
    @AppStorage("splitScreenPosition") var splitScreenPosition: Double = 0.5

    // Frame Generation & Pacing
    @AppStorage("frameGenMode") var frameGenMode: FrameGenEngineMode = .autoSmart
    @AppStorage("frameGenTarget") var frameGenTarget: FrameGenTargetMode = .thirtyFPSOnly
    @AppStorage("drawOnArrival") var drawOnArrival = true
    @AppStorage("framePacing") var framePacing = false

    // Diagnostics & Reference Captures
    @AppStorage("diagnosticsEnabled") var diagnosticsEnabled = true
    @AppStorage("diagnosticsSnapshotIntervalSec") var diagnosticsSnapshotIntervalSec: Double = 30.0
    @AppStorage("diagnosticsMaxSnapshots") var diagnosticsMaxSnapshots = 12

    // Audio & Lip-Sync
    @AppStorage("audioEnabled") var audioEnabled = true
    @AppStorage("audioMuted") var audioMuted = false
    @AppStorage("audioVolume") var audioVolume: Double = 1.0
    @AppStorage("audioDelayMs") var audioDelayMs: Double = 0.0
    /// Automatic lip-sync: delay audio by the measured video latency minus the speaker latency. `audioTrimMs` is a
    /// manual correction on top (e.g. if the capture card itself sends audio early or late).
    @AppStorage("audioSyncAuto") var audioSyncAuto = true
    @AppStorage("audioTrimMs") var audioTrimMs: Double = 0.0

    // Window & HUD
    @AppStorage("startFullscreen") var startFullscreen = false
    /// Fullscreen only: switch the display to an exact multiple of the video rate (e.g. 75 Hz → 60 Hz) so every frame
    /// is shown for the same time. Reverted when leaving fullscreen, closing the viewer, or quitting.
    @AppStorage("matchDisplayRefresh") var matchDisplayRefresh = true
    /// The diagnostics overlay is for troubleshooting; the viewer starts with just the picture.
    @AppStorage("showStats") var showStats = false
    /// Stats as the full diagnostics overlay instead of the one-line summary.
    @AppStorage("detailedStats") var detailedStats = false
    @AppStorage("recordingCodec") var recordingCodec: RecordingCodec = .hevc
    @AppStorage("recordProcessedOutput") var recordProcessedOutput = true

    var motion: MotionSettings {
        MotionSettings(frameGen: frameGenMode, target: frameGenTarget, pacing: framePacing, drawOnArrival: drawOnArrival)
    }

    /// The play mode the motion settings match, or nil if they've been set by hand in Settings.
    var playMode: PlayMode? { PlayMode.matching(motion) }

    func apply(_ mode: PlayMode) {
        let m = mode.motion
        frameGenMode = m.frameGen
        frameGenTarget = m.target
        framePacing = m.pacing
        drawOnArrival = m.drawOnArrival
    }
}
