#if !os(watchOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import RealmSwift

@available(iOS 16, *)
struct IrodoriSettingsView: View {
    @State private var config = IrodoriConfiguration.current
    @State private var modelName = ""
    #if DEBUG
    @AppStorage(IrodoriRuntime.prefetchLogProbeEnabledKey) private var prefetchLogProbeEnabled = false
    @AppStorage(IrodoriRuntime.prefetchDetailLogDisabledKey) private var prefetchDetailLogDisabled = false
    #endif
    @State private var activeLayout: UInt64?
    @State private var policyVisible = false
    @State private var avoidSleep = false
    @State private var sleepObserver: NotificationToken?
    private func reloadSleepSetting() {
        avoidSleep = RealmUtil.RealmBlock { RealmGlobalState.GetInstanceWith(realm: $0)?.isNeedDisableIdleTimerWhenSpeechTime ?? false }
    }
    var body: some View {
        Form {
            Section { Text("IrodoriUI_Introduction") }
            Section("IrodoriSettings_Model") {
                Text(config.model.isEmpty ? NSLocalizedString("IrodoriSettings_NoModel", comment: "") : (modelName.isEmpty ? NSLocalizedString("IrodoriUI_CheckingModel", comment: "") : modelName))
                TabSafeNavigationLink { IrodoriModelCatalogView() } label: {
                    Label("IrodoriUI_GetModels", systemImage: "arrow.down.circle").foregroundColor(.accentColor)
                }.accessibilityIdentifier("IrodoriModelsEntry")
                if activeLayout == 4 {
                    Stepper(value: Binding(get: {
                        Int(IrodoriConfiguration.playbackSteps(modelLayout: 4, v5Steps: config.v5Steps))
                    }, set: { steps in
                        var updated = IrodoriConfiguration.current
                        updated.v5Steps = steps
                        updated.save()
                        config = .current
                    }), in: IrodoriConfiguration.v5StepRange) {
                        HStack {
                            Text("IrodoriV5_PlaybackSteps")
                            Spacer()
                            Text(String(Int(IrodoriConfiguration.playbackSteps(modelLayout: 4, v5Steps: config.v5Steps)))).monospacedDigit()
                        }
                    }.accessibilityIdentifier("IrodoriV5PlaybackSteps")
                } else if activeLayout == 5 {
                    Text("IrodoriV5MF_PlaybackSteps").font(.footnote).foregroundColor(.secondary)
                }

            }
            Section {
                TabSafeNavigationLink { IrodoriVoiceManagementView() } label: { Label("IrodoriVoice_ManagementTitle", systemImage: "person.wave.2") }
                    .accessibilityIdentifier("IrodoriVoiceManagementEntry")
            }
            if IrodoriRuntime.isCPUOnlyPlaybackDevice {
                Section { Text("IrodoriSE2ForegroundProbeHelp").fixedSize(horizontal: false, vertical: true) }
            } else if IrodoriRuntime.supportsCPUPlaybackOnDevice {
                Section {
                    Text("IrodoriCPUBackgroundHelp").fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Section {
                    Button { policyVisible = true } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("IrodoriUI_UnavailableHelp").foregroundColor(.primary).fixedSize(horizontal: false, vertical: true)
                            Text(NSLocalizedString(config.fallback ? "IrodoriUI_UseSystem" : "IrodoriUI_Stop", comment: "")).foregroundColor(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.accessibilityIdentifier("IrodoriUnavailablePolicy")
                }
            }
            Section {
                Toggle("SettingTableViewController_isNeedDisableIdleTimerWhenSpeechTime", isOn: Binding(get: { avoidSleep }, set: { value in
                    RealmUtil.RealmBlock { realm in
                        guard let state = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                        RealmUtil.WriteWith(realm: realm) { _ in state.isNeedDisableIdleTimerWhenSpeechTime = value }
                    }
                    reloadSleepSetting()
                })).accessibilityIdentifier("IrodoriAvoidSleep")
                Text("IrodoriUI_AvoidSleepHelp").font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            #if DEBUG
            Section("先読みログのCPU負荷（計測用）") {
                Toggle("ロック中のCPU時間を計測", isOn: $prefetchLogProbeEnabled)
                    .accessibilityIdentifier("IrodoriPrefetchLogProbeEnabled")
                Toggle("先読みの詳細ログを記録", isOn: Binding(
                    get: { !prefetchDetailLogDisabled },
                    set: { prefetchDetailLogDisabled = !$0 }
                ))
                .accessibilityIdentifier("IrodoriPrefetchDetailLogEnabled")
                Text("詳細ログをオフにしても先読みの動作は変わりません。計測値はロック解除時に記録します。")
                    .font(.caption)
            }
            #endif
            Section("PreGeneratedAudio_Title") {
                TabSafeNavigationLink(LocalizedStringKey("PreGeneratedAudio_Settings")) { PreGeneratedAudioSettingsScreen().navigationTitle("PreGeneratedAudio_Settings") }
                Text("PreGeneratedAudio_Scope").font(.caption)
            }
        }
        .navigationTitle("IrodoriSettings_Entry")
        .task(id: config.model) {
            let selected = config.model
            activeLayout = nil
            modelName = await IrodoriModelInstaller.shared.displayName(for: selected)
            guard !selected.isEmpty, !Task.isCancelled else { return }
            let url = IrodoriConfiguration.directory.appendingPathComponent(selected)
            let layout = await Task.detached(priority: .utility) {
                try? IrodoriGGUF.read(url).integers["speech.layout"]
            }.value
            guard !Task.isCancelled, selected == config.model else { return }
            activeLayout = layout
        }
        .onAppear {
            config = .current
            reloadSleepSetting()
            sleepObserver?.invalidate()
            RealmUtil.RealmBlock { realm in sleepObserver = RealmGlobalState.GetInstanceWith(realm: realm)?.observe { _ in reloadSleepSetting() } }
            IrodoriRuntime.shared.cancel()
            RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true) }
        }
        .onDisappear { sleepObserver?.invalidate(); sleepObserver = nil }
        .alert("IrodoriUI_UnavailablePolicy", isPresented: $policyVisible) {
            Button("IrodoriUI_UseSystem") { config.fallback = true; config.save() }
            Button("IrodoriUI_Stop") { config.fallback = false; config.save() }
            Button("Cancel_button", role: .cancel) {}
        }

    }
}
@available(iOS 16, *)
struct IrodoriManualModelImportButton: View {
    var onImported: () -> Void = {}
    @State private var config = IrodoriConfiguration.current
    @State private var importing = false
    @State private var importerVisible = false
    @State private var status = ""
    @State private var failure: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("IrodoriUI_ImportOtherModel") { importerVisible = true }.accessibilityIdentifier("IrodoriManualModelImport")
            if !status.isEmpty { Text(status) }
        }.disabled(importing)
        .operationErrorAlert($failure)
        .fileImporter(isPresented: $importerVisible, allowedContentTypes: [.data]) { result in
            switch result {
            case .failure(let error): if !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled { status = ""; failure = error.localizedDescription }
            case .success(let source):
                importing = true; status = NSLocalizedString("IrodoriL10n_Importing", value: "Importing…", comment: "Irodori and AI interface")
                let isModel = true
                DispatchQueue.global(qos: .utility).async {
                    let copied = Result<URL, Error> {
                        let access = source.startAccessingSecurityScopedResource()
                        defer { if access { source.stopAccessingSecurityScopedResource() } }
                        let name = source.lastPathComponent
                        if isModel && (source.pathExtension.lowercased() != "gguf" || name.contains(".voice.")) {
                            throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Select_an_audio_model_GGUF_file", value: "Select an audio model GGUF file.", comment: "Irodori and AI interface"))
                        }
                        if isModel { try IrodoriVoiceCapabilities.validateMainModel(source) }
                        try FileManager.default.createDirectory(at: IrodoriConfiguration.directory, withIntermediateDirectories: true)
                        var directory = IrodoriConfiguration.directory
                        var values = URLResourceValues(); values.isExcludedFromBackup = true
                        try directory.setResourceValues(values)
                        let suffix = !isModel && source.pathExtension.lowercased() != "wav" && !name.contains(".voice.") ? ".wav" : "-" + name
                        let destination = directory.appendingPathComponent(UUID().uuidString + suffix)
                        guard !FileManager.default.fileExists(atPath:destination.path) else { throw IrodoriAssetFailure(code:"immutable") }
                        var complete = false
                        defer { if !complete { try? FileManager.default.removeItem(at:destination) } }
                        if suffix == ".wav" { try irodoriConvertReference(source: source, destination: destination) }
                        else { try FileManager.default.copyItem(at: source, to: destination) }
                        if isModel { try IrodoriVoiceCapabilities.validateMainModel(destination) }
                        complete = true
                        return destination
                    }
                    DispatchQueue.main.async {
                        importing = false
                        switch copied {
                        case .success(let url):
                            var latest = IrodoriConfiguration.current
                            latest.model = url.lastPathComponent
                            latest.save(); config = latest; onImported(); status = NSLocalizedString("IrodoriSettings_Imported", comment: "主モデルを取り込みました")
                        case .failure(let error): if !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled { status = ""; failure = error.localizedDescription }
                        }
                    }
                }
            }
        }
    }
}
@available(iOS 16, *)
private struct PreGeneratedAudioSettingsScreen: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PreGeneratedAudioSettingsViewController {
        PreGeneratedAudioSettingsViewController()
    }
    func updateUIViewController(_ controller: PreGeneratedAudioSettingsViewController, context: Context) {}
}

func irodoriConvertReference(source: URL, destination: URL) throws {
    let input = try AVAudioFile(forReading: source)
    guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
          let converter = AVAudioConverter(from: input.processingFormat, to: format),
          let inputBuffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 4096),
          let outputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
        throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Could_not_convert_reference_audio_format", value: "Could not convert reference audio format", comment: "Irodori and AI interface"))
    }
    var succeeded = false
    defer { if !succeeded { try? FileManager.default.removeItem(at: destination) } }
    let output = try AVAudioFile(forWriting: destination, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false
    ])
    var readError: Error?
    while true {
        var conversionError: NSError?
        let result = converter.convert(to: outputBuffer, error: &conversionError) { _, status in
            do {
                guard input.framePosition < input.length else {
                    status.pointee = .endOfStream
                    return nil
                }
                let frames = AVAudioFrameCount(min(Int64(inputBuffer.frameCapacity), input.length - input.framePosition))
                try input.read(into: inputBuffer, frameCount: frames)
                status.pointee = inputBuffer.frameLength == 0 ? .endOfStream : .haveData
                return inputBuffer.frameLength == 0 ? nil : inputBuffer
            } catch {
                readError = error
                status.pointee = .endOfStream
                return nil
            }
        }
        if let readError { throw readError }
        if let conversionError { throw conversionError }
        if outputBuffer.frameLength > 0 { try output.write(from: outputBuffer) }
        if result == .endOfStream { break }
        if result == .error { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Reference_audio_conversion_failed", value: "Reference audio conversion failed", comment: "Irodori and AI interface")) }
    }
    guard output.length > 0 else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Reference_audio_contains_no_audio_data", value: "Reference audio contains no audio data", comment: "Irodori and AI interface")) }
    succeeded = true
}

#endif
