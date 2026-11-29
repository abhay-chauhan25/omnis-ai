import AppKit
import OmnisCore
import SwiftUI

/// The voice switch and how OMNIS should sound, shown from the dashboard's voice control.
struct VoiceSettingsView: View {
    @ObservedObject var voice: VoiceModel

    private var voiceHelp: String {
        switch voice.voiceChoice {
        case .adam, .heart:
            return voice.hasOwnVoice
                ? "OMNIS's own voice. The sound is made on this Mac and nothing is sent anywhere."
                : "OMNIS's own voices are not set up on this Mac yet. Run backend/scripts/setup-speech.sh in the OMNIS folder, then open OMNIS again. Until then the Mac's System Voice is used."
        case .system:
            return "Whatever is chosen in System Settings, Accessibility, Spoken Content, System Voice. Apple gives apps only some of the voices listed there."
        case .apple:
            return "The best English female voice of Apple's that is installed. Better ones are a free download: System Settings, Accessibility, Spoken Content, System Voice, Manage Voices."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: $voice.isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Listen for \u{201C}Hey OMNIS\u{201D}").font(.system(size: 13, weight: .semibold))
                    Text("The microphone is used only while this is on. What is heard is turned into text on this Mac. Talk that does not begin with the phrase is thrown away at once, except in the few seconds after OMNIS has answered or asked you something, when whatever is said is taken as your reply.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            if let problem = voice.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $voice.macMicrophone) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use the Mac\u{2019}s microphone with Bluetooth headphones").font(.system(size: 13, weight: .semibold))
                    Text("Bluetooth headphones drop to call quality whenever their own microphone is used. With this on, OMNIS listens through the Mac\u{2019}s microphone instead while it is listening, and your headphones keep full quality. You need to be near the Mac to be heard. Other apps use the Mac\u{2019}s microphone too while this lasts. Your usual microphone is put back when OMNIS stops listening.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Toggle(isOn: $voice.talkOver) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Let me talk over OMNIS").font(.system(size: 13, weight: .semibold))
                    Text("Start talking while OMNIS is answering and it stops and listens. During a conversation the Mac's echo cancelling is used so OMNIS hears less of itself, which turns other sound down a little. A yes-or-no question is always heard out.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Personality").font(.system(size: 13, weight: .semibold))
                Picker("Manner", selection: $voice.persona.preset) {
                    ForEach(VoicePersona.presets) { preset in Text(preset.title).tag(preset.id) }
                }
                .labelsHidden()
                Text("In your own words (added to the choice above)").font(.system(size: 11)).foregroundStyle(.secondary)
                TextEditor(text: $voice.persona.custom)
                    .font(.system(size: 12)).frame(height: 64)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                    .accessibilityLabel("Describe how OMNIS should sound")
                    .onChange(of: voice.persona.custom) {
                        if voice.persona.custom.count > VoicePersona.maxCustomCharacters {
                            voice.persona.custom = String(voice.persona.custom.prefix(VoicePersona.maxCustomCharacters))
                        }
                    }
                Text("This changes how OMNIS talks, not what it may do.").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Speaking voice").font(.system(size: 13, weight: .semibold))
                Picker("Voice", selection: $voice.voiceChoice) {
                    ForEach(VoiceChoice.allCases) { choice in Text(choice.title).tag(choice) }
                }
                .labelsHidden().accessibilityLabel("Which voice OMNIS talks in")
                HStack {
                    Text(voice.voiceName).font(.system(size: 12))
                    Spacer()
                    Button("Hear it") { voice.sampleVoice() }.controlSize(.small)
                }
                Picker("Pace", selection: $voice.speed) {
                    ForEach(VoiceModel.speeds, id: \.value) { pace in Text(pace.title).tag(pace.value) }
                }
                .pickerStyle(.segmented).labelsHidden().accessibilityLabel("How fast OMNIS talks")
                Text(voiceHelp).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if voice.voiceChoice.helperVoice == nil {
                Button("Open Accessibility Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess") { NSWorkspace.shared.open(url) }
                }
                .controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}
