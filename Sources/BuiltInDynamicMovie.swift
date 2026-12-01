import Foundation

enum BuiltInDynamicMovie {
    static func url(provider: String, configuration: Any?, options: Any?,
                    portrait: Bool, darkAppearance: Bool) -> URL? {
        guard provider == "com.apple.wallpaper.choice.sonoma"
                || provider == "com.apple.wallpaper.extension.sonoma" else { return nil }

        // Sonoma ships a distinct original movie for each appearance and orientation.
        let values = dictionary(options)?["values"] as? [String: Any]
        let config = dictionary(configuration)
        let mode = pickerID(values?["appearance"])
            ?? pickerID(values?["appearanceMode"])
            ?? (config?["appearance"] as? String)
        let dark: Bool
        switch mode?.lowercased() {
        case "dark": dark = true
        case "light": dark = false
        default: dark = darkAppearance
        }
        let look = dark ? "Dark" : "Light"
        let layout = portrait ? "Portrait" : "Landscape"
        let folder = URL(fileURLWithPath: "/System/Library/Desktop Pictures/.wallpapers/Sonoma",
                         isDirectory: true)
        let file = folder.appendingPathComponent("Sonoma Graphic \(look) \(layout).mov")
        return FileManager.default.isReadableFile(atPath: file.path) ? file : nil
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        if let blob = value as? Data {
            return (try? PropertyListSerialization.propertyList(from: blob, format: nil)) as? [String: Any]
        }
        return value as? [String: Any]
    }

    private static func pickerID(_ entry: Any?) -> String? {
        guard let option = entry as? [String: Any],
              let picker = option["picker"] as? [String: Any],
              let selection = picker["_0"] as? [String: Any] else { return nil }
        return selection["id"] as? String
    }
}
