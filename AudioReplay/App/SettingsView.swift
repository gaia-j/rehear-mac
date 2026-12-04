import AVFoundation
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("Geral", systemImage: "gearshape") }
            AudioSettingsView()
                .tabItem { Label("Áudio", systemImage: "waveform") }
            ShortcutSettingsView()
                .tabItem { Label("Atalhos", systemImage: "keyboard") }
            PermissionsSettingsView()
                .tabItem { Label("Permissões", systemImage: "lock.shield") }
            AboutView()
                .tabItem { Label("Sobre", systemImage: "info.circle") }
        }
        .frame(width: 520)
        .onAppear {
            NSApp.activate(ignoringOtherApps: true)
            model.uiDidAppear()
        }
        .onDisappear { model.uiDidDisappear() }
    }
}

// MARK: - General

private struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Buffer") {
                LabeledContent("Duração") {
                    HStack {
                        Slider(value: bufferBinding, in: 0...Double(bufferSteps.count - 1), step: 1)
                        Text(Format.bufferLength(settings.bufferSeconds))
                            .monospacedDigit()
                            .frame(width: 60, alignment: .trailing)
                    }
                }
                Picker("Armazenamento", selection: $settings.storageMode) {
                    Text("Automático (RAM até 10 min)").tag(StorageMode.automatic)
                    Text("Memória RAM").tag(StorageMode.memory)
                    Text("Disco (temporário)").tag(StorageMode.disk)
                }
                LabeledContent("Uso estimado") {
                    Text(estimate(settings.bufferSeconds))
                        .foregroundStyle(.secondary)
                }
                Button("Limpar buffer agora", role: .destructive) { model.clearBuffer() }
            }

            Section("Exportação") {
                Picker("Formato", selection: $settings.exportFormat) {
                    ForEach(ExportFormat.allCases) { Text($0.displayName).tag($0) }
                }
                Picker("Conteúdo", selection: $settings.exportContent) {
                    ForEach(ExportContent.allCases) { Text($0.displayName).tag($0) }
                }
                LabeledContent("Pasta") {
                    HStack {
                        Text(settings.exportFolder.path(percentEncoded: false))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Escolher…") { chooseFolder() }
                    }
                }
                Toggle("Mostrar no Finder após salvar", isOn: $settings.revealAfterExport)
            }

            Section("Sistema") {
                Toggle("Abrir ao iniciar sessão", isOn: Binding(get: { model.launchAtLogin },
                                                                 set: { model.setLaunchAtLogin($0) }))
                if model.launchAtLoginNeedsApproval {
                    Button("Aprovar em Itens de Início…") { model.openLoginItemsSettings() }
                        .buttonStyle(.link)
                }
                Text("As gravações ficam apenas neste Mac. O rehear. não faz conexões de rede nem coleta telemetria.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 470)
    }

    /// 30 s, 1–10 min (1 min steps), 15–60 min (5 min steps).
    private var bufferSteps: [Double] {
        [30] + (1...10).map { Double($0 * 60) } + stride(from: 15, through: 60, by: 5).map { Double($0 * 60) }
    }

    private var bufferBinding: Binding<Double> {
        Binding(
            get: {
                let steps = bufferSteps
                let current = model.settings.bufferSeconds
                let index = steps.indices.min { abs(steps[$0] - current) < abs(steps[$1] - current) } ?? 0
                return Double(index)
            },
            set: { model.settings.bufferSeconds = bufferSteps[Int($0.rounded())] }
        )
    }

    private func estimate(_ seconds: Double) -> String {
        let bytes = Int(seconds * Double(SourceKind.system.bitRate + SourceKind.microphone.bitRate) / 8)
        let mode = model.settings.storageMode.resolved(bufferSeconds: seconds)
        return "≈ \(Format.bytes(bytes)) em \(mode == .memory ? "RAM" : "disco")"
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model.settings.exportFolder
        panel.prompt = "Escolher"
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.exportFolderPath = url.path(percentEncoded: false)
        }
    }
}

// MARK: - Audio

private struct AudioSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Áudio do sistema") {
                Toggle("Capturar áudio do sistema", isOn: $settings.captureSystem)
                GainSlider(title: "Volume na exportação", value: $settings.systemGain)
            }
            Section("Microfone") {
                Toggle("Capturar microfone", isOn: $settings.captureMicrophone)
                Picker("Dispositivo", selection: $settings.microphoneUID) {
                    Text("Padrão do sistema").tag(String?.none)
                    ForEach(model.inputDevices) { device in
                        Text(device.name).tag(Optional(device.uid))
                    }
                    if let uid = settings.microphoneUID, !model.inputDevices.contains(where: { $0.uid == uid }) {
                        Text("Desconectado").tag(Optional(uid))
                    }
                }
                .disabled(!settings.captureMicrophone)
                GainSlider(title: "Volume na exportação", value: $settings.microphoneGain)
            }
            Section {
                Text("O áudio é armazenado a 48 kHz: sistema em AAC estéreo 192 kbps e microfone em AAC mono 96 kbps, em faixas independentes sincronizadas pelo relógio do sistema. Os volumes são aplicados na exportação e um limitador evita distorção na mixagem.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 400)
    }
}

private struct GainSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: $value, in: 0...2, step: 0.05)
                Text("\(Int((value * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }
}

// MARK: - Shortcuts

private struct ShortcutSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                ForEach(HotKeyAction.allCases) { action in
                    LabeledContent(action.title) {
                        HStack {
                            if model.failedHotKeys.contains(action) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .help("Atalho em uso por outro aplicativo")
                            }
                            HotKeyRecorder(combo: binding(for: action))
                        }
                    }
                }
            } footer: {
                Text("Clique em um atalho e pressione a nova combinação (use ⌘, ⌥ ou ⌃). Esc cancela, ⌫ remove. Atalhos globais funcionam com qualquer aplicativo em primeiro plano e não exigem permissão de Acessibilidade.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Button("Restaurar padrões") { model.settings.hotKeys = KeyCombo.defaults }
            }
        }
        .formStyle(.grouped)
        .frame(height: 360)
    }

    private func binding(for action: HotKeyAction) -> Binding<KeyCombo?> {
        Binding(
            get: { model.settings.hotKeys[action] },
            set: { newValue in
                var keys = model.settings.hotKeys
                if let newValue {
                    // A combination can only trigger one action.
                    for (other, combo) in keys where combo.keyCode == newValue.keyCode && combo.modifiers == newValue.modifiers {
                        keys[other] = nil
                    }
                }
                keys[action] = newValue
                model.settings.hotKeys = keys
            }
        )
    }
}

struct HotKeyRecorder: View {
    @Binding var combo: KeyCombo?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            recording ? stop() : start()
        } label: {
            Text(recording ? "Pressione…" : (combo?.displayString ?? "Nenhum"))
                .monospaced()
                .frame(minWidth: 90)
        }
        .buttonStyle(.bordered)
        .tint(recording ? .accentColor : nil)
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        HotKeyManager.shared.suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch Int(event.keyCode) {
            case 53: // Esc
                stop()
            case 51, 117: // Delete / Forward delete
                combo = nil
                stop()
            default:
                if let newCombo = KeyCombo(event: event) {
                    combo = newCombo
                    stop()
                } else {
                    NSSound.beep()
                }
            }
            return nil
        }
    }

    private func stop() {
        guard recording else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        HotKeyManager.shared.resume()
    }
}

// MARK: - Permissions

private struct PermissionsSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Microfone") {
                LabeledContent("Estado") {
                    Text(microphoneStatus).foregroundStyle(.secondary)
                }
                Button("Solicitar / abrir Ajustes do Sistema…") { model.requestMicrophoneAccess() }
            }
            Section("Áudio do sistema") {
                LabeledContent("Estado") {
                    Text(systemStatus).foregroundStyle(.secondary)
                }
                Text("Na primeira captura o macOS pede autorização para gravar o áudio do sistema. Se ela foi negada, o tap entrega apenas silêncio: habilite o rehear. em Ajustes do Sistema › Privacidade e Segurança › Gravação de Tela e Áudio do Sistema (seção “Apenas Áudio do Sistema”).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Abrir Ajustes do Sistema…") { model.openPrivacySettings(.systemAudio) }
            }
        }
        .formStyle(.grouped)
        .frame(height: 360)
    }

    private var microphoneStatus: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "Autorizado"
        case .notDetermined: return "Ainda não solicitado"
        case .denied: return "Negado"
        case .restricted: return "Restrito"
        @unknown default: return "Desconhecido"
        }
    }

    private var systemStatus: String {
        switch model.capture.system {
        case .running: return model.systemSilentForLong ? "Capturando (sem sinal — verifique a permissão)" : "Capturando"
        case .unavailable(let reason): return "Indisponível: \(reason)"
        case .starting: return "Iniciando…"
        case .off, .permissionDenied: return "Parado"
        }
    }
}

// MARK: - About

private struct AboutView: View {
    var body: some View {
        VStack(spacing: 18) {
            Image("RehearLogo")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(height: 56)
                .foregroundStyle(.primary)
            Text(Brand.tagline)
                .font(.title3)
            Text("Versão \(Brand.version)")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Text("Utilitário de áudio para macOS. Suas gravações ficam apenas neste Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(maxWidth: .infinity)
        .frame(height: 360)
    }
}
