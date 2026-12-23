//
//  UpdatesView.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import SwiftUI

struct ChangelogBullet: Identifiable {
    let id: String
    let text: String
}

struct ChangelogEntry: Identifiable {
    let id: String
    let build: Int
    let version: String
    let bullets: [ChangelogBullet]
}

enum Changelog {
    static let entries: [ChangelogEntry] = [
        ChangelogEntry(
            id: "0.1.0-7",
            build: 7,
            version: "Version 0.1.0 (Build 7) · 2026-12-23",
            bullets: [
                ChangelogBullet(id: "gamepad", text: "changelog.b7.gamepad"),
                ChangelogBullet(id: "scroll", text: "changelog.b7.scroll"),
                ChangelogBullet(id: "scrollSpeed", text: "changelog.b7.scrollSpeed"),
                ChangelogBullet(id: "icon", text: "changelog.b7.icon"),
            ]
        ),
        ChangelogEntry(
            id: "0.1.0-6",
            build: 6,
            version: "Version 0.1.0 (Build 6) · 2026-12-10",
            bullets: [
                ChangelogBullet(id: "input", text: "changelog.b6.input"),
            ]
        ),
        ChangelogEntry(
            id: "0.1.0-5",
            build: 5,
            version: "Version 0.1.0 (Build 5) · 2026-12-09",
            bullets: [
                ChangelogBullet(id: "immersive", text: "changelog.b5.immersive"),
                ChangelogBullet(id: "window", text: "changelog.b5.window"),
                ChangelogBullet(id: "update", text: "changelog.b5.update"),
            ]
        ),
        ChangelogEntry(
            id: "0.1.0-3",
            build: 3,
            version: "Version 0.1.0 (Build 3) · 2026-12-07",
            bullets: [
                ChangelogBullet(id: "cinema", text: "changelog.b3.cinema"),
            ]
        ),
        ChangelogEntry(
            id: "0.1.0-2",
            build: 2,
            version: "Version 0.1.0 (Build 2) · 2026-12-06",
            bullets: [
                ChangelogBullet(id: "hls", text: "changelog.b2.hls"),
                ChangelogBullet(id: "curved", text: "changelog.b2.curved"),
                ChangelogBullet(id: "hdr", text: "changelog.b2.hdr"),
                ChangelogBullet(id: "controls", text: "changelog.b2.controls"),
                ChangelogBullet(id: "compat", text: "changelog.b2.compat"),
            ]
        ),
        ChangelogEntry(
            id: "0.1.0-1",
            build: 1,
            version: "Version 0.1.0 (Build 1) · 2026-11-26",
            bullets: [
                ChangelogBullet(id: "base", text: "changelog.b1.base"),
                ChangelogBullet(id: "video", text: "changelog.b1.video"),
                ChangelogBullet(id: "audio", text: "changelog.b1.audio"),
            ]
        ),
    ]

    static var latest: ChangelogEntry? {
        entries.first
    }

    static func entry(forBuild build: Int) -> ChangelogEntry? {
        entries.first { $0.build == build }
    }
}

struct UpdatesView: View {
    private let entries = Changelog.entries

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

/// One-time "what's new" popup shown after the app version changes.
struct ChangelogUpdateView: View {
    let entry: ChangelogEntry

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What's New")
                        .font(.largeTitle.bold())
                    Text(entry.version)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(entry.bullets) { bullet in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("•")
                                .foregroundStyle(.secondary)
                            Text(LocalizedStringKey(bullet.text))
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Got it") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Spacer()
            }
        }
        .padding(32)
        .frame(width: 760, height: 560)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 32, style: .continuous))
    }
}
