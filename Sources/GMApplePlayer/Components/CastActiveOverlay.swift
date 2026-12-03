//
//  CastActiveOverlay.swift
//  Shown over the paused local player while a Chromecast session is active,
//  giving one-tap access to Google's expanded remote controls.
//

import SwiftUI

struct CastActiveOverlay: View {
    @ObservedObject var cast: GMCastController

    var body: some View {
        ZStack {
            Color.black.opacity(0.82)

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

                Text("Keep GMPlayer open while casting")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(GMSpace.xl)
        }
    }
}
