import Foundation
import System
import zlib

/// Writes a .zip file from front to back. Every file is compressed in memory first, so nothing
/// but the .zip file itself reaches the disk.
///
/// Names are marked as UTF-8. Dates are stored three times: in the local time that every
/// program reads, to 2 seconds, and to the second in two extra fields. Finder and ditto read
/// only the old "UX" one, and other programs the "extended timestamp", which also has the date
/// of creation. Files are for their owner only, as far as the program that unpacks them
/// goes by that.
struct ZipWriter {
    /// The file, or a part of it, would be larger than this writer can describe.
    struct TooLarge: Error {}

    private let file: FileDescriptor
    /// For the dates in local time.
    private let calendar: Calendar
    private var offset: UInt64 = 0
    private var directory = Data()
    private var count: UInt64 = 0

    /// Writes to an empty file, which the caller closes.
    init(to file: FileDescriptor, timeZone: TimeZone = .current) {
        self.file = file
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    /// `path` has "/" between its parts, and none at the start.
    mutating func addFile(_ path: String, contents: Data, modified: Date, created: Date? = nil) throws {
        let compressed = contents.isEmpty ? nil : try? (contents as NSData).compressed(using: .zlib) as Data
        if let compressed, compressed.count < contents.count {
            try add(path, stored: compressed, method: 8, contents: contents, mode: 0o100600, modified, created)
        } else {
            try add(path, stored: contents, method: 0, contents: contents, mode: 0o100600, modified, created)
        }
    }

    /// Makes a folder. Those that aren't empty don't need it.
    mutating func addFolder(_ path: String, modified: Date) throws {
        try add(path + "/", stored: Data(), method: 0, contents: Data(), mode: 0o040700, modified, nil)
    }

    private mutating func add(
        _ path: String, stored: Data, method: UInt16, contents: Data, mode: UInt32, _ modified: Date, _ created: Date?
    ) throws {
        let name = Data(path.utf8)
        guard let nameLength = UInt16(exactly: name.count), let start = UInt32(exactly: offset),
              let size = UInt32(exactly: contents.count), let storedSize = UInt32(exactly: stored.count)
        else { throw TooLarge() }

        // What the file's own header and its line in the directory have in common.
        var common = Data()
        common.append(UInt16(20)) // needs version 2.0
        common.append(UInt16(0x0800)) // the name is UTF-8
        common.append(method)
        let (date, time) = localDate(modified)
        common.append(time)
        common.append(date)
        common.append(Self.checksum(of: contents))
        common.append(storedSize)
        common.append(size)
        common.append(nameLength)

        let times = [modified, created].map { $0.flatMap { Int32(exactly: $0.timeIntervalSince1970.rounded(.down)) } }
        let extra = Self.timestamps(modified: times[0], created: times[1], inDirectory: false)
        var header = Data()
        header.append(UInt32(0x0403_4B50))
        header += common
        header.append(UInt16(extra.count))
        header += name + extra
        try write(header + stored)

        let directoryExtra = Self.timestamps(modified: times[0], created: times[1], inDirectory: true)
        directory.append(UInt32(0x0201_4B50))
        directory.append(UInt16(3 << 8 | 20)) // made on Unix, which gives `mode` its meaning
        directory += common
        directory.append(UInt16(directoryExtra.count))
        directory.append(UInt16(0)) // no comment
        directory.append(UInt16(0)) // on the first disk
        directory.append(UInt16(0))
        directory.append(mode << 16 | (mode & 0o040000 == 0 ? 0 : 0x10)) // 0x10: a folder on Windows
        directory.append(start)
        directory += name + directoryExtra
        count += 1
    }

    /// Writes the directory, without which the file can't be read.
    mutating func finish() throws {
        let start = offset
        let size = UInt64(directory.count)
        guard let shortStart = UInt32(exactly: start), let shortSize = UInt32(exactly: size) else { throw TooLarge() }
        var end = directory
        let shortCount = UInt16(exactly: count).flatMap { $0 == .max ? nil : $0 }
        if shortCount == nil {
            // More files than the original format can count.
            end.append(UInt32(0x0606_4B50))
            end.append(UInt64(44)) // the size of the rest of this part
            end.append(UInt16(3 << 8 | 45))
            end.append(UInt16(45))
            end.append(UInt32(0))
            end.append(UInt32(0))
            end.append(count)
            end.append(count)
            end.append(size)
            end.append(start)
            end.append(UInt32(0x0706_4B50))
            end.append(UInt32(0))
            end.append(start + size)
            end.append(UInt32(1))
        }
        end.append(UInt32(0x0605_4B50))
        end.append(UInt16(0))
        end.append(UInt16(0))
        end.append(shortCount ?? .max)
        end.append(shortCount ?? .max)
        end.append(shortSize)
        end.append(shortStart)
        end.append(UInt16(0)) // no comment
        try write(end)
        directory = Data()
    }

    private mutating func write(_ data: Data) throws {
        try file.writeAll(data)
        offset += UInt64(data.count)
    }

    private static func checksum(of data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(crc32_z(0, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)) }
    }

    private static func timestamps(modified: Int32?, created: Int32?, inDirectory: Bool) -> Data {
        guard let modified else { return Data() }
        var times = Data()
        times.append(UInt32(bitPattern: modified))
        // The directory has only the first one, but says which ones the header has.
        if let created, !inDirectory { times.append(UInt32(bitPattern: created)) }
        var extra = Data()
        extra.append(UInt16(0x5455))
        extra.append(UInt16(1 + times.count))
        extra.append(contentsOf: [created == nil ? 1 : 1 | 4])
        extra += times
        extra.append(UInt16(0x5855))
        extra.append(UInt16(8))
        extra.append(UInt32(bitPattern: modified)) // last read
        extra.append(UInt32(bitPattern: modified))
        return extra
    }

    /// The format's own date and time, which go from 1980 to 2107.
    private func localDate(_ date: Date) -> (date: UInt16, time: UInt16) {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day, let hour = parts.hour,
              let minute = parts.minute, let second = parts.second, year >= 1980
        else { return (1 << 5 | 1, 0) }
        if year > 2107 { return (127 << 9 | 12 << 5 | 31, 0) }
        return (UInt16((year - 1980) << 9 | month << 5 | day), UInt16(hour << 11 | minute << 5 | second / 2))
    }
}

private extension Data {
    /// Everything in a .zip file has its lowest byte first.
    mutating func append(_ number: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: number.littleEndian) { append(contentsOf: $0) }
    }
}
