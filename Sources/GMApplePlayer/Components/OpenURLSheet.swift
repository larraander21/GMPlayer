//
//  OpenURLSheet.swift
//  Remote-URL entry sheet. Owns only its text field state; hands a validated
//  URL back to the caller via `onOpen`.
//

import SwiftUI

struct OpenURLSheet: View {
    let subtitleName: String?
    let onImportSubtitle: (Result<[URL], Error>) -> Void
    let onPickSubtitleMac: () -> Void
    let onClearSubtitle: () -> Void
    let onOpen: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var showSubtitleImporter = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: GMSpace.lg) {
            VStack(alignment: .leading, spacing: GMSpace.xs) {
                Text("Open Remote URL").font(.title2).bold()
                Text("An http(s) URL to an MKV or MP4. Byte-range support on the server gives smooth seeking.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            urlField

            #if !os(tvOS)
                subtitleRow
            #endif

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .gmCancelAction()
                    .gmSecondaryButton()
                Spacer()
                Button("Play", action: submit)
                    .gmDefaultAction()
                    .gmPrimaryButton()
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(GMSpace.xxl)
        #if os(macOS)
            .frame(width: 460)
        #elseif os(tvOS)
            // Center a readable column on the big screen and give the modal a solid
            // surface; without it the sheet was a washed-out full-white panel.
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.thinMaterial)
            .ignoresSafeArea()
        #endif
            .gmCompactSheet()
        #if !os(tvOS)
            .fileImporter(
                isPresented: $showSubtitleImporter,
                allowedContentTypes: MediaImportCoordinator.supportedSubtitleTypes,
                allowsMultipleSelection: false,
                onCompletion: onImportSubtitle
            )
        #endif
            .onAppear { fieldFocused = true }
    }

    #if !os(tvOS)
        private var subtitleRow: some View {
            HStack(spacing: GMSpace.sm) {
                Button {
                    fieldFocused = false
                    #if os(macOS)
                        onPickSubtitleMac()
                    #else
                        showSubtitleImporter = true
                    #endif
                } label: {
                    Label(
                        subtitleName ?? "Add Subtitles (.srt / .vtt / .ass)…",
                        systemImage: subtitleName == nil ? "captions.bubble" : "captions.bubble.fill"
                    )
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                .gmSecondaryButton()

                if subtitleName != nil {
                    Button(action: onClearSubtitle) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove subtitles")
                }
                Spacer(minLength: 0)
            }
        }
    #endif

    /// The URL entry field. tvOS gets an explicit, high-contrast container: the
    /// system `TextField` there is borderless and invisible against the sheet until
    /// focused (the "white field you can't see anything in"). The focus engine
    /// brightens the container when the Siri Remote lands on it.
    @ViewBuilder
    private var urlField: some View {
        #if os(tvOS)
            TextField("https://example.com/movie.mkv", text: $urlText)
                .focused($fieldFocused)
                .onSubmit(submit)
                .textContentType(.URL)
                .padding(.horizontal, GMSpace.lg)
                .padding(.vertical, GMSpace.md)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: GMRadius.control))
                .overlay(
                    RoundedRectangle(cornerRadius: GMRadius.control)
                        .strokeBorder(.secondary.opacity(0.35), lineWidth: 1)
                )
        #else
            TextField("https://example.com/movie.mkv", text: $urlText)
                .focused($fieldFocused)
                .onSubmit(submit)
                .textFieldStyle(.roundedBorder)
            #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            #endif
        #endif
    }

    private var trimmed: String {
        urlText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submit() {
        guard let url = URL(string: trimmed), !trimmed.isEmpty else { return }
        dismiss()
        onOpen(url)
    }
}
