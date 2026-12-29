import Foundation

/// Turns titles into the names of files and folders that macOS and Windows can both store.
///
/// Two names in one folder never differ only in capitals or in how Unicode spells them,
/// because a disk may take them for the same file. The later one gets a number.
struct ExportNames {
    /// Long enough for a title, and short enough to leave room for a number, an ending and
    /// the folders around it.
    private static let maxLength = 80
    private static let maxBytes = 160

    /// The names in each folder, in the form of `key`.
    private var taken: [String: Set<String>] = [:]
    /// The next number to try for a name that is taken, by folder and name.
    private var numbers: [[String]: Int] = [:]

    /// A name for something in `folder` that nothing else there has. It ends with `ending`,
    /// which can't be cut off.
    mutating func name(for title: String, ending: String = "", in folder: String) -> String {
        let stem = Self.safeName(title)
        let id = [folder, Self.key(stem), ending]
        var number = numbers[id] ?? 1
        while true {
            let name = (number == 1 ? stem : "\(stem) \(number)") + ending
            number += 1
            if taken[folder, default: []].insert(Self.key(name)).inserted {
                numbers[id] = number
                return name
            }
        }
    }

    /// `title` without what a file name can't have. Never empty, "." or "..".
    static func safeName(_ title: String) -> String {
        var name = ""
        for scalar in title.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar {
            case "/", "\\", ":", "|": name.unicodeScalars.append("-")
            case "?", "*", "\"", "<", ">": break
            // They would show the name in another order, such as "exe.md" as "dm.exe".
            case _ where scalar.properties.isBidiControl: break
            case _ where scalar.properties.isNoncharacterCodePoint: break
            case _ where scalar.properties.isWhitespace || scalar.properties.generalCategory == .control:
                name.unicodeScalars.append(" ")
            default: name.unicodeScalars.append(scalar)
            }
        }
        name = trimmed(name.split(separator: " ").joined(separator: " "))
        name = trimmed(shortened(name))
        // One that nobody can see is no better than none.
        if key(name).isEmpty { return "Untitled" }
        return isReserved(name) ? "_" + name : name
    }

    /// Windows drops spaces and dots at the end, and macOS hides what starts with a dot.
    private static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    }

    private static func shortened(_ name: String) -> String {
        var short = String(name.prefix(maxLength))
        // Some disks store letters and their accents apart, which takes more room.
        while short.decomposedStringWithCanonicalMapping.utf8.count > maxBytes {
            // One character can have any number of accents.
            if short.count == 1 { short.unicodeScalars.removeLast() } else { short.removeLast() }
        }
        return short
    }

    /// Windows keeps these for devices, whatever comes after a dot.
    private static func isReserved(_ name: String) -> Bool {
        let base = name.prefix { $0 != "." }.trimmingCharacters(in: .whitespaces).uppercased()
        if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(base) { return true }
        guard base.hasPrefix("COM") || base.hasPrefix("LPT"), base.count == 4 else { return false }
        return "0123456789¹²³".contains(base.last!)
    }

    /// The same for all names that some disk takes for the same one.
    static func key(_ name: String) -> String {
        var key = ""
        for scalar in name.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars
        where !scalar.properties.isDefaultIgnorableCodePoint {
            // By way of capitals, because "ß" and "ss" have the same ones. "ẞ" gets them only
            // after it was made small.
            key += scalar.properties.uppercaseMapping.lowercased()
        }
        return key.decomposedStringWithCanonicalMapping
    }
}
