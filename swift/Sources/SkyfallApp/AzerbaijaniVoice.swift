import AVFoundation
import SwiftUI

// The tap is serial. Keep the converter and its state on that audio callback.
private final class PCMEncoder: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let sink: RealtimeTranslation.Audio.Continuation

    init(_ input: AVAudioFormat, sink: RealtimeTranslation.Audio.Continuation) throws {
        guard input.sampleRate > 0, input.channelCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: format)
        else { throw TranslationError.microphone }
        self.converter = converter
        self.sink = sink
    }

    func encode(_ input: AVAudioPCMBuffer) {
        let capacity = ceil(Double(input.frameLength) * 24000 / input.format.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: AVAudioFrameCount(capacity)) else {
            sink.finish(throwing: TranslationError.microphone)
            return
        }
        var supplied = false
        let status = converter.convert(to: output, error: nil) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let samples = output.int16ChannelData else {
            sink.finish(throwing: TranslationError.microphone)
            return
        }
        guard output.frameLength > 0 else { return }
        let bytes = Data(bytes: samples[0], count: Int(output.frameLength) * 2)
        if case .dropped = sink.yield(bytes) { sink.finish(throwing: TranslationError.overflow) }
    }

    func install(on node: AVAudioInputNode) throws {
        try node.installAudioTap(onBus: 0, bufferSize: 2400, format: nil) { [self] buffer, _ in
            encode(AVAudioPCMBuffer(copying: buffer))
        }
    }
}

@MainActor
final class AzerbaijaniVoice: NSObject, NSWindowDelegate, ObservableObject {
    @Published var key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? ""
    @Published var command = ""
    @Published private(set) var status = ""
    @Published private(set) var recording = false
    @Published private(set) var busy = false
    private var panel: NSPanel?
    private var engine: AVAudioEngine?
    private var sink: RealtimeTranslation.Audio.Continuation?
    private var job: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var submit: ((String) -> Void)?

    func show(submit: @escaping (String) -> Void) {
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        self.submit = submit
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Azərbaycan dili · GPT Realtime"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: AzerbaijaniVoiceView(model: self))
        panel.setContentSize(panel.contentView!.fittingSize)
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        cancel()
        panel = nil
        command = ""
        status = ""
        submit = nil
    }

    func run() {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !text.isEmpty else { return }
        let action = submit
        panel?.close()
        action?(text)
    }

    func start(checkOnly: Bool = false) {
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !token.isEmpty else { return }
        busy = true
        if !checkOnly { command = "" }
        status = "Realtime bağlantısı yoxlanır…"
        job = Task {
            do {
                if !checkOnly {
                    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    try Task.checkCancellation()
                    guard allowed else { throw TranslationError.microphone }
                }
                timer = Task {
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled else { return }
                    cancel()
                    status = "Realtime bağlantısı üçün vaxt bitdi."
                }
                if checkOnly {
                    _ = try await RealtimeTranslation.translate(key: token, capture: nil)
                    try Task.checkCancellation()
                    status = "Realtime hazırdır. Mikrofon yoxlanılmayıb."
                } else {
                    let text = try await RealtimeTranslation.translate(key: token) { [self] in
                        try Task.checkCancellation()
                        timer?.cancel()
                        let audio: RealtimeTranslation.Audio
                        do { audio = try capture() }
                        catch { throw TranslationError.diagnose(error, at: "Mikrofon") }
                        recording = true
                        status = "Dinləyirəm… (maksimum 30 saniyə)"
                        timer = Task {
                            try? await Task.sleep(for: .seconds(30))
                            if !Task.isCancelled { finish() }
                        }
                        return audio
                    }
                    try Task.checkCancellation()
                    command = text
                    status = "Tərcüməni yoxla və lazım olsa düzəlt."
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = TranslationError.diagnose(error, at: "Realtime").localizedDescription
            }
            cancel()
        }
    }

    private func capture() throws -> RealtimeTranslation.Audio {
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let (audio, sink) = RealtimeTranslation.Audio.makeStream(bufferingPolicy: .bufferingOldest(80))
        let encoder = try PCMEncoder(node.outputFormat(forBus: 0), sink: sink)
        self.sink = sink
        try encoder.install(on: node)
        self.engine = engine
        do { try engine.start() } catch { throw TranslationError.microphone }
        return audio
    }

    private func stopCapture() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        sink?.finish()
        sink = nil
        recording = false
        timer?.cancel()
    }

    func finish() {
        guard recording else { return }
        stopCapture()
        status = "Tərcümə edilir…"
        timer = Task {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            cancel()
            status = TranslationError.timeout.localizedDescription
        }
    }

    func cancel() {
        job?.cancel()
        job = nil
        stopCapture()
        busy = false
    }
}

private struct AzerbaijaniVoiceView: View {
    @ObservedObject var model: AzerbaijaniVoice

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("“Danış” düyməsini basanda səsin tərcümə üçün OpenAI-a göndərilir. API ödənişlidir.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("OpenAI API açarı (yalnız bu sessiya üçün)", text: $model.key)
                .disabled(model.busy)
            Text(model.status).font(.callout).textSelection(.enabled)
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextField("İngiliscə əmr", text: $model.command)
                .disabled(model.busy)
            HStack {
                Button("Ləğv et") { model.dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if model.recording {
                    Button("Bitir") { model.finish() }
                } else {
                    Button("Bağlantını yoxla") { model.start(checkOnly: true) }
                        .disabled(model.busy || model.key.isEmpty)
                    Button("Danış") { model.start() }
                        .disabled(model.busy || model.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button("İcra et") { model.run() }
                    .disabled(model.busy || model.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

extension AzerbaijaniVoice {
    func dismiss() { panel?.close() }
}
