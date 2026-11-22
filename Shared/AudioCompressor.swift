import AVFoundation

/// Makes a small AAC copy of a recording for upload. A minute of 16 kHz WAV is about
/// 1.9 MB; the copy is roughly an eighth of that, which matters on a weak connection.
enum AudioCompressor {
    /// Below this size the upload is already quick and encoding is not worth it.
    static let minimumBytes = 200_000
    /// Plenty for speech recognition at 16 kHz mono.
    static let bitRate = 32_000

    /// Returns a temporary `.m4a` copy, or nil when the file is small, unreadable, or
    /// encoding fails or does not help. The caller uploads the original then, and
    /// deletes the copy when done.
    static func compressedCopy(of wavURL: URL, minimumBytes: Int = AudioCompressor.minimumBytes) -> URL? {
        let size = (try? FileManager.default.attributesOfItem(atPath: wavURL.path))?[.size] as? Int ?? 0
        guard size >= minimumBytes else { return nil }
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).m4a")
        do {
            let input = try AVAudioFile(forReading: wavURL)
            let format = input.processingFormat
            guard input.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else { return nil }
            // Scoped so the file is finalised before its size is checked.
            do {
                let output = try AVAudioFile(
                    forWriting: outputURL,
                    settings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: format.sampleRate,
                        AVNumberOfChannelsKey: format.channelCount,
                        AVEncoderBitRateKey: bitRate,
                    ],
                    commonFormat: format.commonFormat,
                    interleaved: format.isInterleaved
                )
                while input.framePosition < input.length {
                    try input.read(into: buffer)
                    guard buffer.frameLength > 0 else { break }
                    try output.write(from: buffer)
                }
            }
            let compressedSize = (try? FileManager.default.attributesOfItem(atPath: outputURL.path))?[.size] as? Int ?? 0
            guard compressedSize > 0, compressedSize < size else {
                try? FileManager.default.removeItem(at: outputURL)
                return nil
            }
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            return nil
        }
    }
}
