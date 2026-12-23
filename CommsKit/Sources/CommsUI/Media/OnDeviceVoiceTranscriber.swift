import AVFoundation
import CommsCore
import Foundation
#if canImport(Speech)
import Speech
#endif

/// Transcribes on this device with Apple's speech model (`SpeechAnalyzer` + `SpeechTranscriber`,
/// macOS 26 / iOS 26). The audio never leaves the device; the first use of a language downloads
/// that language's model from Apple (once, shared with the system), which is the only network
/// use. No language detection: the language is the one chosen in Settings, else the device's.
struct OnDeviceVoiceTranscriber: VoiceTranscriber {
    /// BCP-47 from Settings; nil = the device's language.
    let language: String?

    var engine: VoiceTranscript.Engine { .onDevice }

    /// nil where the Speech framework is missing (the platforms Comms ships on all have it).
    static func make(language: String?) -> OnDeviceVoiceTranscriber? {
        #if canImport(Speech)
        return OnDeviceVoiceTranscriber(language: language)
        #else
        return nil
        #endif
    }

    func transcribe(audio: Data, contentType: String, language hint: String?) async throws -> VoiceTranscript {
        #if canImport(Speech)
        // No speech model on this device at all (the iOS Simulator, hardware without it): say so,
        // rather than blaming the language (supportedLocales is then empty).
        guard SpeechTranscriber.isAvailable else { throw VoiceTranscriptionError.onDeviceUnavailable }
        let wanted = Locale(identifier: hint ?? language ?? Locale.current.identifier)
        guard let locale = await Self.supportedLocale(for: wanted) else {
            let name = Locale.current.localizedString(forIdentifier: wanted.identifier) ?? wanted.identifier
            throw VoiceTranscriptionError.unsupportedLanguage(name)
        }

        // AVAudioFile reads from a file: the playable rendition, written to a private temp folder.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("comms-transcribe/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = await VoicePlayer.fileExtension(for: audio, contentType: contentType)
        let url = dir.appendingPathComponent("voice.\(ext)")
        try audio.write(to: url, options: .atomic)
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw VoiceTranscriptionError.audio("This audio message can't be read for a transcript.")
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        do {
            if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await install.downloadAndInstall()
            }
        } catch {
            throw VoiceTranscriptionError.onDeviceUnavailable
        }

        // Results arrive as the analyzer works through the file; collected until it finishes.
        async let parts = try transcriber.results.reduce(into: [String]()) { out, result in
            let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { out.append(piece) }
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let text = try await parts
        return VoiceTranscript(text: text.joined(separator: " "), language: locale.identifier(.bcp47), engine: .onDevice)
        #else
        throw VoiceTranscriptionError.onDeviceUnavailable
        #endif
    }

    #if canImport(Speech)
    /// The model's locale for `wanted`: the same language and region, else the same language
    /// (preferring the device's region, then any).
    static func supportedLocale(for wanted: Locale) async -> Locale? {
        let supported = await SpeechTranscriber.supportedLocales
        return pick(wanted, from: supported, deviceRegion: Locale.current.region?.identifier)
    }
    #endif

    /// Pure, for tests: exact BCP-47 match, then same language in the device's region, then the
    /// first of that language.
    static func pick(_ wanted: Locale, from supported: [Locale], deviceRegion: String?) -> Locale? {
        let id = wanted.identifier(.bcp47).lowercased()
        if let exact = supported.first(where: { $0.identifier(.bcp47).lowercased() == id }) { return exact }
        guard let lang = wanted.language.languageCode?.identifier.lowercased() else { return nil }
        let sameLanguage = supported.filter { $0.language.languageCode?.identifier.lowercased() == lang }
        let region = wanted.region?.identifier ?? deviceRegion
        if let region, let r = sameLanguage.first(where: { $0.region?.identifier == region }) { return r }
        return sameLanguage.first
    }
}
