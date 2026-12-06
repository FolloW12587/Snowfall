import SwiftUI

struct MenuBarSettings: View {
    @State private var selectedPreset: SnowPreset = Settings.shared.currentPreset
    @State private var minSpeed: Float = Settings.shared.snowflakeSpeedRange.lowerBound
    @State private var maxSpeed: Float = Settings.shared.snowflakeSpeedRange.upperBound
    @State private var minSize: Float = Settings.shared.snowflakeSizeRange.lowerBound
    @State private var maxSize: Float = Settings.shared.snowflakeSizeRange.upperBound
    @State private var maxSnowflakes: Float = Float(Settings.shared.maxSnowflakes)
    @State private var windowInteraction: Bool = Settings.shared.windowInteraction
    @State private var snowAccumulationEnabled: Bool = Settings.shared.snowAccumulationEnabled
    @State private var windStrength: Float = Settings.shared.windStrength * 100
    @State private var snowDepth: Float = Settings.shared.snowDepth * 100
    @State private var fogDensity: Float = Settings.shared.fogDensity * 100
    @State private var fogSpeed: Float = Settings.shared.fogSpeed * 100
    @State private var displayMode: DisplayMode = Settings.shared.displayMode
    @State private var selectedDisplays: Set<String> = Settings.shared.selectedMonitors
    
    @State private var allDisplays: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // --- PRESETS ---
            HStack {
                Text("Режим:")
                    .fontWeight(.medium)
                Spacer()
                Picker("", selection: $selectedPreset) {
                    ForEach(SnowPreset.allCases, id: \.self) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                .labelsHidden()
                .frame(width: 160)
                .onChange(of: selectedPreset) { newPreset in
                    if newPreset != .custom {
                        applyPreset(newPreset)
                    } else {
                        Settings.shared.currentPreset = .custom
                        Settings.shared.save()
                    }
                }
            }

            Divider()

            // --- SPEED ---
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Скорость")
                    Spacer()
                    Text(String(format: "%.1f - %.1f", minSpeed, maxSpeed))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Min").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $minSpeed, in: 0.1...8.0) { _ in
                        switchToCustom()
                    }
                }

                HStack {
                    Text("Max").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $maxSpeed, in: 0.1...8.0) { _ in
                        switchToCustom()
                    }
                }
            }

            // --- SIZE ---
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Размер")
                    Spacer()
                    Text(String(format: "%.0f - %.0f", minSize, maxSize))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Min").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $minSize, in: 1...25) { _ in
                        switchToCustom()
                    }
                }

                HStack {
                    Text("Max").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $maxSize, in: 1...25) { _ in
                        switchToCustom()
                    }
                }
            }

            // --- DEPTH ---
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Глубина")
                    Spacer()
                    Text("\(Int(snowDepth))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Slider(value: $snowDepth, in: 0...100)
                Text("Больше мелких далёких снежинок")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // --- COUNT ---
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Количество")
                    Spacer()
                    Text("\(Int(maxSnowflakes))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Slider(value: $maxSnowflakes, in: 100...10000) { _ in
                    switchToCustom()
                }
            }

            // --- WIND ---
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Сила ветра")
                    Spacer()
                    Text("\(Int(windStrength))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Slider(value: $windStrength, in: 0...500) { _ in
                    switchToCustom()
                }
            }

            // --- FOG ---
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Белая пелена")
                    Spacer()
                    Text("\(Int(fogDensity))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Slider(value: $fogDensity, in: 0...100)
                Text("Дальний снег и дымка, над активным окном не видны")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Скорость пелены")
                    Spacer()
                    Text("\(Int(fogSpeed))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $fogSpeed, in: 0...300)
            }

            Divider()

            Toggle("Взаимодействие с окнами", isOn: $windowInteraction)
            Toggle("Накопление сугробов", isOn: $snowAccumulationEnabled)
                .disabled(!windowInteraction)
            Text("Снег собирается на верхней кромке активного окна")
                .font(.caption)
                .foregroundStyle(.secondary)
            
            VStack(alignment: .leading, spacing: 4) {
                Picker(selection: $displayMode, label: Text("Мониторы:")) {
                    Text("Все").tag(DisplayMode.allMonitors)
                    Text("Выбранные").tag(DisplayMode.selected)
                }.pickerStyle(RadioGroupPickerStyle())
                

                if displayMode == .selected {
                    ForEach(allDisplays, id: \.self) { display in
                        Toggle(display, isOn: Binding(get: {selectedDisplays.contains(display)}, set: { _, _ in
                            if selectedDisplays.contains(display) {
                                selectedDisplays.remove(display)
                            } else {
                                selectedDisplays.insert(display)
                            }
                        }))
                    }
                }
            }

            HStack {
                Button("Сбросить") {
                    applyPreset(.comfort)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)

                Spacer()

                Button("Выход") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 5)
        }
        .padding()
        .frame(width: 300)
        .onChange(of: minSpeed) { _ in updateSettings() }
        .onChange(of: maxSpeed) { _ in updateSettings() }
        .onChange(of: minSize) { _ in updateSettings() }
        .onChange(of: maxSize) { _ in updateSettings() }
        .onChange(of: maxSnowflakes) { _ in updateSettings() }
        .onChange(of: windStrength) { _ in updateSettings() }
        .onChange(of: snowDepth) { _ in updateSettings() }
        .onChange(of: fogDensity) { _ in updateSettings() }
        .onChange(of: fogSpeed) { _ in updateSettings() }
        .onChange(of: windowInteraction) { val in
            Settings.shared.windowInteraction = val
            Settings.shared.save()
        }
        .onChange(of: snowAccumulationEnabled) { val in
            Settings.shared.snowAccumulationEnabled = val
            Settings.shared.save()
        }
        .onChange(of: selectedDisplays) { _ in
            updateSettings()
            NotificationCenter.default.post(name: .screenSettingsDidChange, object: nil)
        }
        .onChange(of: displayMode) { _ in
            updateSettings()
            NotificationCenter.default.post(name: .screenSettingsDidChange, object: nil)
        }
        .onAppear {
            loadValues()
        }
    }

    // MARK: - Helpers

    private func switchToCustom() {
        guard selectedPreset != .custom else { return }
        selectedPreset = .custom
        Settings.shared.currentPreset = .custom
        Settings.shared.save()
    }

    private func applyPreset(_ preset: SnowPreset) {
        Settings.shared.applyPreset(preset)
        loadValues()
    }

    private func updateSettings() {
        if minSpeed > maxSpeed { maxSpeed = minSpeed }
        if minSize > maxSize { maxSize = minSize }

        Settings.shared.snowflakeSpeedRange = minSpeed...maxSpeed
        Settings.shared.snowflakeSizeRange = minSize...maxSize
        Settings.shared.maxSnowflakes = Int(maxSnowflakes)
        Settings.shared.windStrength = windStrength / 100
        Settings.shared.snowDepth = snowDepth / 100
        Settings.shared.fogDensity = fogDensity / 100
        Settings.shared.fogSpeed = fogSpeed / 100
        Settings.shared.displayMode = displayMode
        Settings.shared.selectedMonitors = selectedDisplays
        Settings.shared.save()
    }

    private func loadValues() {
        let s = Settings.shared
        selectedPreset = s.currentPreset
        minSpeed = s.snowflakeSpeedRange.lowerBound
        maxSpeed = s.snowflakeSpeedRange.upperBound
        minSize = s.snowflakeSizeRange.lowerBound
        maxSize = s.snowflakeSizeRange.upperBound
        maxSnowflakes = Float(s.maxSnowflakes)
        snowDepth = s.snowDepth * 100
        windowInteraction = s.windowInteraction
        snowAccumulationEnabled = s.snowAccumulationEnabled
        windStrength = s.windStrength * 100
        fogDensity = s.fogDensity * 100
        fogSpeed = s.fogSpeed * 100
        displayMode = s.displayMode
        selectedDisplays = s.selectedMonitors
        
        allDisplays = NSScreen.screens.map(\.localizedName)
    }
}
