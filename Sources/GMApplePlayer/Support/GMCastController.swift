//
//  GMCastController.swift
//  Google Cast (Chromecast) sender glue for GMPlayer.
//
//  HOW IT WORKS
//  GMPlayer already remuxes MKV -> HLS fMP4 on demand and serves it from GMLoopbackServer
//  on the device's Wi-Fi IP (http://<ip>:<port>/...). A Chromecast pulls that HLS by
//  itself, exactly like an AirPlay TV does. This controller only does the sender side:
//  start a Cast session, hand the receiver the stream URL, and keep the local AVPlayer
//  paused while casting.
//
//  PLATFORMS
//  The Google Cast sender SDK exists only for iOS. Everything real is wrapped in
//  `#if os(iOS) && canImport(GoogleCast)`; every other platform (macOS, tvOS, or iOS
//  without the SDK linked) gets a no-op stub with the SAME API, so call sites never need
//  their own #if and those builds stay green.
//
//  THREADING
//  Call everything from the main thread (the Cast SDK delivers its callbacks there).
//

import AVFoundation
import Combine
import Foundation

#if os(iOS) && canImport(GoogleCast)
    import GoogleCast
    import UIKit

    final class GMCastController: NSObject, ObservableObject {
        static let shared = GMCastController()
        static let isSupported = true

        /// What to cast. Built on demand by `sourceProvider` so it always reflects the
        /// movie that is open at the moment the Cast session starts.
        struct Source {
            var url: URL // http://<wifi-ip>:<port>/cast.m3u8 (see CAST_INTEGRATION.md)
            var title: String
            var startTime: TimeInterval // seconds, where the local player currently is
            var duration: TimeInterval? // seconds, if known

            init(url: URL, title: String, startTime: TimeInterval = 0, duration: TimeInterval? = nil) {
                self.url = url
                self.title = title
                self.startTime = startTime
                self.duration = duration
            }
        }

        @Published private(set) var isCasting = false
        @Published private(set) var deviceName: String?
        @Published private(set) var diagnosticSummary = "Cast: idle"

        /// Set by the app root. Return nil when nothing is open yet.
        var sourceProvider: (@MainActor () -> Source?)?
        /// The local player; paused while casting and resumed at the remote position after.
        weak var localPlayer: AVPlayer?

        private var configured = false
        private var lastRemotePosition: TimeInterval?
        private var wasPlayingRemotely = false
        private var activeLoadRequest: GCKRequest?
        private weak var observedClient: GCKRemoteMediaClient?

        private var lastSentURL = "none"
        private var lastLoadStatus = "none"
        private var lastMediaState = "none"

        private var sessionManager: GCKSessionManager {
            GCKCastContext.sharedInstance().sessionManager
        }

        override private init() { super.init() }

        // MARK: - Setup

        /// Call once, early (App init / didFinishLaunching). Safe to call repeatedly.
        /// Uses Google's Default Media Receiver, which plays HLS and needs no registration.
        func configure(receiverAppID: String = kGCKDefaultMediaReceiverApplicationID) {
            guard !configured else { return }
            configured = true
            let criteria = GCKDiscoveryCriteria(applicationID: receiverAppID)
            let options = GCKCastOptions(discoveryCriteria: criteria)
            options.physicalVolumeButtonsWillControlDeviceVolume = true
            GCKCastContext.setSharedInstanceWith(options)
            GCKCastContext.sharedInstance().useDefaultExpandedMediaControls = true
            sessionManager.add(self)
        }

        // MARK: - Public actions

        /// Send the currently open movie to the connected Chromecast. Called automatically
        /// when a session starts; ALSO call it when a new movie finishes opening while a
        /// session is already active (e.g. from `.onChange(of: model.state)`).
        /// Pass `directPlaylist: true` to send `/index.m3u8` directly instead of `/cast.m3u8`.
        @MainActor
        func loadCurrentMedia(directPlaylist: Bool = false) {
            guard configured else {
                lastLoadStatus = "not configured"
                refreshDiagnostics()
                return
            }
            guard let session = sessionManager.currentCastSession,
                  let client = session.remoteMediaClient
            else {
                lastLoadStatus = "no active Cast session"
                refreshDiagnostics()
                return
            }
            guard let source = sourceProvider?() else {
                lastLoadStatus = "no active LAN stream"
                refreshDiagnostics()
                return
            }

            let targetURL = directPlaylist
                ? source.url.deletingLastPathComponent().appendingPathComponent("cast/index.m3u8")
                : source.url

            let meta = GCKMediaMetadata(metadataType: .movie)
            meta.setString(source.title, forKey: kGCKMetadataKeyTitle)

            // Populate BOTH contentURL and contentID: CAF v3 receivers read contentUrl,
            // while Cast v2 / third-party receivers (e.g. AirScreen on Fire TV) read contentId.
            let builder = GCKMediaInformationBuilder(contentURL: targetURL)
            builder.contentID = targetURL.absoluteString
            builder.streamType = .buffered
            builder.contentType = "application/x-mpegURL"
            builder.metadata = meta
            if let d = source.duration, d.isFinite, d > 0 { builder.streamDuration = d }
            builder.hlsSegmentFormat = .FMP4
            builder.hlsVideoSegmentFormat = .FMP4

            let requestData = GCKMediaLoadRequestDataBuilder()
            requestData.mediaInformation = builder.build()
            requestData.autoplay = NSNumber(value: true)
            requestData.startTime = source.startTime.isFinite ? max(0, source.startTime) : 0

            lastSentURL = targetURL.absoluteString
            lastLoadStatus = "sending…"
            refreshDiagnostics()

            let req = client.loadMedia(with: requestData.build())
            req.delegate = self
            activeLoadRequest = req
            localPlayer?.pause()
            localPlayer?.currentItem?.preferredForwardBufferDuration = 1
        }

        /// Present Google's stock expanded controls (play/pause, seek, volume, tracks).
        @MainActor
        func presentControls() {
            GCKCastContext.sharedInstance().presentDefaultExpandedMediaControls()
        }

        // MARK: - Diagnostics

        @MainActor
        private func refreshDiagnostics() {
            var lines: [String] = []
            let dev = deviceName ?? "disconnected"
            lines.append("Cast: \(isCasting ? "connected to \(dev)" : dev)")
            if lastSentURL != "none" { lines.append("URL: \(lastSentURL)") }
            if lastLoadStatus != "none" { lines.append("Load: \(lastLoadStatus)") }
            if lastMediaState != "none" { lines.append("Receiver: \(lastMediaState)") }
            diagnosticSummary = lines.joined(separator: "\n")
        }

        private static func describe(_ state: GCKMediaPlayerState, idleReason: GCKMediaPlayerIdleReason) -> String {
            let s: String
            switch state {
            case .unknown: s = "unknown"
            case .idle: s = "idle"
            case .playing: s = "playing"
            case .paused: s = "paused"
            case .buffering: s = "buffering"
            case .loading: s = "loading"
            @unknown default: s = "state(\(state.rawValue))"
            }
            guard state == .idle else { return s }
            let r: String
            switch idleReason {
            case .none: r = "none"
            case .finished: r = "finished"
            case .cancelled: r = "cancelled"
            case .interrupted: r = "interrupted"
            case .error: r = "ERROR"
            @unknown default: r = "reason(\(idleReason.rawValue))"
            }
            return "\(s) (\(r))"
        }

        // MARK: - Session lifecycle

        @MainActor
        fileprivate func sessionBegan(_ session: GCKCastSession, isResume: Bool) {
            isCasting = true
            deviceName = session.device.friendlyName
            if observedClient !== session.remoteMediaClient {
                observedClient?.remove(self)
                observedClient = session.remoteMediaClient
                observedClient?.add(self)
            }
            // The phone is the media server for the Chromecast: if it sleeps/suspends,
            // segments stop flowing. Keep the screen on while casting.
            UIApplication.shared.isIdleTimerDisabled = true
            refreshDiagnostics()
            if !isResume || session.remoteMediaClient?.mediaStatus == nil {
                loadCurrentMedia()
            }
        }

        @MainActor
        fileprivate func sessionEnding(_ session: GCKCastSession) {
            guard let client = session.remoteMediaClient else { return }
            lastRemotePosition = client.approximateStreamPosition()
            wasPlayingRemotely = client.mediaStatus?.playerState == .playing
        }

        @MainActor
        fileprivate func sessionEnded(error: Error? = nil) {
            observedClient?.remove(self)
            observedClient = nil
            activeLoadRequest = nil
            isCasting = false
            deviceName = nil
            if let error {
                lastLoadStatus = "session error: \(error.localizedDescription)"
            }
            refreshDiagnostics()
            // Restore default automatic buffering for local playback.
            localPlayer?.currentItem?.preferredForwardBufferDuration = 0
            // Only re-enable auto-lock if no local movie is currently active.
            UIApplication.shared.isIdleTimerDisabled = (localPlayer?.currentItem != nil)
            guard let player = localPlayer, let pos = lastRemotePosition else { return }
            lastRemotePosition = nil
            let resume = wasPlayingRemotely
            let target = CMTime(seconds: pos, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                if resume { player.play() }
            }
        }

        @MainActor
        fileprivate func handleRequestComplete(_ request: GCKRequest) {
            guard request === activeLoadRequest else { return }
            lastLoadStatus = "accepted by receiver"
            refreshDiagnostics()
        }

        @MainActor
        fileprivate func handleRequestError(_ request: GCKRequest, error: GCKError) {
            guard request === activeLoadRequest else { return }
            lastLoadStatus = "FAILED (\(error.code)): \(error.localizedDescription)"
            refreshDiagnostics()
        }

        @MainActor
        fileprivate func handleRequestAbort(_ request: GCKRequest, reason: GCKRequestAbortReason) {
            guard request === activeLoadRequest else { return }
            lastLoadStatus = "aborted (\(reason.rawValue))"
            refreshDiagnostics()
        }

        @MainActor
        fileprivate func handleMediaStatus(_ status: GCKMediaStatus?) {
            guard let status else {
                lastMediaState = "no media status"
                refreshDiagnostics()
                return
            }
            lastMediaState = Self.describe(status.playerState, idleReason: status.idleReason)
            refreshDiagnostics()
        }
    }

    // MARK: - GCKSessionManagerListener

    extension GMCastController: GCKSessionManagerListener {
        func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKCastSession) {
            MainActor.assumeIsolated { sessionBegan(session, isResume: false) }
        }

        func sessionManager(_ sessionManager: GCKSessionManager, didResumeCastSession session: GCKCastSession) {
            MainActor.assumeIsolated { sessionBegan(session, isResume: true) }
        }

        func sessionManager(_ sessionManager: GCKSessionManager, willEnd session: GCKCastSession) {
            MainActor.assumeIsolated { sessionEnding(session) }
        }

        func sessionManager(
            _ sessionManager: GCKSessionManager,
            didEnd session: GCKCastSession,
            withError error: Error?
        ) {
            MainActor.assumeIsolated { sessionEnded(error: error) }
        }

        func sessionManager(
            _ sessionManager: GCKSessionManager,
            didFailToStart session: GCKCastSession,
            withError error: Error
        ) {
            NSLog("GMCast: failed to start session: \(error.localizedDescription)")
            MainActor.assumeIsolated { sessionEnded(error: error) }
        }
    }

    // MARK: - GCKRequestDelegate & GCKRemoteMediaClientListener

    extension GMCastController: GCKRequestDelegate {
        func requestDidComplete(_ request: GCKRequest) {
            MainActor.assumeIsolated { handleRequestComplete(request) }
        }

        func request(_ request: GCKRequest, didFailWithError error: GCKError) {
            NSLog("GMCast: load request failed (\(error.code)): \(error.localizedDescription)")
            MainActor.assumeIsolated { handleRequestError(request, error: error) }
        }

        func request(_ request: GCKRequest, didAbortWith abortReason: GCKRequestAbortReason) {
            MainActor.assumeIsolated { handleRequestAbort(request, reason: abortReason) }
        }
    }

    extension GMCastController: GCKRemoteMediaClientListener {
        func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
            MainActor.assumeIsolated { handleMediaStatus(mediaStatus) }
        }
    }

#else

    /// No-op stub with the same API (macOS, tvOS, or iOS built without the GoogleCast SDK).
    final class GMCastController: ObservableObject {
        static let shared = GMCastController()
        static let isSupported = false

        struct Source {
            var url: URL
            var title: String
            var startTime: TimeInterval
            var duration: TimeInterval?

            init(url: URL, title: String, startTime: TimeInterval = 0, duration: TimeInterval? = nil) {
                self.url = url
                self.title = title
                self.startTime = startTime
                self.duration = duration
            }
        }

        @Published private(set) var isCasting = false
        @Published private(set) var deviceName: String?
        @Published private(set) var diagnosticSummary = ""
        var sourceProvider: (@MainActor () -> Source?)?
        weak var localPlayer: AVPlayer?

        private init() {}
        func configure(receiverAppID _: String = "") {}
        @MainActor func loadCurrentMedia(directPlaylist _: Bool = false) {}
        @MainActor func presentControls() {}
    }

#endif
