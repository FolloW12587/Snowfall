import Foundation

enum DisplayMode: String, CaseIterable, Codable {
    case allMonitors = "На всех мониторах"
    case selected = "На выбранных мониторах"
}

enum SnowPreset: String, CaseIterable, Codable {
    case light = "Лёгкий снег"
    case comfort = "Комфортный фон"
    case blizzard = "Метель"
    case custom = "Свой"
}

final class Settings: Codable {
    static let shared = Settings()

    var currentPreset: SnowPreset = .comfort
    var isPaused: Bool = false
    var displayMode: DisplayMode = .allMonitors
    var selectedMonitors: Set<String> = []
    var pauseInFullscreen: Bool = true
    var snowflakeSizeRange: ClosedRange<Float> = 3...10
    var maxSnowflakes = 2000
    var snowflakeSpeedRange: ClosedRange<Float> = 0.5...3.0
    var windStrength: Float = 1.0
    var meltingSpeed: Float = 0.05
    var windowInteraction: Bool = true
    var fogDensity: Float = 0
    var fogSpeed: Float = 1.5
    var snowAccumulationEnabled: Bool = false
    /// 0...1: how strongly flake sizes lean towards small, distant flakes.
    var snowDepth: Float = 0.5

    /// Exponent of the size distribution: 1 = uniform, 3 = mostly small flakes.
    var sizeExponent: Float { 1 + 2 * snowDepth }

    private enum CodingKeys: String, CodingKey {
        case currentPreset, isPaused, displayMode, selectedMonitors, pauseInFullscreen
        case snowflakeSizeRange, maxSnowflakes, snowflakeSpeedRange, windStrength, meltingSpeed
        case windowInteraction, fogDensity, fogSpeed, snowAccumulationEnabled, snowDepth
    }

    private init() {
        load()
    }

    required init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        currentPreset = try values.decodeIfPresent(SnowPreset.self, forKey: .currentPreset) ?? .comfort
        isPaused = try values.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        displayMode = try values.decodeIfPresent(DisplayMode.self, forKey: .displayMode) ?? .allMonitors
        selectedMonitors = try values.decodeIfPresent(Set<String>.self, forKey: .selectedMonitors) ?? []
        pauseInFullscreen = try values.decodeIfPresent(Bool.self, forKey: .pauseInFullscreen) ?? true
        snowflakeSizeRange = try values.decodeIfPresent(ClosedRange<Float>.self, forKey: .snowflakeSizeRange) ?? 3...10
        maxSnowflakes = try values.decodeIfPresent(Int.self, forKey: .maxSnowflakes) ?? 2000
        snowflakeSpeedRange = try values.decodeIfPresent(ClosedRange<Float>.self, forKey: .snowflakeSpeedRange) ?? 0.5...3.0
        windStrength = try values.decodeIfPresent(Float.self, forKey: .windStrength) ?? 1.0
        meltingSpeed = try values.decodeIfPresent(Float.self, forKey: .meltingSpeed) ?? 0.05
        windowInteraction = try values.decodeIfPresent(Bool.self, forKey: .windowInteraction) ?? true
        fogDensity = try values.decodeIfPresent(Float.self, forKey: .fogDensity) ?? 0
        fogSpeed = try values.decodeIfPresent(Float.self, forKey: .fogSpeed) ?? 1.5
        snowAccumulationEnabled = try values.decodeIfPresent(Bool.self, forKey: .snowAccumulationEnabled) ?? false
        snowDepth = try values.decodeIfPresent(Float.self, forKey: .snowDepth) ?? 0.5
    }

    func applyPreset(_ preset: SnowPreset) {
        currentPreset = preset
        preset.apply(to: self)
        save()
    }

    func reset() {
        UserDefaults.standard.dictionaryRepresentation().keys.forEach {
            UserDefaults.standard.removeObject(forKey: $0)
        }
        load()
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: "settings")
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: "settings"),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
            applyPreset(.comfort)
            return
        }

        currentPreset = settings.currentPreset
        isPaused = settings.isPaused
        displayMode = settings.displayMode
        pauseInFullscreen = settings.pauseInFullscreen
        snowflakeSizeRange = settings.snowflakeSizeRange
        maxSnowflakes = settings.maxSnowflakes
        snowflakeSpeedRange = settings.snowflakeSpeedRange
        windStrength = settings.windStrength
        meltingSpeed = settings.meltingSpeed
        windowInteraction = settings.windowInteraction
        selectedMonitors = settings.selectedMonitors
        fogDensity = settings.fogDensity
        fogSpeed = settings.fogSpeed
        snowAccumulationEnabled = settings.snowAccumulationEnabled
        snowDepth = settings.snowDepth
    }
}

extension SnowPreset {
    func apply(to settings: Settings) {
        switch self {
        case .light:
            settings.maxSnowflakes = 800
            settings.snowflakeSpeedRange = 0.2...1.5
            settings.snowflakeSizeRange = 2...12
            settings.windStrength = 0.5

        case .comfort:
            settings.maxSnowflakes = 2000
            settings.snowflakeSpeedRange = 0.5...3.0
            settings.snowflakeSizeRange = 3...15
            settings.windStrength = 1.0

        case .blizzard:
            settings.maxSnowflakes = 6000
            settings.snowflakeSpeedRange = 2.0...8.0
            settings.snowflakeSizeRange = 2...20
            settings.windStrength = 4.0

        case .custom:
            break
        }
    }
}
