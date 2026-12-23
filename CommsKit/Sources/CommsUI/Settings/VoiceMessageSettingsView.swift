import CommsCore
import SwiftUI

/// Settings › Voice Messages: the playback speed, and how transcripts are made. A grouped form on
/// both platforms (a tab of the Mac Settings window; pushed from the iOS settings sheet).
///
/// Transcripts are made on this device by default. "Your Server" sends the audio to the owner's
/// own Whisper-class server and nowhere else; it is used only once an address is entered.
public struct VoiceMessageSettingsView: View {
    @Bindable var preferences: VoiceMessagePreferences
    private let transcripts: VoiceTranscriptStore
    @State private var confirmClear = false

    public init(preferences: VoiceMessagePreferences = .shared, transcripts: VoiceTranscriptStore = .shared) {
        self.preferences = preferences
        self.transcripts = transcripts
    }

    public var body: some View {
        Form {
            Section {
                Picker("Playback Speed", selection: $preferences.settings.playbackSpeed) {
                    ForEach(PlaybackSpeed.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("voice-speed")
            } footer: {
                Text("Voice messages play at this speed. Tap the speed on a playing message to change it.")
            }

            Section {
                Toggle("Transcripts", isOn: $preferences.settings.transcriptionEnabled)
                    .accessibilityIdentifier("voice-transcripts")
                if preferences.settings.transcriptionEnabled {
                    Toggle("Transcribe Automatically", isOn: $preferences.settings.autoTranscribe)
                        .accessibilityIdentifier("voice-auto")
                    Picker("Language", selection: $preferences.settings.language) {
                        Text("Automatic").tag(String?.none)
                        ForEach(Self.languages, id: \.self) { code in
                            Text(Locale.current.localizedString(forIdentifier: code) ?? code).tag(String?.some(code))
                        }
                    }
                    .accessibilityIdentifier("voice-language")
                }
            } header: {
                Text("Transcripts")
            } footer: {
                Text(preferences.settings.autoTranscribe
                     ? "Every voice message is transcribed when it appears. Each one is transcribed once and kept on this device."
                     : "Tap the transcript button on a voice message to read it. Each one is transcribed once and kept on this device.")
            }

            if preferences.settings.transcriptionEnabled {
                Section {
                    Picker("Transcribe With", selection: $preferences.settings.engine) {
                        Text("This Device").tag(VoiceMessageSettings.Engine.onDevice)
                        Text("Your Server").tag(VoiceMessageSettings.Engine.server)
                    }
                    .accessibilityIdentifier("voice-engine")
                    if preferences.settings.engine == .server {
                        TextField("Server Address", text: $preferences.settings.serverURL, prompt: Text("http://mac-studio.local:8000"))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .accessibilityIdentifier("voice-server-url")
                        TextField("Model", text: $preferences.settings.serverModel, prompt: Text("Server default"))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .accessibilityIdentifier("voice-server-model")
                    }
                } header: {
                    Text("Engine")
                } footer: {
                    Text(engineFooter)
                }

                Section {
                    Button("Clear Transcripts…", role: .destructive) { confirmClear = true }
                        .accessibilityIdentifier("voice-clear")
                } footer: {
                    Text("\(storedCount) transcript(s) on this device. They are also cleared when you sign out.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Voice Messages")
        .confirmationDialog("Clear all transcripts on this device?", isPresented: $confirmClear) {
            Button("Clear Transcripts", role: .destructive) { transcripts.clearAll() }
        } message: {
            Text("Voice messages can be transcribed again.")
        }
    }

    /// Read through `revision`, so the count follows new and cleared transcripts.
    private var storedCount: Int {
        _ = transcripts.revision
        return transcripts.cache.count
    }

    private var engineFooter: String {
        switch preferences.settings.engine {
        case .onDevice:
            return "Apple's speech model on this device: the audio never leaves it. The first transcript in a language downloads that language's model."
        case .server:
            if preferences.settings.serverEndpoint == nil {
                return "Enter your own Whisper server (whisper.cpp, faster-whisper / speaches, MLX). Audio goes only to it. Until then nothing is sent."
            }
            let url = preferences.settings.serverEndpoint?.url.absoluteString ?? ""
            let plain = url.hasPrefix("http://") ? " The connection is not encrypted: use it on your own network or over Tailscale." : ""
            return "Audio is sent to \(url) and nowhere else.\(plain)"
        }
    }

    /// Languages offered (BCP-47); Automatic lets the server detect it (on this device: the
    /// device's language).
    static let languages = ["en", "es", "fr", "de", "it", "pt", "nl", "sv", "pl", "ru", "uk", "tr", "ar", "he", "hi", "ja", "ko", "zh"]
}
