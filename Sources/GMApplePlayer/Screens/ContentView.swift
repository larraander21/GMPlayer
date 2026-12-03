//
//  ContentView.swift
//  Thin window root: owns the per-window models and routes between the landing
//  screen and the player screen. All file/URL logic lives in
//  MediaImportCoordinator; all view content lives in Screens/ and Components/.
//

import GMPlayerKit
import SwiftUI

struct ContentView: View {
    @StateObject private var model = GMPlayerModel()
    @ObservedObject private var cast = GMCastController.shared
    @State private var showURLSheet = false
    @State private var showSettingsSheet = false
    /// Persisted streaming-engine choice (see EngineSettingsSheet). Copied into the
    /// model before every open so the user's pick (Automatic / loopback / single-file)
    /// drives playback. Defaults to Automatic (HLS loopback: instant on huge files).
    @AppStorage(EnginePreferenceStore.key) private var enginePreference = EnginePreferenceStore.defaultValue
    /// Persisted "loop the movie" toggle. Applied to the model live, so flipping it in
    /// Settings during playback takes effect immediately (and persists for next time).
    @AppStorage(PlaybackPrefs.loopKey) private var loopPlayback = false
    @AppStorage(PlaybackPrefs.airPlayMuxedKey) private var airPlayMuxedMode = false

    var body: some View {
        Group {
            if case .readyToPlay = model.state {
                PlayerScreen(model: model, showURLSheet: $showURLSheet)
            } else {
                LandingScreen(
                    model: model,
                    importer: importer,
                    showURLSheet: $showURLSheet,
                    showSettingsSheet: $showSettingsSheet
                )
            }
        }
        #if os(macOS)
        .frame(minWidth: 820, minHeight: 540)
        #endif
        // A media player commits to a dark, cinematic look. Pinning dark means the
        // black canvas (Color.gmCanvas) is correct in every system appearance, and
        // system semantic colors (.primary/.secondary, glass button styles) resolve
        // light-on-dark instead of black-on-black in Light Mode. Sheets inherit it.
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showURLSheet) {
            OpenURLSheet(
                subtitleName: model.externalSubtitle?.name,
                onImportSubtitle: { importer.handleSubtitleImport($0) },
                onPickSubtitleMac: {
                    #if os(macOS)
                        importer.presentSubtitleOpenPanel()
                    #endif
                },
                onClearSubtitle: { model.clearExternalSubtitle() },
                onOpen: { url in importer.open(remoteURL: url) }
            )
        }
        .sheet(isPresented: $showSettingsSheet) {
            EngineSettingsSheet()
        }
        .onAppear {
            applyEnginePreference()
            model.loops = loopPlayback
            model.airPlayMuxedMode = airPlayMuxedMode
            model.suppressLocalAutoplay = cast.isCasting
            wireCastController()
            importer.consumeLaunchArgumentsIfFirstWindow()
        }
        .onChange(of: enginePreference) { _ in applyEnginePreference() }
        .onChange(of: loopPlayback) { model.loops = $0 }
        .onChange(of: airPlayMuxedMode) { model.airPlayMuxedMode = $0 }
        .onChange(of: cast.isCasting) { casting in
            model.suppressLocalAutoplay = casting
            if casting { model.player.pause() }
        }
        .onChange(of: model.state) { newState in
            if case .readyToPlay = newState, cast.isCasting {
                cast.loadCurrentMedia()
            }
        }
        #if os(macOS)
            .focusedSceneValue(\.playerCommands, PlayerCommandActions(
                openFile: { importer.presentOpenPanel() },
                openURL: { showURLSheet = true },
                openSettings: { showSettingsSheet = true },
                openRecent: { importer.open(fileURL: $0) }
            ))
        #endif
    }

    /// Connect GMCastController to this window's model so Cast can hand off the
    /// active LAN HLS server (`/cast.m3u8`) and keep the local player in sync.
    private func wireCastController() {
        cast.localPlayer = model.player
        cast.sourceProvider = { [weak model] in
            guard let model, let assetURL = model.streamingAssetURL else { return nil }
            let url = assetURL
                .deletingLastPathComponent()
                .appendingPathComponent("cast.m3u8")
            let currentSec = model.player.currentTime().seconds
            let startTime = currentSec.isFinite ? max(0, currentSec) : 0
            let itemDur = model.player.currentItem?.duration.seconds
            let duration = model.streamingDuration ?? ((itemDur?.isFinite == true && (itemDur ?? 0) > 0) ? itemDur : nil)
            return GMCastController.Source(
                url: url,
                title: model.sourceName.isEmpty ? "GMPlayer" : model.sourceName,
                startTime: startTime,
                duration: duration
            )
        }
    }

    /// Push the persisted engine preference into the model. Cheap; safe to call often.
    private func applyEnginePreference() {
        model.enginePreference = EnginePreferenceStore.preference(from: enginePreference)
    }

    /// Stateless helper bound to this window's model (cheap to build on demand;
    /// holds only a model reference plus a process-wide launch-arg latch).
    private var importer: MediaImportCoordinator {
        MediaImportCoordinator(model: model)
    }
}
