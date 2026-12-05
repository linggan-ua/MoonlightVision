//
//  HLSCinemaStreamView.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import AVFoundation
import AVKit
import SwiftUI

/// Experimental cinema mode hosting `AVPlayerViewController` directly in the
/// stream window so Apple's built-in Mount Hood / Theater environments can dock
/// the screen.
struct HLSCinemaStreamView: View {
    @Bindable private var presentation = StreamPresentation.shared
    @Environment(\.dismissWindow) private var dismissWindow

    let model: StreamSessionModel
    let onExit: () -> Void
    let onOpenSettings: () -> Void

    @State private var showRestartPrompt = false
    @State private var interactionNonce = 0

    private var isEnded: Bool {
        if case .ended = model.phase { return true }
        return false
    }

    private var statusMessage: String {
        if case .ended = model.phase {
            return model.statusText
        }
        if case .connecting = model.phase, model.hlsStreamURL == nil {
            return String(localized: "Buffering HLS stream…")
        }
        return model.statusText
    }

    var body: some View {
        ZStack {
            HLSPlayerViewControllerRepresentable(
                streamURL: model.isStreaming ? model.hlsStreamURL : nil
            )
            .opacity(model.isStreaming && model.hlsStreamURL != nil ? 1 : 0)
            .allowsHitTesting(model.isStreaming && model.hlsStreamURL != nil)
            .ignoresSafeArea()

            if !model.isStreaming || model.hlsStreamURL == nil {
                Color.clear
                    .glassBackgroundEffect()
                    .ignoresSafeArea()
            }

            if !model.isStreaming || model.hlsStreamURL == nil {
                VStack(spacing: 14) {
                    if !isEnded {
                        ProgressView()
                    }
                    Text(statusMessage)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    if isEnded {
                        Button {
                            Task { await model.restart() }
                        } label: {
                            Label("Reconnect", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isRestarting)
                    }
                }
                .padding(24)
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom)) {
            HStack(spacing: 12) {
                Label("Cinema Mode (HLS)", systemImage: "film")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)

                Button {
                    Task { await model.restart() }
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
                .disabled(model.isRestarting)
                .help("Reconnect to the host.")

                Button(action: onOpenSettings) {
                    Label("Settings", systemImage: "slider.horizontal.3")
                }
                .help("Open the stream settings window.")

                Button(role: .destructive, action: onExit) {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
                .help("Disconnect. The game keeps running on the host.")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassBackgroundEffect(in: Capsule())
            .controlBarGazeVisibility(
                isActiveStream: model.isStreaming && model.hlsStreamURL != nil && !isEnded,
                isInteracting: showRestartPrompt,
                interactionTrigger: interactionNonce
            )
            .simultaneousGesture(
                TapGesture().onEnded {
                    interactionNonce += 1
                }
            )
        }
        .alert(
            "Some settings require restarting the stream to take effect.",
            isPresented: $showRestartPrompt
        ) {
            Button("Restart") {
                dismissWindow(id: "stream-settings-window")
                Task { await model.restart() }
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Restarting keeps this window open and reconnects to the host.")
        }
        .onChange(of: presentation.restartRecommended) { _, requested in
            guard requested else { return }
            presentation.clearRestartRequest()
            guard model.isStreaming else { return }
            showRestartPrompt = true
        }
        .task {
            await model.startWhenReady()
        }
    }
}

private struct HLSPlayerViewControllerRepresentable: UIViewControllerRepresentable {
    let streamURL: URL?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        let player = AVPlayer()
        player.automaticallyWaitsToMinimizeStalling = false

        controller.player = player
        controller.showsPlaybackControls = true
        controller.updatesNowPlayingInfoCenter = false
        controller.allowsPictureInPicturePlayback = false
        controller.experienceController.allowedExperiences = .recommended()

        context.coordinator.bind(streamURL: streamURL, to: player)
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if let player = uiViewController.player {
            context.coordinator.bind(streamURL: streamURL, to: player)
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        uiViewController.player?.pause()
        uiViewController.player?.replaceCurrentItem(with: nil)
        uiViewController.player = nil
        coordinator.reset()
    }

    @MainActor
    final class Coordinator {
        private var currentURL: URL?
        private var statusObserver: NSKeyValueObservation?
        private var timeControlObserver: NSKeyValueObservation?
        private var errorObserver: NSObjectProtocol?
        private var didStartPlayback = false
        private var didJumpToLiveEdge = false

        func bind(streamURL: URL?, to player: AVPlayer) {
            guard currentURL != streamURL else { return }
            currentURL = streamURL
            clearObservers()
            didStartPlayback = false
            didJumpToLiveEdge = false

            guard let streamURL else {
                player.pause()
                player.replaceCurrentItem(with: nil)
                return
            }

            activatePlaybackAudioSession()

            let item = AVPlayerItem(url: streamURL)
            item.preferredForwardBufferDuration = 0.25
            item.automaticallyPreservesTimeOffsetFromLive = true
            item.configuredTimeOffsetFromLive = CMTime(seconds: 0.5, preferredTimescale: 600)
            HLSCinemaLog.write("[HLS] Binding AVPlayerItem url=\(streamURL.absoluteString)")

            statusObserver = item.observe(\.status, options: [.new]) { [weak self, weak player] item, _ in
                Task { @MainActor in
                    guard let self, let player, player.currentItem === item else { return }
                    switch item.status {
                    case .failed:
                        let events = item.errorLog()?.events.compactMap(\.errorComment).joined(separator: "; ") ?? "-"
                        HLSCinemaLog.write("[HLS] AVPlayerItem failed: \(String(describing: item.error)) events=\(events)")
                    case .readyToPlay:
                        HLSCinemaLog.write("[HLS] AVPlayerItem readyToPlay")
                        self.startPlaybackAtLiveEdge(player: player, item: item)
                    default:
                        break
                    }
                }
            }

            timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak player] observedPlayer, _ in
                Task { @MainActor in
                    guard let self, let player, player === observedPlayer else { return }
                    let statusName: String = switch player.timeControlStatus {
                    case .paused: "paused"
                    case .waitingToPlayAtSpecifiedRate:
                        "waiting(\(player.reasonForWaitingToPlay?.rawValue ?? "-"))"
                    case .playing: "playing"
                    @unknown default: "unknown"
                    }
                    HLSCinemaLog.write("[HLS] AVPlayer timeControlStatus=\(statusName) rate=\(player.rate)")
                    if player.timeControlStatus == .playing {
                        self.didStartPlayback = true
                    } else if player.timeControlStatus == .paused,
                              !self.didStartPlayback,
                              player.currentItem?.status == .readyToPlay {
                        player.playImmediately(atRate: 1.0)
                    }
                }
            }

            errorObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item,
                queue: .main
            ) { note in
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                HLSCinemaLog.write("[HLS] AVPlayerItem failed to play to end: \(String(describing: err))")
            }

            player.replaceCurrentItem(with: item)
            player.playImmediately(atRate: 1.0)
        }

        private func startPlaybackAtLiveEdge(player: AVPlayer, item: AVPlayerItem) {
            if !didJumpToLiveEdge,
               let range = item.seekableTimeRanges.last?.timeRangeValue,
               range.duration.isNumeric,
               range.duration.seconds > 0.6 {
                didJumpToLiveEdge = true
                let liveEnd = CMTimeAdd(range.start, range.duration)
                let offset = CMTime(seconds: 0.35, preferredTimescale: 600)
                let target = max(range.start, CMTimeSubtract(liveEnd, offset))
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak player] _ in
                    Task { @MainActor in
                        player?.playImmediately(atRate: 1.0)
                    }
                }
                return
            }
            player.playImmediately(atRate: 1.0)
        }

        private func activatePlaybackAudioSession() {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try? session.setActive(true)
        }

        private func clearObservers() {
            statusObserver?.invalidate()
            statusObserver = nil
            timeControlObserver?.invalidate()
            timeControlObserver = nil
            if let errorObserver {
                NotificationCenter.default.removeObserver(errorObserver)
                self.errorObserver = nil
            }
        }

        func reset() {
            clearObservers()
            currentURL = nil
            didStartPlayback = false
            didJumpToLiveEdge = false
        }
    }
}
