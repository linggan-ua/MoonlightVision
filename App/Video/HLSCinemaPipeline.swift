//
//  HLSCinemaPipeline.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import AVFoundation
import CoreMedia
import Foundation
import Network
import UniformTypeIdentifiers
import os

enum HLSCinemaLog {
    private static let queue = DispatchQueue(label: "com.moonlightvision.hls.log", qos: .utility)
    private static let fileURL: URL? = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("hls_debug.log")
    }()

    static func reset() {
        queue.async {
            guard let fileURL else { return }
            try? "".write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    static func write(_ message: String) {
        NSLog("%@", message)
        let ts = String(format: "%.3f", CFAbsoluteTimeGetCurrent())
        let line = "[\(ts)] \(message)\n"
        queue.async {
            guard let fileURL else { return }
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                if let data = line.data(using: .utf8) {
                    try? handle.write(contentsOf: data)
                }
            }
        }
    }
}

/// Thread-safe in-memory store for generated CMAF initialization/media segments
/// and live HLS playlists served to `AVPlayer`.
final class HLSCinemaSegmentStore: @unchecked Sendable {
    enum TrackKind: String {
        case video = "v"
        case audio = "a"
    }

    struct Segment {
        let sequence: Int
        let generation: Int
        let duration: Double
        let data: Data
    }

    private struct State {
        var port: UInt16 = 0
        var videoWidth = 1920
        var videoHeight = 1080
        var frameRate = 60
        var videoInitByGen: [Int: Data] = [:]
        var audioInitByGen: [Int: Data] = [:]
        var videoSegments: [Segment] = []
        var audioSegments: [Segment] = []
        var nextVideoSequence = 0
        var nextAudioSequence = 0
        var videoDiscontinuitySequence = 0
        var audioDiscontinuitySequence = 0
        var audioExpected = false
        var readyNotified = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let maxRetainedSegments = 20
    private let playlistWindowSize = 8
    private let minSegmentsBeforeReady: Int
    private var onStreamReady: (@Sendable (URL) -> Void)?

    init(
        minSegmentsBeforeReady: Int = 2,
        onStreamReady: (@Sendable (URL) -> Void)? = nil
    ) {
        self.minSegmentsBeforeReady = max(1, minSegmentsBeforeReady)
        self.onStreamReady = onStreamReady
    }

    func setOnStreamReady(_ handler: (@Sendable (URL) -> Void)?) {
        let readyURL: URL? = lock.withLock { state in
            onStreamReady = handler
            return makeReadyURLIfReadyLocked(&state)
        }
        if let readyURL {
            handler?(readyURL)
        }
    }

    func setAudioExpected(_ expected: Bool) {
        let readyURL: URL? = lock.withLock { state in
            state.audioExpected = state.audioExpected || expected
            return makeReadyURLIfReadyLocked(&state)
        }
        if let readyURL {
            onStreamReady?(readyURL)
        }
    }

    func configureStream(width: Int, height: Int, frameRate: Int) {
        lock.withLock { state in
            state.videoWidth = max(1, width)
            state.videoHeight = max(1, height)
            state.frameRate = max(1, frameRate)
        }
    }

    func setServerPort(_ port: UInt16) {
        let readyURL: URL? = lock.withLock { state in
            state.port = port
            return makeReadyURLIfReadyLocked(&state)
        }
        if let readyURL {
            onStreamReady?(readyURL)
        }
    }

    func setInitSegment(_ data: Data, kind: TrackKind, generation: Int) {
        let readyURL: URL? = lock.withLock { state in
            switch kind {
            case .video:
                state.videoInitByGen[generation] = data
            case .audio:
                state.audioInitByGen[generation] = data
            }
            return makeReadyURLIfReadyLocked(&state)
        }
        if let readyURL {
            onStreamReady?(readyURL)
        }
    }

    func appendSegment(_ data: Data, duration: Double, kind: TrackKind, generation: Int) {
        let cleanDuration = (duration.isFinite && duration > 0.05) ? duration : 0.5
        let readyURL: URL? = lock.withLock { state in
            switch kind {
            case .video:
                let seq = state.nextVideoSequence
                state.nextVideoSequence += 1
                state.videoSegments.append(
                    Segment(sequence: seq, generation: generation, duration: cleanDuration, data: data)
                )
                trimSegmentsLocked(&state.videoSegments, initMap: &state.videoInitByGen, discontinuitySeq: &state.videoDiscontinuitySequence)
            case .audio:
                let seq = state.nextAudioSequence
                state.nextAudioSequence += 1
                state.audioSegments.append(
                    Segment(sequence: seq, generation: generation, duration: cleanDuration, data: data)
                )
                trimSegmentsLocked(&state.audioSegments, initMap: &state.audioInitByGen, discontinuitySeq: &state.audioDiscontinuitySequence)
            }
            return makeReadyURLIfReadyLocked(&state)
        }
        if let readyURL {
            onStreamReady?(readyURL)
        }
    }

    func reset() {
        lock.withLock { state in
            state.videoInitByGen.removeAll()
            state.audioInitByGen.removeAll()
            state.videoSegments.removeAll()
            state.audioSegments.removeAll()
            state.nextVideoSequence = 0
            state.nextAudioSequence = 0
            state.videoDiscontinuitySequence = 0
            state.audioDiscontinuitySequence = 0
            state.audioExpected = false
            state.readyNotified = false
        }
    }

    func clearCallbacks() {
        lock.withLock { _ in
            onStreamReady = nil
        }
    }

    func asset(for path: String) -> (contentType: String, data: Data)? {
        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        return lock.withLock { state in
            switch cleanPath {
            case "/master.m3u8":
                let playlist = buildMasterPlaylistLocked(state)
                return ("application/vnd.apple.mpegurl", Data(playlist.utf8))
            case "/video.m3u8":
                guard let playlist = buildMediaPlaylistLocked(
                    segments: state.videoSegments,
                    initMap: state.videoInitByGen,
                    kind: .video,
                    discontinuitySequence: state.videoDiscontinuitySequence
                ) else { return nil }
                return ("application/vnd.apple.mpegurl", Data(playlist.utf8))
            case "/audio.m3u8":
                guard let playlist = buildMediaPlaylistLocked(
                    segments: state.audioSegments,
                    initMap: state.audioInitByGen,
                    kind: .audio,
                    discontinuitySequence: state.audioDiscontinuitySequence
                ) else { return nil }
                return ("application/vnd.apple.mpegurl", Data(playlist.utf8))
            default:
                return binaryAssetLocked(for: cleanPath, state: state)
            }
        }
    }

    private func trimSegmentsLocked(
        _ segments: inout [Segment],
        initMap: inout [Int: Data],
        discontinuitySeq: inout Int
    ) {
        while segments.count > maxRetainedSegments {
            let removed = segments.removeFirst()
            if let next = segments.first, next.generation != removed.generation {
                discontinuitySeq += 1
            }
            let stillReferenced = Set(segments.map(\.generation))
            for gen in initMap.keys where !stillReferenced.contains(gen) {
                initMap.removeValue(forKey: gen)
            }
        }
    }

    private func makeReadyURLIfReadyLocked(_ state: inout State) -> URL? {
        guard !state.readyNotified,
              state.port > 0,
              !state.videoInitByGen.isEmpty,
              state.videoSegments.count >= minSegmentsBeforeReady else {
            return nil
        }
        if state.audioExpected &&
            (state.audioInitByGen.isEmpty || state.audioSegments.isEmpty) &&
            state.videoSegments.count < minSegmentsBeforeReady + 2 {
            return nil
        }
        state.readyNotified = true
        return URL(string: "http://127.0.0.1:\(state.port)/master.m3u8")
    }

    private func buildMasterPlaylistLocked(_ state: State) -> String {
        let hasAudio = !state.audioInitByGen.isEmpty && !state.audioSegments.isEmpty
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-INDEPENDENT-SEGMENTS"
        ]
        if hasAudio {
            lines.append(
                "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"Stream Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\""
            )
            lines.append(
                "#EXT-X-STREAM-INF:BANDWIDTH=50000000,RESOLUTION=\(state.videoWidth)x\(state.videoHeight),FRAME-RATE=\(state.frameRate),AUDIO=\"aud\""
            )
        } else {
            lines.append(
                "#EXT-X-STREAM-INF:BANDWIDTH=50000000,RESOLUTION=\(state.videoWidth)x\(state.videoHeight),FRAME-RATE=\(state.frameRate)"
            )
        }
        lines.append("video.m3u8")
        return lines.joined(separator: "\n") + "\n"
    }

    private func buildMediaPlaylistLocked(
        segments: [Segment],
        initMap: [Int: Data],
        kind: TrackKind,
        discontinuitySequence: Int
    ) -> String? {
        let window = Array(segments.suffix(playlistWindowSize))
        guard let first = window.first, initMap[first.generation] != nil else { return nil }

        let maxDuration = window.map(\.duration).max() ?? 1.0
        let targetDuration = max(1, Int(ceil(maxDuration)))
        let totalDuration = window.reduce(0.0) { $0 + $1.duration }

        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(targetDuration)",
            "#EXT-X-MEDIA-SEQUENCE:\(first.sequence)"
        ]
        if totalDuration >= 0.8 {
            lines.append("#EXT-X-START:TIME-OFFSET=-0.5,PRECISE=YES")
        }
        if discontinuitySequence > 0 {
            lines.append("#EXT-X-DISCONTINUITY-SEQUENCE:\(discontinuitySequence)")
        }

        var currentGen: Int?
        for segment in window {
            if let currentGen, currentGen != segment.generation {
                lines.append("#EXT-X-DISCONTINUITY")
            }
            if currentGen != segment.generation {
                currentGen = segment.generation
                lines.append("#EXT-X-MAP:URI=\"init_\(kind.rawValue)_\(segment.generation).mp4\"")
            }
            lines.append(String(format: "#EXTINF:%.3f,", segment.duration))
            lines.append("\(kind.rawValue)_\(segment.generation)_\(segment.sequence).m4s")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func binaryAssetLocked(for path: String, state: State) -> (contentType: String, data: Data)? {
        if path.hasPrefix("/init_v_"), path.hasSuffix(".mp4"),
           let gen = Int(path.dropFirst("/init_v_".count).dropLast(".mp4".count)),
           let data = state.videoInitByGen[gen] {
            return ("video/mp4", data)
        }
        if path.hasPrefix("/init_a_"), path.hasSuffix(".mp4"),
           let gen = Int(path.dropFirst("/init_a_".count).dropLast(".mp4".count)),
           let data = state.audioInitByGen[gen] {
            return ("audio/mp4", data)
        }
        if path.hasPrefix("/v_"), path.hasSuffix(".m4s") {
            let parts = path.dropFirst("/v_".count).dropLast(".m4s".count).split(separator: "_")
            if parts.count == 2,
               let gen = Int(parts[0]),
               let seq = Int(parts[1]),
               let segment = state.videoSegments.first(where: { $0.generation == gen && $0.sequence == seq }) {
                return ("video/iso.segment", segment.data)
            }
        }
        if path.hasPrefix("/a_"), path.hasSuffix(".m4s") {
            let parts = path.dropFirst("/a_".count).dropLast(".m4s".count).split(separator: "_")
            if parts.count == 2,
               let gen = Int(parts[0]),
               let seq = Int(parts[1]),
               let segment = state.audioSegments.first(where: { $0.generation == gen && $0.sequence == seq }) {
                return ("audio/iso.segment", segment.data)
            }
        }
        return nil
    }
}

/// Lightweight localhost HTTP/1.1 server serving in-memory HLS playlists and CMAF
/// segments to `AVPlayer` with `Range` and keep-alive support.
final class HLSCinemaHTTPServer: @unchecked Sendable {
    private let store: HLSCinemaSegmentStore
    private let queue = DispatchQueue(label: "com.moonlightvision.hls.http", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(store: HLSCinemaSegmentStore) {
        self.store = store
    }

    func start() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: .any
            )
            let listener = try NWListener(using: params)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue {
                        HLSCinemaLog.write("[HLS] HTTP server listening on 127.0.0.1:\(port)")
                        self.store.setServerPort(port)
                    }
                case .failed(let error):
                    HLSCinemaLog.write("[HLS] HTTP server failed: \(error.localizedDescription)")
                case .waiting(let error):
                    HLSCinemaLog.write("[HLS] HTTP server waiting: \(error.localizedDescription)")
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        } catch {
            NSLog("[HLS] Failed to start HTTP server: %@", error.localizedDescription)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            for (_, connection) in self.connections {
                connection.cancel()
            }
            self.connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.connections.removeValue(forKey: key)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop(on: connection, buffer: Data())
    }

    private func receiveLoop(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            let delimiter = Data("\r\n\r\n".utf8)
            while let range = accumulated.range(of: delimiter) {
                let headerData = accumulated.subdata(in: 0..<range.lowerBound)
                accumulated.removeSubrange(0..<range.upperBound)
                if let headerText = String(data: headerData, encoding: .utf8) {
                    let keepAlive = self.handleRequest(headerText, on: connection)
                    if !keepAlive {
                        return
                    }
                }
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveLoop(on: connection, buffer: accumulated)
        }
    }

    private func handleRequest(_ headerText: String, on connection: NWConnection) -> Bool {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimple(status: "400 Bad Request", connection: connection, close: true)
            return false
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimple(status: "400 Bad Request", connection: connection, close: true)
            return false
        }
        let method = String(parts[0])
        let path = String(parts[1])
        let wantsClose = lines.contains {
            $0.lowercased().hasPrefix("connection:") && $0.lowercased().contains("close")
        }
        let rangeHeader = lines.first { $0.lowercased().hasPrefix("range:") }

        guard method == "GET" || method == "HEAD" else {
            sendSimple(status: "405 Method Not Allowed", connection: connection, close: wantsClose)
            return !wantsClose
        }
        guard let asset = store.asset(for: path) else {
            HLSCinemaLog.write("[HLS] HTTP 404 \(method) \(path)")
            sendSimple(status: "404 Not Found", connection: connection, close: wantsClose)
            return !wantsClose
        }

        let total = asset.data.count
        var status = "200 OK"
        var body = asset.data
        var extraHeaders = ""

        if let rangeHeader, let byteRange = Self.parseByteRange(rangeHeader, totalLength: total) {
            status = "206 Partial Content"
            body = asset.data.subdata(in: byteRange)
            extraHeaders = "Content-Range: bytes \(byteRange.lowerBound)-\(byteRange.upperBound - 1)/\(total)\r\n"
        }

        var response = "HTTP/1.1 \(status)\r\n"
        response += "Content-Type: \(asset.contentType)\r\n"
        response += "Content-Length: \(body.count)\r\n"
        response += "Accept-Ranges: bytes\r\n"
        response += "Cache-Control: no-cache, no-store\r\n"
        response += "Connection: \(wantsClose ? "close" : "keep-alive")\r\n"
        response += extraHeaders
        response += "\r\n"

        var payload = Data(response.utf8)
        if method == "GET" {
            payload.append(body)
        }
        connection.send(content: payload, completion: .contentProcessed { _ in
            if wantsClose {
                connection.cancel()
            }
        })
        return !wantsClose
    }

    private func sendSimple(status: String, connection: NWConnection, close: Bool) {
        let text = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: \(close ? "close" : "keep-alive")\r\n\r\n"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            if close {
                connection.cancel()
            }
        })
    }

    static func parseByteRange(_ header: String, totalLength: Int) -> Range<Int>? {
        guard totalLength > 0,
              let eqIdx = header.firstIndex(of: "=") else { return nil }
        let spec = header[header.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
        guard !spec.isEmpty, !spec.contains(",") else { return nil }
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }

        if bounds[0].isEmpty {
            guard let suffix = Int(bounds[1]), suffix > 0 else { return nil }
            let start = max(0, totalLength - suffix)
            return start..<totalLength
        }
        guard let start = Int(bounds[0]), start >= 0, start < totalLength else { return nil }
        if bounds[1].isEmpty {
            return start..<totalLength
        }
        guard let rawEnd = Int(bounds[1]), rawEnd >= start else { return nil }
        let end = min(rawEnd + 1, totalLength)
        return start..<end
    }
}

/// Wraps a single `AVAssetWriter` configured for segmented Apple HLS fMP4 output.
final class HLSCinemaTrackMuxer: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let kind: HLSCinemaSegmentStore.TrackKind
    private let generation: Int
    private let store: HLSCinemaSegmentStore
    private let segmentDurationSeconds: Double
    private let queue: DispatchQueue

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var started = false
    private var finished = false

    init?(
        kind: HLSCinemaSegmentStore.TrackKind,
        generation: Int,
        store: HLSCinemaSegmentStore,
        mediaType: AVMediaType,
        outputSettings: [String: Any]?,
        sourceFormatHint: CMFormatDescription?,
        segmentDurationSeconds: Double = 0.5
    ) {
        self.kind = kind
        self.generation = generation
        self.store = store
        self.segmentDurationSeconds = segmentDurationSeconds
        self.queue = DispatchQueue(label: "com.moonlightvision.hls.muxer.\(kind.rawValue).\(generation)")
        super.init()

        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(
            seconds: segmentDurationSeconds,
            preferredTimescale: 600
        )
        writer.initialSegmentStartTime = .zero
        writer.delegate = self

        let input = AVAssetWriterInput(
            mediaType: mediaType,
            outputSettings: outputSettings,
            sourceFormatHint: sourceFormatHint
        )
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            HLSCinemaLog.write("[HLS] Writer cannot add input for \(kind.rawValue) gen=\(generation)")
            return nil
        }
        writer.add(input)
        guard writer.startWriting() else {
            HLSCinemaLog.write("[HLS] Writer failed to start for \(kind.rawValue): \(writer.error?.localizedDescription ?? "-")")
            return nil
        }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.input = input
        self.started = true
        HLSCinemaLog.write("[HLS] Writer started for \(kind.rawValue) gen=\(generation)")
    }

    private var loggedFailure = false
    private var loggedNotReadyCount = 0

    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        queue.sync {
            guard started, !finished,
                  let writer else {
                return false
            }
            if writer.status == .failed {
                if !loggedFailure {
                    loggedFailure = true
                    HLSCinemaLog.write("[HLS] Writer already failed (\(kind.rawValue) gen=\(generation)) err=\(String(describing: writer.error))")
                }
                return false
            }
            guard writer.status == .writing, let input else {
                return false
            }
            guard input.isReadyForMoreMediaData else {
                loggedNotReadyCount += 1
                if loggedNotReadyCount == 1 || loggedNotReadyCount % 30 == 0 {
                    HLSCinemaLog.write("[HLS] Writer input not ready (\(kind.rawValue) gen=\(generation)) count=\(loggedNotReadyCount)")
                }
                return false
            }
            let ok = input.append(sampleBuffer)
            if !ok, !loggedFailure {
                loggedFailure = true
                HLSCinemaLog.write("[HLS] Writer append failed (\(kind.rawValue) gen=\(generation)) status=\(writer.status.rawValue) err=\(String(describing: writer.error))")
            }
            return ok
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.input?.markAsFinished()
            self.writer?.finishWriting {}
            self.writer = nil
            self.input = nil
        }
    }

    func assetWriter(
        _ writer: AVAssetWriter,
        didOutputSegmentData segmentData: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) {
        switch segmentType {
        case .initialization:
            HLSCinemaLog.write("[HLS] Emit init (\(kind.rawValue) gen=\(generation)) bytes=\(segmentData.count)")
            store.setInitSegment(segmentData, kind: kind, generation: generation)
        case .separable:
            let reportedDuration = segmentReport?.trackReports.first?.duration.seconds ?? segmentDurationSeconds
            HLSCinemaLog.write("[HLS] Emit seg (\(kind.rawValue) gen=\(generation)) dur=\(String(format: "%.3f", reportedDuration)) bytes=\(segmentData.count)")
            store.appendSegment(segmentData, duration: reportedDuration, kind: kind, generation: generation)
        @unknown default:
            break
        }
    }
}

/// Limelight `AnyVideoDecoderRenderer` implementation that packages incoming
/// compressed video and decoded PCM audio into an in-memory LL-HLS stream.
@objc final class HLSCinemaVideoRenderer: NSObject, AnyVideoDecoderRenderer, @unchecked Sendable {
    private static let segmentDurationSeconds: Double = 0.5

    private let callbacks: ConnectionCallbacks
    private let store: HLSCinemaSegmentStore
    private let server: HLSCinemaHTTPServer
    private let samplePacker = StreamSampleBufferPacker()
    private let lock = NSLock()

    private var videoFormat: Int32 = 0
    private var videoWidth = 0
    private var videoHeight = 0
    private var frameRate = 60
    private var stopped = false

    private var formatDesc: CMVideoFormatDescription?
    private var masteringDisplayColorVolume: Data?
    private var contentLightLevelInfo: Data?
    private var cachedColorDescription: String?

    private var videoMuxer: HLSCinemaTrackMuxer?
    private var audioMuxer: HLSCinemaTrackMuxer?
    private var videoGeneration = 0
    private var audioGeneration = 0
    private var audioSampleRate = 0
    private var audioChannels = 0

    private var videoBasePTSUs: Int64?
    private var lastVideoPTSUs: Int64 = -1
    private var streamEpochWallTime: CFAbsoluteTime?
    private var lastSegmentAnchorPTSUs: Int64 = 0
    private var lastIDRRequestWallTime: CFAbsoluteTime = 0
    private var audioFrameCursor: Int64 = 0
    private var audioInitialized = false
    private var submittedPicFrames = 0
    private var idrFramesSeen = 0
    private var loggedFirstAudioPCM = false
    private let enablePullLoop: Bool
    private var pullThread: Thread?

    init(
        callbacks: ConnectionCallbacks,
        enablePullLoop: Bool = true,
        onStreamReady: @MainActor @Sendable @escaping (URL) -> Void
    ) {
        self.callbacks = callbacks
        self.enablePullLoop = enablePullLoop
        HLSCinemaLog.reset()
        let store = HLSCinemaSegmentStore(minSegmentsBeforeReady: 2)
        self.store = store
        self.server = HLSCinemaHTTPServer(store: store)
        super.init()
        store.setOnStreamReady { [weak self] url in
            HLSCinemaLog.write("[HLS] Store ready url=\(url.absoluteString)")
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.callbacks.videoContentShown()
                onStreamReady(url)
            }
        }
    }

    func setup(withVideoFormat videoFormat: Int32, width videoWidth: Int32, height videoHeight: Int32, frameRate: Int32) {
        lock.lock()
        self.videoFormat = videoFormat
        self.videoWidth = Int(videoWidth)
        self.videoHeight = Int(videoHeight)
        self.frameRate = Int(frameRate)
        self.stopped = false
        lock.unlock()

        store.configureStream(width: Int(videoWidth), height: Int(videoHeight), frameRate: Int(frameRate))
        HLSCinemaLog.write("[HLS] Renderer setup format=0x\(String(videoFormat, radix: 16)) \(videoWidth)x\(videoHeight)@\(frameRate)")
    }

    func start() {
        HLSCinemaLog.write("[HLS] Renderer start(pull=\(enablePullLoop ? 1 : 0))")
        server.start()
        if enablePullLoop {
            let thread = Thread { [weak self] in
                self?.runPullLoop()
            }
            thread.name = "com.moonlightvision.hls.pull"
            thread.qualityOfService = .userInteractive
            lock.lock()
            let shouldStart = !stopped && pullThread == nil
            if shouldStart {
                pullThread = thread
            }
            lock.unlock()
            if shouldStart {
                thread.start()
            }
        }
        LiRequestIdrFrame()
    }

    func stop() {
        lock.lock()
        stopped = true
        let hadPullThread = pullThread != nil
        pullThread = nil
        let vMuxer = videoMuxer
        let aMuxer = audioMuxer
        videoMuxer = nil
        audioMuxer = nil
        formatDesc = nil
        samplePacker.removeAllParameterSets()
        lock.unlock()

        if hadPullThread {
            LiWakeWaitForVideoFrame()
        }
        vMuxer?.stop()
        aMuxer?.stop()
        store.clearCallbacks()
        server.stop()
        store.reset()
        HLSCinemaLog.write("[HLS] Renderer stopped")
    }

    private var isStoppedFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func runPullLoop() {
        HLSCinemaLog.write("[HLS] Pull loop started")
        while !isStoppedFlag {
            var handle: VIDEO_FRAME_HANDLE?
            var du: PDECODE_UNIT?
            guard LiWaitForNextVideoFrame(&handle, &du) else {
                if isStoppedFlag { break }
                // Wait briefly only if interrupted prematurely; otherwise exit cleanly.
                break
            }
            guard let handle, let du else { continue }
            if isStoppedFlag {
                LiCompleteVideoFrame(handle, DR_OK)
                break
            }
            let result = DrSubmitDecodeUnit(du)
            LiCompleteVideoFrame(handle, result)
        }
        HLSCinemaLog.write("[HLS] Pull loop exited")
    }

    func setHdrMode(_ enabled: Bool) {
        let displayMetadata = HDRParsingUtils.parseHDRDisplayMetadata(enabled)
        let lightMetadata = HDRParsingUtils.parseHDRLightMetadata(enabled)

        lock.lock()
        let changed = (masteringDisplayColorVolume != displayMetadata) || (contentLightLevelInfo != lightMetadata)
        masteringDisplayColorVolume = displayMetadata
        contentLightLevelInfo = lightMetadata
        lock.unlock()

        if changed {
            LiRequestIdrFrame()
        }
    }

    func getColorDescription() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return cachedColorDescription
    }

    @discardableResult
    @objc(submitDecodeBuffer:length:bufferType:decodeUnit:)
    func submitDecodeBuffer(
        _ dataPtr: UnsafeMutablePointer<UInt8>!,
        length: Int32,
        bufferType: Int32,
        decode decodeUnit: PDECODE_UNIT!
    ) -> Int32 {
        lock.lock()
        if stopped {
            lock.unlock()
            if bufferType == BUFFER_TYPE_PICDATA, let dataPtr {
                free(dataPtr)
            }
            return DR_OK
        }
        let currentVideoFormat = videoFormat
        let mdcv = masteringDisplayColorVolume
        let clli = contentLightLevelInfo
        lock.unlock()

        let isIDR = decodeUnit.pointee.frameType == FRAME_TYPE_IDR
        if isIDR, bufferType != BUFFER_TYPE_PICDATA {
            if bufferType == BUFFER_TYPE_VPS
                || bufferType == BUFFER_TYPE_SPS
                || bufferType == BUFFER_TYPE_PPS {
                samplePacker.appendParameterSet(dataPtr, length: length)
            }
            return DR_OK
        }

        guard bufferType == BUFFER_TYPE_PICDATA else {
            return DR_OK
        }

        if isIDR {
            guard let newDesc = samplePacker.recreateFormatDescriptionForIDR(
                videoFormat: currentVideoFormat,
                dataPtr: dataPtr,
                length: length,
                masteringDisplayColorVolume: mdcv,
                contentLightLevelInfo: clli
            ) else {
                HLSCinemaLog.write("[HLS] recreateFormatDescriptionForIDR failed format=0x\(String(currentVideoFormat, radix: 16)) len=\(length)")
                free(dataPtr)
                return DR_NEED_IDR
            }
            ensureVideoMuxer(for: newDesc)
        }

        lock.lock()
        guard let activeDesc = formatDesc, let activeMuxer = videoMuxer else {
            lock.unlock()
            free(dataPtr)
            return DR_NEED_IDR
        }
        submittedPicFrames += 1
        let frameIndex = submittedPicFrames
        if isIDR {
            idrFramesSeen += 1
        }
        let idrCount = idrFramesSeen
        let rawUs = Int64(decodeUnit.pointee.presentationTimeUs)
        if videoBasePTSUs == nil {
            videoBasePTSUs = rawUs
            streamEpochWallTime = CFAbsoluteTimeGetCurrent()
            lastSegmentAnchorPTSUs = 0
        }
        let baseUs = videoBasePTSUs ?? rawUs
        var ptsUs = max(0, rawUs - baseUs)
        if ptsUs <= lastVideoPTSUs {
            ptsUs = lastVideoPTSUs + 1
        }
        lastVideoPTSUs = ptsUs
        let segmentStepUs = Int64(Self.segmentDurationSeconds * 1_000_000)
        let now = CFAbsoluteTimeGetCurrent()
        var shouldRequestIDR = false
        if isIDR {
            lastSegmentAnchorPTSUs = ptsUs
        } else if ptsUs - lastSegmentAnchorPTSUs >= segmentStepUs,
                  now - lastIDRRequestWallTime >= 0.35 {
            lastIDRRequestWallTime = now
            shouldRequestIDR = true
        }
        lock.unlock()

        if frameIndex == 1 || (isIDR && idrCount <= 5) {
            HLSCinemaLog.write("[HLS] Video frame #\(frameIndex) idr=\(isIDR ? 1 : 0) (#\(idrCount)) ptsUs=\(ptsUs) len=\(length)")
        }
        if shouldRequestIDR {
            HLSCinemaLog.write("[HLS] Requesting IDR at ptsUs=\(ptsUs) frame=#\(frameIndex)")
            LiRequestIdrFrame()
        }

        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        guard let sampleBuffer = samplePacker.createSampleBuffer(
            videoFormat: currentVideoFormat,
            dataPtr: dataPtr,
            length: Int(length),
            formatDesc: activeDesc,
            presentationTime: pts,
            decodeTimeStamp: pts,
            isSyncFrame: isIDR
        ) else {
            HLSCinemaLog.write("[HLS] createSampleBuffer failed frame=#\(frameIndex)")
            return DR_NEED_IDR
        }

        activeMuxer.append(sampleBuffer)
        return DR_OK
    }

    func appendAudioPCM(
        _ samples: UnsafePointer<Float>,
        frameCount: Int,
        sampleRate: Int,
        channelCount: Int
    ) {
        guard frameCount > 0, sampleRate > 0, channelCount > 0 else { return }
        store.setAudioExpected(true)

        // Downmix >2 channels cleanly to stereo if needed so AAC encoding stays
        // universally compatible with AVAssetWriter HLS muxing.
        let targetChannels = (channelCount == 2 || channelCount == 6) ? channelCount : 2

        lock.lock()
        guard !stopped, let epoch = streamEpochWallTime else {
            lock.unlock()
            return
        }
        if audioMuxer == nil || audioSampleRate != sampleRate || audioChannels != targetChannels {
            let oldAudioMuxer = audioMuxer
            audioGeneration += 1
            let gen = audioGeneration
            audioSampleRate = sampleRate
            audioChannels = targetChannels
            audioMuxer = makeAudioMuxer(sampleRate: sampleRate, channels: targetChannels, generation: gen)
            oldAudioMuxer?.stop()
        }
        guard let muxer = audioMuxer else {
            lock.unlock()
            return
        }

        let wallSample = Int64(round(max(0, CFAbsoluteTimeGetCurrent() - epoch) * Double(sampleRate)))
        if !audioInitialized {
            audioInitialized = true
            audioFrameCursor = wallSample
        } else if abs(wallSample - audioFrameCursor) > Int64(sampleRate / 4) {
            audioFrameCursor = max(audioFrameCursor, wallSample)
        }
        let ptsSamples = audioFrameCursor
        audioFrameCursor += Int64(frameCount)
        let shouldLogFirstAudio = !loggedFirstAudioPCM
        if shouldLogFirstAudio {
            loggedFirstAudioPCM = true
        }
        lock.unlock()

        if shouldLogFirstAudio {
            HLSCinemaLog.write("[HLS] First audio PCM rate=\(sampleRate) ch=\(channelCount)->\(targetChannels) frames=\(frameCount)")
        }

        guard let sampleBuffer = Self.makeAudioSampleBuffer(
            samples: samples,
            frameCount: frameCount,
            sampleRate: sampleRate,
            sourceChannels: channelCount,
            targetChannels: targetChannels,
            presentationSampleTime: ptsSamples
        ) else {
            return
        }
        muxer.append(sampleBuffer)
    }

    private func ensureVideoMuxer(for newDesc: CMVideoFormatDescription) {
        lock.lock()
        let unchanged = formatDesc.map { CMFormatDescriptionEqual($0, otherFormatDescription: newDesc) } ?? false
        if unchanged, videoMuxer != nil {
            lock.unlock()
            return
        }
        formatDesc = newDesc
        let colorDesc = Self.describe(newDesc)
        cachedColorDescription = colorDesc
        let oldMuxer = videoMuxer
        videoGeneration += 1
        let gen = videoGeneration
        HLSCinemaLog.write("[HLS] Creating video muxer gen=\(gen) desc=\(colorDesc)")
        let newMuxer = HLSCinemaTrackMuxer(
            kind: .video,
            generation: gen,
            store: store,
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: newDesc,
            segmentDurationSeconds: Self.segmentDurationSeconds
        )
        videoMuxer = newMuxer
        lock.unlock()
        oldMuxer?.stop()
    }

    private func makeAudioMuxer(sampleRate: Int, channels: Int, generation: Int) -> HLSCinemaTrackMuxer? {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = Self.channelLayoutTag(for: channels)
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: layoutData.count,
            layout: layoutData.withUnsafeBytes { $0.bindMemory(to: AudioChannelLayout.self).baseAddress },
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard status == noErr else { return nil }

        let bitrate = channels >= 6 ? 384_000 : 192_000
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: bitrate,
            AVChannelLayoutKey: layoutData
        ]
        return HLSCinemaTrackMuxer(
            kind: .audio,
            generation: generation,
            store: store,
            mediaType: .audio,
            outputSettings: outputSettings,
            sourceFormatHint: formatDesc,
            segmentDurationSeconds: Self.segmentDurationSeconds
        )
    }

    private static func channelLayoutTag(for channels: Int) -> AudioChannelLayoutTag {
        switch channels {
        case 6: return kAudioChannelLayoutTag_MPEG_5_1_D
        default: return kAudioChannelLayoutTag_Stereo
        }
    }

    private static func makeAudioSampleBuffer(
        samples: UnsafePointer<Float>,
        frameCount: Int,
        sampleRate: Int,
        sourceChannels: Int,
        targetChannels: Int,
        presentationSampleTime: Int64
    ) -> CMSampleBuffer? {
        let byteCount = frameCount * targetChannels * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let createBlockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard createBlockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        var rawPtr: UnsafeMutablePointer<Int8>?
        var totalLen = 0
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &rawPtr
        ) == kCMBlockBufferNoErr, let rawPtr else { return nil }

        let dst = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: Float.self)
        if sourceChannels == targetChannels {
            dst.update(from: samples, count: frameCount * targetChannels)
        } else {
            for frame in 0..<frameCount {
                let base = frame * sourceChannels
                dst[frame * 2] = samples[base]
                dst[frame * 2 + 1] = sourceChannels > 1 ? samples[base + 1] : samples[base]
            }
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(targetChannels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(targetChannels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(targetChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channelLayoutTag(for: targetChannels)

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = withUnsafePointer(to: &layout) { layoutPtr in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size,
                layout: layoutPtr,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
        }
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(value: presentationSampleTime, timescale: CMTimeScale(sampleRate))
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else { return nil }
        return sampleBuffer
    }

    private static func describe(_ formatDesc: CMVideoFormatDescription) -> String {
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let codec = CMFormatDescriptionGetMediaSubType(formatDesc)
        let isHEVC = codec == kCMVideoCodecType_HEVC
        let tf = CMFormatDescriptionGetExtension(
            formatDesc,
            extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? String
        let isPQ = tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        return "HLS fMP4 · \(dims.width)x\(dims.height) · \(isHEVC ? "HEVC" : "H.264")\(isPQ ? " HDR" : "")"
    }
}
