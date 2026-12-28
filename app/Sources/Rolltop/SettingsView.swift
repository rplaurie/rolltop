import RolltopEditor
import RolltopNotes
import SwiftUI

/// The Settings window: font, text size and theme. Changes apply at once.
struct SettingsView: View {
    @Bindable var settings: AppearanceSettings

    var body: some View {
        Form {
            Picker("Font", selection: $settings.font) {
                ForEach(EditorFont.allCases) { font in
                    Text(font.name)
                        .font(Font(font.sample(size: 15)))
                        .tag(font)
                }
            }
            .pickerStyle(.radioGroup)
            .padding(.bottom, 12)

            LabeledContent("Text size") {
                HStack {
                    Slider(value: $settings.textSize, in: AppearanceSettings.textSizes)
                        .labelsHidden()
                        .accessibilityLabel("Text size")
                        .accessibilityValue("\(Int(settings.textSize)) points")
                    Text("\(Int(settings.textSize)) pt")
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .padding(.bottom, 12)

            Picker("Theme", selection: $settings.theme) {
                Text("System").tag(Theme.system)
                Text("Light").tag(Theme.light)
                Text("Dark").tag(Theme.dark)
            }
            .pickerStyle(.segmented)
        }
        .padding(24)
        .frame(width: 420)
        .fixedSize()
        .containerBackground(Color(nsColor: Palette.paper), for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
    }
}
