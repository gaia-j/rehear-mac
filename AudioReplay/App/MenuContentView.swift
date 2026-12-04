import SwiftUI

struct MenuContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            sources
            Divider()
            saveButtons
            HStack {
                Picker("Formato", selection: $settings.exportFormat) {
                    ForEach(ExportFormat.allCases) { Text($0.rawValue.uppercased()).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Picker("Conteúdo", selection: $settings.exportContent) {
                    ForEach(ExportContent.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if let message = model.lastExportMessage {
                Button {
                    model.revealLastExport()
                } label: {
                    Label(message, systemImage: model.lastExportFailed ? "xmark.octagon" : "folder")
                        .font(.caption)
                        .foregroundStyle(model.lastExportFailed ? .red : .secondary)
                        .lineLimit(2)
                }
                .buttonStyle(.plain)
                .disabled(model.lastExportFailed)
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { model.uiDidAppear() }
        .onDisappear { model.uiDidDisappear() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Image("RehearLogo")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: 20)
                    .foregroundStyle(.primary)
                    .accessibilityLabel(Brand.name)
                Text(statusLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Captura", isOn: Binding(get: { model.settings.captureEnabled },
                                            set: { model.settings.captureEnabled = $0 }))
                .toggleStyle(.switch)
                .labelsHidden()
                .help("Pausar / retomar a captura")
        }
    }

    private var statusLine: String {
        guard model.settings.captureEnabled else { return "Captura pausada" }
        let available = Format.duration(model.availableSeconds)
        let total = Format.bufferLength(model.settings.bufferSeconds)
        return "\(available) disponíveis de \(total) · \(Format.bytes(model.storedBytes))"
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 8) {
            SourceRow(title: "Sistema", symbol: "speaker.wave.2", state: model.capture.system,
                      level: model.systemLevel, enabled: model.settings.captureSystem)
            if model.systemSilentForLong {
                Button("Sem sinal do sistema há 2 min — verificar permissão") {
                    model.openPrivacySettings(.systemAudio)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            SourceRow(title: "Microfone", symbol: "mic", state: model.capture.microphone,
                      level: model.microphoneLevel, enabled: model.settings.captureMicrophone)
            if model.capture.microphone == .permissionDenied {
                Button("Permitir acesso ao microfone…") { model.requestMicrophoneAccess() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    private var saveButtons: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Salvar").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(ExportRange.presets, id: \.self) { range in
                    Button(shortTitle(range)) { model.save(range) }
                        .help(range.displayName)
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
            .disabled(model.isExporting || model.availableSeconds < 1)
        }
    }

    private func shortTitle(_ range: ExportRange) -> String {
        switch range {
        case .all: return "Tudo"
        case .last(let seconds): return seconds < 60 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
        }
    }

    private var footer: some View {
        HStack {
            Button {
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("Ajustes…", systemImage: "gearshape")
            }
            .keyboardShortcut(",")
            Button {
                model.openExportFolder()
            } label: {
                Label("Gravações", systemImage: "folder")
            }
            Spacer()
            Button("Sair") { model.quit() }
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
    }
}

struct SourceRow: View {
    let title: String
    let symbol: String
    let state: SourceState
    let level: Float
    let enabled: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(title)
            Spacer()
            if state.isRunning {
                LevelMeter(level: level)
                    .frame(width: 60, height: 6)
            }
            Text(stateText)
                .font(.caption)
                .foregroundStyle(stateColor)
        }
    }

    private var stateText: String {
        if !enabled { return "Desativado" }
        switch state {
        case .off: return "Parado"
        case .starting: return "Iniciando…"
        case .running: return "Capturando"
        case .permissionDenied: return "Sem permissão"
        case .unavailable: return "Indisponível"
        }
    }

    private var stateColor: Color {
        switch state {
        case .running: return .green
        case .permissionDenied, .unavailable: return .orange
        default: return .secondary
        }
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(level > 0.89 ? Color.red : Color.primary)
                    .frame(width: proxy.size.width * CGFloat(normalized))
            }
        }
    }

    /// Maps -60…0 dBFS to 0…1.
    private var normalized: Float {
        guard level > 0 else { return 0 }
        let db = 20 * log10(level)
        return min(1, max(0, (db + 60) / 60))
    }
}
