import Foundation

/// Writes 16-bit mono PCM to a WAV file as it arrives, so the audio is on disk even if
/// the process dies mid-recording. `repairHeader` fixes the sizes of an unfinished file.
final class WAVWriter {
    static let headerSize = 44

    let url: URL
    let sampleRate: Int
    private let handle: FileHandle
    private(set) var dataBytes = 0

    var duration: TimeInterval {
        Double(dataBytes) / Double(sampleRate * 2)
    }

    init(url: URL, sampleRate: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: WAVFile.header(sampleRate: sampleRate, dataBytes: 0))
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        do {
            try handle.write(contentsOf: pcm)
            dataBytes += pcm.count
        } catch {
            // Disk full or handle closed: keep what was written so far.
        }
    }

    func finish() {
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: WAVFile.header(sampleRate: sampleRate, dataBytes: dataBytes))
            try handle.close()
        } catch {
            try? handle.close()
        }
    }
}

enum WAVFile {
    static func header(sampleRate: Int, dataBytes: Int) -> Data {
        var data = Data()
        func append(_ string: String) { data.append(Data(string.utf8)) }
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(clamping: value).littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(clamping: value).littleEndian) { data.append(contentsOf: $0) } }
        append("RIFF")
        append32(36 + dataBytes)
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1) // PCM
        append16(1) // mono
        append32(sampleRate)
        append32(sampleRate * 2)
        append16(2)
        append16(16)
        append("data")
        append32(dataBytes)
        return data
    }

    /// Rewrites the size fields of a file whose recording never finished cleanly.
    /// Returns the audio duration, or nil when the file holds no audio.
    @discardableResult
    static func repairHeader(at url: URL) -> TimeInterval? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > WAVWriter.headerSize,
              let handle = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? handle.close() }
        guard let existing = try? handle.read(upToCount: WAVWriter.headerSize), existing.count == WAVWriter.headerSize else {
            return nil
        }
        let sampleRate = Int(existing.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        guard sampleRate > 0 else { return nil }
        let dataBytes = (size - WAVWriter.headerSize) & ~1
        let correct = header(sampleRate: sampleRate, dataBytes: dataBytes)
        if existing != correct {
            try? handle.seek(toOffset: 0)
            try? handle.write(contentsOf: correct)
        }
        return Double(dataBytes) / Double(sampleRate * 2)
    }
}
