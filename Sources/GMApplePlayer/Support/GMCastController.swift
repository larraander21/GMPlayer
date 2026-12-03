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

        /// Set by the app root. Return nil when nothing is open yet.
        var sourceProvider: (@MainActor () -> Source?)?
        /// The local player; paused while casting and resumed at the remote position after.
        weak var localPlayer: AVPlayer?

        private var configured = false
        private var lastRemotePosition: TimeInterval?
        private var wasPlayingRemotely = false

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
        @MainActor
        func loadCurrentMedia() {
            guard configured,
                  let session = sessionManager.currentCastSession,
                  let client = session.remoteMediaClient,
                  let source = sourceProvider?()
            else { return }

            let meta = GCKMediaMetadata(metadataType: .movie)
            meta.setString(source.title, forKey: kGCKMetadataKeyTitle)

            let builder = GCKMediaInformationBuilder(contentURL: source.url)
            builder.streamType = .buffered
            builder.contentType = "application/x-mpegURL"
            builder.metadata = meta
            if let d = source.duration, d.isFinite, d > 0 { builder.streamDuration = d }
            builder.hlsSegmentFormat = .FMP4 // our segments are fragmented MP4, not MPEG-TS
            builder.hlsVideoSegmentFormat = .FMP4

            let request = GCKMediaLoadRequestDataBuilder()
            request.mediaInformation = builder.build()
            request.autoplay = NSNumber(value: true)
            request.startTime = source.startTime.isFinite ? max(0, source.startTime) : 0

            client.loadMedia(with: request.build())
            localPlayer?.pause()
        }

        /// Present Google's stock expanded controls (play/pause, seek, volume, tracks).
        @MainActor
        func presentControls() {
            GCKCastContext.sharedInstance().presentDefaultExpandedMediaControls()
        }

        // MARK: - Session lifecycle

        @MainActor
        fileprivate func sessionBegan(_ session: GCKCastSession, isResume: Bool) {
            isCasting = true
            deviceName = session.device.friendlyName
            // The phone is the media server for the Chromecast: if it sleeps/suspends,
            // segments stop flowing. Keep the screen on while casting.
            UIApplication.shared.isIdleTimerDisabled = true
            if !isResume { loadCurrentMedia() }
        }

        @MainActor
        fileprivate func sessionEnding(_ session: GCKCastSession) {
            guard let client = session.remoteMediaClient else { return }
            lastRemotePosition = client.approximateStreamPosition()
            wasPlayingRemotely = client.mediaStatus?.playerState == .playing
        }

        @MainActor
        fileprivate func sessionEnded() {
            isCasting = false
            deviceName = nil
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
            MainActor.assumeIsolated { sessionEnded() }
        }

        func sessionManager(
            _ sessionManager: GCKSessionManager,
            didFailToStart session: GCKCastSession,
            withError error: Error
        ) {
            NSLog("GMCast: failed to start session: \(error.localizedDescription)")
            MainActor.assumeIsolated { sessionEnded() }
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
        var sourceProvider: (@MainActor () -> Source?)?
        weak var localPlayer: AVPlayer?

        private init() {}
        func configure(receiverAppID _: String = "") {}
        @MainActor func loadCurrentMedia() {}
        @MainActor func presentControls() {}
    }

#endif
