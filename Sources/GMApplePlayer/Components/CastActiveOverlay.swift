//
//  CastActiveOverlay.swift
//  Shown over the paused local player while a Chromecast session is active,
//  giving one-tap access to Google's expanded remote controls, reload actions,
//  and live receiver/LAN diagnostics.
//

import GMPlayerKit
import SwiftUI

struct CastActiveOverlay: View {
    @ObservedObject var cast: GMCastController

    var body: some View {
        ZStack {
            Color.black.opacity(0.86)

            VStack(spacing: GMSpace.md) {
                Image(systemName: "tv.and.mediabox")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white)

                Text("Casting to \(cast.deviceName ?? "Chromecast")")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Button {
                    cast.presentControls()
                } label: {
                    Label("Open Cast Controls", systemImage: "playpause.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .gmPrimaryButton()

                HStack(spacing: GMSpace.sm) {
                    Button {
                        cast.loadCurrentMedia(directPlaylist: false)
                    } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .gmSecondaryButton()

                    Button {
                        cast.loadCurrentMedia(directPlaylist: true)
                    } label: {
                        Label("Direct HLS", systemImage: "bolt.horizontal")
                            .font(.caption.weight(.semibold))
                    }
                    .gmSecondaryButton()
                }

                TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(cast.diagnosticSummary)
                        Text(GMLoopbackServer.diagnosticSummary)
                    }
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(GMSpace.sm)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                .frame(maxWidth: 340)

                Text("Keep GMPlayer open while casting")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(GMSpace.xl)
        }
    }
}
