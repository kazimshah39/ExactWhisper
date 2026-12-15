import AVFoundation
import Darwin
import Foundation

/// Turns the first audio track into the same PCM WAV used for dictation, without loading the whole file.
struct FileSpeechInput: Sendable {
    static let appleLimit = 60 * 60
    // 12 minutes of 16 kHz mono Int16 stays below the 24 MB plugin/API limit, including the WAV header.
    static let otherEngineLimit = 12 * 60
    private static let sampleRate = 16_000

    let url: URL
    let seconds: Double
    private let revision: Revision

    private struct Revision: Equatable, Sendable {
        let bytes: off_t
        let device: dev_t
        let inode: ino_t
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ url: URL) throws {
            // The filesystem change time also moves when a writer restores the old mtime.
            // Read fresh metadata; the picker may hold cached values.
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else {
                throw FileInputError.notAFile
            }
            bytes = info.st_size
            device = info.st_dev
            inode = info.st_ino
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    @concurrent static func open(_ url: URL) async throws -> Self {
        guard url.isFileURL else { throw FileInputError.notAFile }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let resolved = url.resolvingSymlinksInPath()
            let revision = try Revision(resolved)
            let (_, _, seconds) = try await track(in: resolved)
            let input = Self(url: url, seconds: seconds, revision: revision)
            try input.checkRevision(of: resolved)
            return input
        } catch let error as FileInputError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw FileInputError.unreadable
        }
    }

    func durationProblem(limit: Int) -> FileInputError? {
        seconds > Double(limit) ? .tooLong(minutes: limit / 60) : nil
    }

    @concurrent func writeWAV(to destination: URL, limit: Int) async throws {
        if let problem = durationProblem(limit: limit) { throw problem }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let source = url.resolvingSymlinksInPath()
        do {
            try checkRevision(of: source)
            let (asset, track, seconds) = try await Self.track(in: source)
            guard seconds <= Double(limit) else { throw FileInputError.tooLong(minutes: limit / 60) }
            try Task.checkCancellation()
            try await Self.decode(asset, track: track, to: destination, limit: limit)
            try checkRevision(of: source)
        } catch let error as FileInputError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw FileInputError.unreadable
        }
    }

    private func checkRevision(of source: URL) throws {
        guard url.resolvingSymlinksInPath() == source, (try? Revision(source)) == revision else {
            throw FileInputError.changed
        }
    }

    private static func track(in source: URL) async throws -> (AVURLAsset, AVAssetTrack, Double) {
        let asset = AVURLAsset(url: source, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw FileInputError.noAudio
        }
        let duration = try await track.load(.timeRange).duration.seconds
        guard duration.isFinite, duration > 0 else { throw FileInputError.noAudio }
        return (asset, track, duration)
    }

    private static func decode(_ asset: AVURLAsset, track: AVAssetTrack, to destination: URL, limit: Int) async throws {
        let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                channels: 1, interleaved: true)!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcm.settings)
        guard reader.canAdd(output) else { throw FileInputError.unreadable }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: destination, settings: pcm.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        } catch { throw FileInputError.storage }
        defer { file.close() }
        let capacity = 4096
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(capacity)) else {
            throw FileInputError.storage
        }
        var frames = 0
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            guard sample.sampleCount <= limit * sampleRate - frames else {
                throw FileInputError.tooLong(minutes: limit / 60)
            }
            guard let data = CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>(sample),
                  let format = data.formatDescription?.audioStreamBasicDescription,
                  format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == Double(sampleRate),
                  format.mChannelsPerFrame == 1, format.mBytesPerFrame == 2 else {
                throw FileInputError.unreadable
            }
            for start in stride(from: 0, to: sample.sampleCount, by: capacity) {
                try Task.checkCancellation()
                let end = min(start + capacity, sample.sampleCount)
                buffer.frameLength = AVAudioFrameCount(end - start)
                try data.copyPCMData(fromRange: start..<end, into: buffer.mutableAudioBufferList)
                do { try file.write(from: buffer) }
                catch { throw FileInputError.storage }
            }
            frames += sample.sampleCount
        }
        try Task.checkCancellation()
        guard reader.status != .failed, reader.status != .cancelled else { throw FileInputError.unreadable }
        guard frames > 0 else { throw FileInputError.noAudio }
    }
}

enum FileInputError: LocalizedError, Equatable {
    case notAFile, unreadable, noAudio, changed, storage
    case tooLong(minutes: Int)

    var errorDescription: String? {
        switch self {
        case .notAFile: "Choose a saved audio or video file."
        case .unreadable: "Couldn’t read this audio. Try a WAV, MP3, M4A, Opus, MP4, or MOV file."
        case .noAudio: "This file doesn’t have a readable audio track."
        case .changed: "The file changed or moved. Choose it again before transcribing."
        case .storage: "Couldn’t prepare the audio. Check available space on this Mac and try again."
        case .tooLong(let minutes): "The file limit for this choice is \(minutes) minutes. Trim the file or choose another transcription option."
        }
    }
}
