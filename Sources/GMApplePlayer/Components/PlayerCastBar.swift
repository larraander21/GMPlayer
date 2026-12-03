//
//  PlayerCastBar.swift
//  Compact top bar shown above the inline iOS player so Close, the movie title,
//  the Google Cast device button, and expanded Cast controls remain reachable
//  without overlapping AVPlayerViewController's native controls.
//

import SwiftUI

struct PlayerCastBar: View {
    @ObservedObject var cast: GMCastController
    let title: String
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: GMSpace.sm) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            if cast.isCasting {
                Button {
                    cast.presentControls()
                } label: {
                    Label("Controls", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            GMCastButton()
                .frame(width: 36, height: 36)
        }
        .padding(.horizontal, GMSpace.md)
        .padding(.vertical, GMSpace.xs)
        .background(Color.black)
    }
}
