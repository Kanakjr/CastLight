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
        case .autoBestChroma: "Auto (4:2:2 YUY2 best chroma)"
        case .yuv422: "4:2:2 Uncompressed (yuvs)"
        case .yuv420: "4:2:0 Bi-Planar (420v, lowest USB bandwidth)"
        }
    }
}

enum ScalingMode: String, CaseIterable, Identifiable, Codable {
    case fit, zoom, stretch
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: "Fit (letterbox)"
        case .zoom: "Zoom (fill, crop)"
        case .stretch: "Stretch"
        }
    }
}

enum DisplayRotation: Int, CaseIterable, Identifiable, Codable {
    case deg0 = 0, deg90 = 90, deg180 = 180, deg270 = 270
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .deg0: "0° (Landscape)"
        case .deg90: "90° (TATE Right)"
        case .deg180: "180° (Inverted)"
        case .deg270: "270° (TATE Left)"
        }
    }
}

enum UpscalerMode: String, CaseIterable, Identifiable, Codable {
    case off, metalFXSpatial, fsr1, nvidiaNIS, videoToolboxPlusMetalFX
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off (Bilinear)"
        case .metalFXSpatial: "MetalFX Spatial"
        case .fsr1: "AMD FSR 1.0 EASU + CAS"
        case .nvidiaNIS: "NVIDIA NIS (Directional)"
        case .videoToolboxPlusMetalFX: "VideoToolbox ML + MetalFX"
        }
    }
}

enum UpscaleQuickPreset: String, CaseIterable, Identifiable {
    case nisBalanced
    case nisCrisp
    case metalFXSpatial
    case fsr1Sharp
    case vtML
    case offRaw

    var id: String { rawValue }
    var title: String {
        switch self {
        case .nisBalanced: "NVIDIA NIS 5"
        case .nisCrisp: "NVIDIA NIS 8"
        case .metalFXSpatial: "MetalFX Spatial"
        case .fsr1Sharp: "AMD FSR 1.0"
        case .vtML: "VT ML + MetalFX"
        case .offRaw: "Off (Raw 1080p)"
        }
    }
    var subtitle: String {
        switch self {
        case .nisBalanced: "Best text & clean walls"
        case .nisCrisp: "Max edge pop (~2.4 ms)"
        case .metalFXSpatial: "Gritty micro-detail"
        case .fsr1Sharp: "Ringing-free CAS 9"
        case .vtML: "For ≤720p sources"
        case .offRaw: "Bilinear baseline"
        }
    }
    var upscaler: UpscalerMode {
        switch self {
        case .nisBalanced, .nisCrisp: .nvidiaNIS
        case .metalFXSpatial: .metalFXSpatial
        case .fsr1Sharp: .fsr1
        case .vtML: .videoToolboxPlusMetalFX
        case .offRaw: .off
        }
    }
    var sharpness: Int {
        switch self {
        case .nisBalanced: 5
        case .nisCrisp: 8
        case .metalFXSpatial: 5
        case .fsr1Sharp: 9
        case .vtML: 6
        case .offRaw: 0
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
        case .off: "Off (Lowest Latency)"
        case .autoSmart: "Auto (Apple ML ≤1080p, Optical Flow >1080p)"
        case .appleML: "Apple ML (VideoToolbox Low-Latency)"
        case .metalOpticalFlowQuality: "Metal Optical Flow (Quality + MetalFX)"
        case .fastMetalOpticalFlow: "Fast GPU Optical Flow (60→120 / Low Lag)"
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
        case .thirtyFPSOnly: "Smart 30 fps Games (30→60, bypass 60 fps)"
        case .alwaysDouble: "All Frames (30→60 & 60→120)"
        }
    }
}

enum VideoRange: String, CaseIterable, Identifiable, Codable {
    case auto, limited, full
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Auto (from pixel format)"
        case .limited: "Limited (16–235, Console TV)"
        case .full: "Full (0–255, PC RGB)"
        }
    }
}

enum EDRExpansion: String, CaseIterable, Identifiable, Codable {
    case off, subtle, medium, strong
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off (SDR)"
        case .subtle: "Subtle (1.5×)"
        case .medium: "Medium (2.5×)"
        case .strong: "Strong (4.0×)"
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
        case .none: "Off (Original)"
        case .viceWarmth: "Vice Warmth (GTA VI)"
        case .filmicContrast: "Filmic S-Curve"
        case .vividHDR: "Vivid Pop"
        case .deepOLED: "Deep Blacks"
        case .customFile: "Custom .cube File"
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
        case .hevc: "HEVC (H.265 Hardware)"
        case .h264: "H.264 (Hardware)"
        case .proRes422: "Apple ProRes 422"
        case .proRes422HQ: "Apple ProRes 422 HQ (Reference, ~3.3 GB/min)"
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
    @AppStorage("recordingCodec") var recordingCodec: RecordingCodec = .hevc
    @AppStorage("recordProcessedOutput") var recordProcessedOutput = true

    func applyUpscalePreset(_ preset: UpscaleQuickPreset) {
        upscaler = preset.upscaler
        sharpness = preset.sharpness
    }

    func matches(_ preset: UpscaleQuickPreset) -> Bool {
        upscaler == preset.upscaler && sharpness == preset.sharpness
    }

    func applyPreset(_ preset: ExperiencePreset) {
        switch preset {
        case .gtaFidelity1080To1440:
            preferredWidth = 1920; preferredHeight = 1080; preferredFPS = 60
            pixelFormatPreference = .autoBestChroma
            upscaler = .metalFXSpatial
            frameGenMode = .off
            frameGenTarget = .thirtyFPSOnly
            chromaUpsampling = true
            deband = true
            sharpness = 5
            lutPreset = .viceWarmth
            lutIntensity = 0.55
            drawOnArrival = true
            framePacing = false
            audioDelayMs = 0
        case .nativeQHD1440p30To60:
            preferredWidth = 2560; preferredHeight = 1440; preferredFPS = 30
            pixelFormatPreference = .autoBestChroma
            upscaler = .metalFXSpatial
            frameGenMode = .metalOpticalFlowQuality
            frameGenTarget = .thirtyFPSOnly
            chromaUpsampling = true
            deband = true
            sharpness = 5
            lutPreset = .none
            audioDelayMs = 20
        case .competitiveZeroLag1080p60:
            preferredWidth = 1920; preferredHeight = 1080; preferredFPS = 60
            pixelFormatPreference = .autoBestChroma
            upscaler = .metalFXSpatial
            frameGenMode = .off
            chromaUpsampling = true
            deband = false
            sharpness = 4
            drawOnArrival = true
            framePacing = false
            audioDelayMs = 0
        case .crisp720pMLUpscale:
            preferredWidth = 1280; preferredHeight = 720; preferredFPS = 60
            pixelFormatPreference = .yuv420
            upscaler = .videoToolboxPlusMetalFX
            frameGenMode = .appleML
            frameGenTarget = .thirtyFPSOnly
            chromaUpsampling = true
            deband = true
            sharpness = 7
            audioDelayMs = 22
        }
    }
}

enum ExperiencePreset: String, CaseIterable, Identifiable {
    case gtaFidelity1080To1440
    case nativeQHD1440p30To60
    case competitiveZeroLag1080p60
    case crisp720pMLUpscale
    var id: String { rawValue }
    var title: String {
        switch self {
        case .gtaFidelity1080To1440: "GTA / Action Low-Lag (1080p60→1440p)"
        case .nativeQHD1440p30To60: "Native 1440p Smooth (2K@30→60 Optical Flow)"
        case .competitiveZeroLag1080p60: "Ultra-Low Lag Driving/FPS (1080p60 Raw)"
        case .crisp720pMLUpscale: "720p VT ML Super-Res + 60fps"
        }
    }
    var subtitle: String {
        switch self {
        case .gtaFidelity1080To1440: "Lowest latency 1080p60 capture + MetalFX 1440p + Vice LUT (toggle ⌘G for 30→60 ML)"
        case .nativeQHD1440p30To60: "Captures native 2560×1440 @ 30fps on UGREEN card and interpolates to 60fps (+~20ms lag)"
        case .competitiveZeroLag1080p60: "Direct arrival scanout, MetalFX Spatial, Frame Gen & Deband off for fastest steering/aim"
        case .crisp720pMLUpscale: "Two-stage VideoToolbox ML 1.5× + MetalFX Spatial upscaling with 4ms ML frame gen"
        }
    }
}
