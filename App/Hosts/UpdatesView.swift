//
//  UpdatesView.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import SwiftUI

struct UpdatesView: View {
    private struct Bullet: Identifiable {
        let id: String
        let text: String
    }

    private struct Entry: Identifiable {
        let id: String
        let version: String
        let bullets: [Bullet]
    }

    private let entries: [Entry] = [
        Entry(
            id: "0.1.0-3",
            version: "Version 0.1.0 (Build 3) · 2026-12-07",
            bullets: [
                Bullet(id: "cinema", text: "changelog.b3.cinema"),
            ]
        ),
        Entry(
            id: "0.1.0-2",
            version: "Version 0.1.0 (Build 2) · 2026-12-06",
            bullets: [
                Bullet(id: "hls", text: "changelog.b2.hls"),
                Bullet(id: "curved", text: "changelog.b2.curved"),
                Bullet(id: "hdr", text: "changelog.b2.hdr"),
                Bullet(id: "controls", text: "changelog.b2.controls"),
                Bullet(id: "compat", text: "changelog.b2.compat"),
            ]
        ),
        Entry(
            id: "0.1.0-1",
            version: "Version 0.1.0 (Build 1) · 2026-11-26",
            bullets: [
                Bullet(id: "base", text: "changelog.b1.base"),
                Bullet(id: "video", text: "changelog.b1.video"),
                Bullet(id: "audio", text: "changelog.b1.audio"),
            ]
        ),
    ]

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    Text("Changelog")
                        .font(.largeTitle)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(.top, 8)
            }
            .listRowBackground(Color.clear)

            ForEach(entries) { entry in
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(entry.version)
                            .font(.headline)

                        ForEach(entry.bullets) { bullet in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text(LocalizedStringKey(bullet.text))
                                    .font(.body)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
