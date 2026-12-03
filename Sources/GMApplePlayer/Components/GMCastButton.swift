//
//  GMCastButton.swift
//  SwiftUI wrapper around Google's GCKUICastButton (the standard Chromecast button, which
//  opens the device picker and shows connected/connecting state by itself).
//  Renders nothing on platforms without the Cast SDK, so it is safe to place in shared
//  UI without `#if` guards.
//

import SwiftUI

#if os(iOS) && canImport(GoogleCast)
    import GoogleCast

    struct GMCastButton: UIViewRepresentable {
        var tint: UIColor = .white

        func makeUIView(context _: Context) -> GCKUICastButton {
            let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 36, height: 36))
            button.tintColor = tint
            return button
        }

        func updateUIView(_ uiView: GCKUICastButton, context _: Context) {
            uiView.tintColor = tint
        }
    }

#else

    struct GMCastButton: View {
        var body: some View {
            EmptyView()
        }
    }

#endif
