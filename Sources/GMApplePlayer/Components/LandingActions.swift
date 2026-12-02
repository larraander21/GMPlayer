//
//  LandingActions.swift
//  The landing screen's primary/secondary actions. Dumb view: emits intents
//  via closures, holds no state and no file logic.
//

import SwiftUI

struct LandingActions: View {
    let openFile: () -> Void
    let openURL: () -> Void
    let subtitleName: String?
    let subtitleCueCount: Int
    let pickSubtitle: () -> Void
    let clearSubtitle: () -> Void

    var body: some View {
        VStack(spacing: GMSpace.md) {
            #if !os(tvOS)
                Button(action: openFile) {
                    Text("Open File…").frame(maxWidth: 220)
                }
                .controlSize(.large)
                .gmPrimaryButton()

                Button(action: openURL) {
                    Text("Open URL…").frame(maxWidth: 220)
                }
                .controlSize(.large)
                .gmSecondaryButton()

                subtitleControl

                Text("or drag a file here")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .padding(.top, GMSpace.xs)
            #else
                Button("Open URL…", action: openURL)
                    .controlSize(.large)
                    .gmPrimaryButton()
            #endif
        }
    }

    #if !os(tvOS)
        @ViewBuilder
        private var subtitleControl: some View {
            if let name = subtitleName {
                HStack(spacing: GMSpace.xs) {
                    Button(action: pickSubtitle) {
                        Label("\(name) (\(subtitleCueCount))", systemImage: "captions.bubble.fill")
                            .font(.footnote)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)

                    Button(action: clearSubtitle) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove subtitles")
                }
                .padding(.horizontal, GMSpace.md)
                .padding(.vertical, GMSpace.xs)
                .background(.ultraThinMaterial, in: Capsule())
                .frame(maxWidth: 280)
            } else {
                Button(action: pickSubtitle) {
                    Label("Add Subtitles…", systemImage: "captions.bubble")
                        .frame(maxWidth: 220)
                }
                .controlSize(.regular)
                .gmSecondaryButton()
            }
        }
    #endif
}
