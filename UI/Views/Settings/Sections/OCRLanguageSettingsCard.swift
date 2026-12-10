import SwiftUI
import Shared
import App
import Processing

/// Settings > Power: the languages Vision OCR reads (`ocrRecognitionLanguages`, default `zh-Hans,en-US`). OCR
/// reads the setting at launch, so a change takes effect after a restart.
extension SettingsView {

    static let ocrLanguagePresets: [(label: String, codes: String)] = [
        ("Chinese (Simplified) + English", "zh-Hans,en-US"),
        ("English", "en-US"),
        ("Chinese (Traditional) + English", "zh-Hant,en-US"),
        ("Japanese + English", "ja-JP,en-US"),
        ("Korean + English", "ko-KR,en-US"),
    ]

    @ViewBuilder
    var ocrLanguagesCard: some View {
        ModernSettingsCard(title: "OCR Languages", icon: "character.book.closed") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Vision reads these languages, in order. With more than one it detects the language of each text block. Apps whose accessibility text is used instead of OCR are not affected.")
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Menu {
                    ForEach(Self.ocrLanguagePresets, id: \.codes) { preset in
                        Button {
                            ocrLanguagesDraft = preset.codes
                            applyOCRLanguagesDraft()
                        } label: {
                            if normalizedOCRLanguages(ocrRecognitionLanguagesRaw) == preset.codes {
                                Label(preset.label, systemImage: "checkmark")
                            } else {
                                Text(preset.label)
                            }
                        }
                    }
                } label: {
                    Text(ocrLanguagePresetTitle)
                        .font(.retraceCalloutMedium)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                HStack(spacing: 8) {
                    TextField("Language codes, for example zh-Hans,en-US", text: $ocrLanguagesDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit { applyOCRLanguagesDraft() }
                    Button("Apply") { applyOCRLanguagesDraft() }
                        .disabled(normalizedOCRLanguages(ocrLanguagesDraft) == normalizedOCRLanguages(ocrRecognitionLanguagesRaw))
                }

                if let ocrLanguagesNote {
                    Text(ocrLanguagesNote)
                        .font(.retraceCaption2)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if showOCRLanguagesRestartNote {
                    HStack(spacing: 8) {
                        Text("Restart Retrace to read new screens in these languages.")
                            .font(.retraceCaption)
                            .foregroundColor(.retraceSecondary)
                        Spacer()
                        Button(action: restartApp) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10))
                                Text("Restart")
                                    .font(.retraceCaption)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.retraceAccent)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.retraceAccent.opacity(0.1))
                    .cornerRadius(6)
                }
            }
        }
        .onAppear {
            if ocrLanguagesDraft.isEmpty {
                ocrLanguagesDraft = normalizedOCRLanguages(ocrRecognitionLanguagesRaw)
            }
        }
    }

    private var ocrLanguagePresetTitle: String {
        let current = normalizedOCRLanguages(ocrRecognitionLanguagesRaw)
        return Self.ocrLanguagePresets.first { $0.codes == current }?.label ?? "Custom: \(current)"
    }

    /// The stored or typed codes as OCR will parse them, comma-separated.
    func normalizedOCRLanguages(_ raw: String) -> String {
        ProcessingConfig.resolvedRecognitionLanguages(stored: raw).joined(separator: ",")
    }

    /// Stores the typed codes that Vision can read and asks for a restart. Codes Vision does not know are dropped
    /// with a note, so OCR never receives a language it would refuse.
    func applyOCRLanguagesDraft() {
        let requested = ProcessingConfig.resolvedRecognitionLanguages(stored: ocrLanguagesDraft)
        let typed = ocrLanguagesDraft
        Task { @MainActor in
            let usable = await Task.detached(priority: .userInitiated) {
                VisionOCR.supportedRecognitionLanguages(from: requested)
            }.value
            let value = usable.joined(separator: ",")
            let typedCodes = typed
                .split(whereSeparator: { ",; \n".contains($0) })
                .map { String($0) }
            let dropped = typedCodes.filter { code in
                !usable.contains { $0.caseInsensitiveCompare(code) == .orderedSame }
                    && !usable.contains { $0.lowercased().hasPrefix(code.lowercased() + "-") }
            }
            ocrLanguagesNote = dropped.isEmpty
                ? nil
                : "Vision cannot read \(dropped.joined(separator: ", ")); using \(usable.joined(separator: ", "))."
            ocrLanguagesDraft = value
            guard value != normalizedOCRLanguages(ocrRecognitionLanguagesRaw) else { return }
            ocrRecognitionLanguagesRaw = value
            showOCRLanguagesRestartNote = true
            recordSettingsValueChanged(ProcessingConfig.recognitionLanguagesPreferenceKey, value: value, source: "settings.power")
        }
    }
}
