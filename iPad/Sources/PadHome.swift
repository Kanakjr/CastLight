import SwiftUI
import UIKit

/// The waiting screen. Plugging the card in starts the game by itself; this says what to plug in where, and holds the
/// things you can do without a card.
struct PadHome: View {
    @EnvironmentObject var model: PadModel
    @EnvironmentObject var monitor: CardMonitor
    @EnvironmentObject var settings: AppSettings
    @State private var showSettings = false
    @State private var showRecordings = false
    @State private var access = CaptureAccess.video
    @State private var accessUndecided = CaptureAccess.isUndecided

    var body: some View {
        ZStack {
            BeamBackground().ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    AppIconImage(size: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Text("CastLight").font(.title2.weight(.semibold))
                    Spacer()
                    Button { showRecordings = true } label: { Label("Recordings", systemImage: "film.stack") }
                    Button { showSettings = true } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                }
                .buttonStyle(.glass)
                .controlSize(.large)

                Spacer(minLength: 24)

                SignalPath(connected: monitor.card != nil)
                    .frame(maxWidth: 640)
                    .padding(.bottom, 36)

                Text(headline)
                    .font(.system(size: 40, weight: .semibold))
                    .multilineTextAlignment(.center)
                Text(detail)
                    .font(.title3)
                    .foregroundStyle(CastTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 560)
                    .padding(.top, 10)

                action.padding(.top, 26)

                Spacer(minLength: 24)

                ModeCards()
                    .frame(maxWidth: 900)
            }
            .padding(28)
        }
        .foregroundStyle(.white)
        .sheet(isPresented: $showSettings) {
            PadPanel(session: nil) { showSettings = false }
                .presentationDetents([.large])
                .padding(.top, 8)
        }
        .sheet(isPresented: $showRecordings) { RecordingsSheet() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in refreshAccess() }
        .onAppear(perform: refreshAccess)
    }

    private func refreshAccess() {
        access = CaptureAccess.video
        accessUndecided = CaptureAccess.isUndecided
    }

    private var headline: String {
        if let card = monitor.card { return "\(card.name) is ready" }
        return "Plug in your capture card"
    }

    private var detail: String {
        if access == .denied || access == .restricted {
            return "CastLight isn't allowed to use the card. In Settings, turn on Camera and Microphone for CastLight."
        }
        if let notice = model.notice { return "\(notice) Plug it back in to carry on." }
        if monitor.card != nil { return "Turn the console on, then play." }
        if accessUndecided {
            return "iPadOS treats the card as a camera and a microphone, so it asks for both. Allow them now and the game starts by itself when you plug in."
        }
        return "The game starts by itself as soon as the card is connected."
    }

    @ViewBuilder
    private var action: some View {
        HStack(spacing: 14) {
            if access == .denied || access == .restricted {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(CastPrimaryButtonStyle())
            } else if let card = monitor.card {
                Button("Play") { model.play(card) }
                    .buttonStyle(CastPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            } else {
                if accessUndecided {
                    Button("Allow access") {
                        Task {
                            _ = await CaptureAccess.request(.video)
                            _ = await CaptureAccess.request(.audio)
                            refreshAccess()
                        }
                    }
                    .buttonStyle(CastPrimaryButtonStyle())
                }
                Button("Try a test pattern") { model.playTestPattern() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
            }
        }
    }
}

/// Console → card → iPad, with the cable that's still missing drawn dashed.
private struct SignalPath: View {
    let connected: Bool

    var body: some View {
        HStack(spacing: 0) {
            node("gamecontroller.fill", "Console", lit: connected)
            link("HDMI", lit: connected)
            node("cable.connector", "Capture card", lit: connected)
            link("USB-C", lit: connected)
            node("ipad.landscape", "This iPad", lit: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(connected
            ? "The capture card is connected to this iPad."
            : "Connect the console to the capture card with HDMI, and the card to this iPad with USB-C.")
    }

    private func node(_ symbol: String, _ name: String, lit: Bool) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(lit ? CastTheme.accent : Color.white.opacity(0.55))
                .frame(width: 92, height: 92)
                .background(Color.white.opacity(lit ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            Text(name).font(.subheadline).foregroundStyle(CastTheme.secondaryText)
        }
        .frame(width: 104)
    }

    private func link(_ name: String, lit: Bool) -> some View {
        VStack(spacing: 8) {
            Text(name).font(.footnote.weight(.medium)).foregroundStyle(CastTheme.secondaryText)
            Line()
                .stroke(lit ? CastTheme.accent : Color.white.opacity(0.35),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: lit ? [] : [2, 9]))
                .frame(height: 3)
        }
        .padding(.bottom, 50)
        .padding(.horizontal, 10)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { p in p.move(to: CGPoint(x: 0, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }
}

private struct ModeCards: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        HStack(spacing: 14) {
            ForEach(PlayMode.allCases) { mode in
                let selected = settings.playMode == mode
                Button { settings.apply(mode) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: mode.symbol)
                            .font(.title3)
                            .foregroundStyle(selected ? CastTheme.accent : CastTheme.secondaryText)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(mode.title).font(.headline)
                            Text(mode.tagline).font(.subheadline).foregroundStyle(CastTheme.secondaryText)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, minHeight: 76, alignment: .topLeading)
                    .background(CastTheme.cardBg, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(selected ? CastTheme.accent : CastTheme.cardStroke, lineWidth: selected ? 2 : 1))
                    .contentShape(RoundedRectangle(cornerRadius: 18))
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// The icon's beam of light, very dim, behind the home screen.
private struct BeamBackground: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(CastTheme.windowBg))
            let tip = CGPoint(x: size.width * 0.5, y: -size.height * 0.05)
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .radialGradient(Gradient(colors: [Color(red: 0.04, green: 0.24, blue: 0.20), .clear]),
                                           center: tip, startRadius: 0, endRadius: size.height * 1.1))
            var beam = Path()
            beam.move(to: tip)
            beam.addLine(to: CGPoint(x: size.width * 0.16, y: size.height))
            beam.addLine(to: CGPoint(x: size.width * 0.84, y: size.height))
            beam.closeSubpath()
            ctx.addFilter(.blur(radius: 40))
            ctx.fill(beam, with: .linearGradient(Gradient(colors: [CastTheme.accent.opacity(0.16), .clear]),
                                                 startPoint: tip, endPoint: CGPoint(x: tip.x, y: size.height * 0.9)))
        }
    }
}

private struct RecordingsSheet: View {
    @EnvironmentObject var model: PadModel
    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []
    @State private var importing = false
    @State private var deleting: URL?

    var body: some View {
        NavigationStack {
            List(files, id: \.self) { url in
                Button {
                    dismiss()
                    model.playFile(url)
                } label: {
                    HStack {
                        Image(systemName: "play.fill").foregroundStyle(CastTheme.accent)
                        VStack(alignment: .leading) {
                            Text(url.deletingPathExtension().lastPathComponent)
                            Text(Self.size(url)).font(.footnote).foregroundStyle(CastTheme.secondaryText)
                        }
                        Spacer()
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions { Button("Delete") { deleting = url }.tint(.red) }
            }
            .overlay {
                if files.isEmpty {
                    ContentUnavailableView("No recordings yet", systemImage: "film.stack",
                                           description: Text("Press record while you play, or open a video from Files."))
                }
            }
            .navigationTitle("Recordings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Open from Files") { importing = true } }
            }
        }
        .onAppear(perform: load)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie]) { result in
            guard case .success(let url) = result else { return }
            // Keep access for as long as the app runs; the clip is read while it plays.
            _ = url.startAccessingSecurityScopedResource()
            dismiss()
            model.playFile(url)
        }
        .confirmationDialog("Delete this recording?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { url in
            Button("Delete", role: .destructive) {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("json"))
                load()
            }
        } message: { url in Text("\(url.lastPathComponent) will be gone for good.") }
    }

    private func load() {
        let all = (try? FileManager.default.contentsOfDirectory(at: MediaRecorder.recordingsDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        files = all.filter { ["mp4", "mov"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func size(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
