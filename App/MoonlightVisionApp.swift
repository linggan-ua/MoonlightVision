//
//  MoonlightVisionApp.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import Foundation
import SwiftUI

@main
// The vendored Core Data model defines an Objective-C class named `App`,
// which collides with SwiftUI's `App` protocol in the bridging header.
struct MoonlightVisionApp: SwiftUI.App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Moonlight", id: "main") {
            HostListView()
        }

        Window("Stream", id: "stream") {
            StreamWindowRootView()
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 1280, height: 720)

        Window("3D Settings", id: "stream-3d-settings") {
            Stream3DSettingsWindowView()
        }
        .defaultSize(width: 560, height: 700)
        .defaultWindowPlacement { _, context in
            if let stream = context.windows.first(where: { $0.id == "stream" }) {
                // The main settings window takes the right side.
                return WindowPlacement(.leading(stream))
            }
            return WindowPlacement(.none)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Stream Settings", id: "stream-settings-window") {
            StreamSettingsWindowView()
        }
        .defaultSize(width: 720, height: 760)
        .defaultWindowPlacement { _, context in
            if let stream = context.windows.first(where: { $0.id == "stream" }) {
                return WindowPlacement(.trailing(stream))
            }
            return WindowPlacement(.none)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("EDR Probe", id: "edr-probe") {
            EDRProbeWindowView()
        }
        .defaultSize(width: 920, height: 680)
        .defaultWindowPlacement { _, context in
            if let stream = context.windows.first(where: { $0.id == "stream" }) {
                return WindowPlacement(.trailing(stream))
            }
            return WindowPlacement(.none)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Keyboard", id: "stream-keyboard") {
            StreamKeyboardWindowView()
        }
        .defaultSize(width: 800, height: 410)
        .defaultWindowPlacement { _, context in
            if let stream = context.windows.first(where: { $0.id == "stream" }) {
                return WindowPlacement(.below(stream))
            }
            return WindowPlacement(.none)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        ImmersiveSpace(id: "stream-immersive") {
            StreamImmersiveView()
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
        .immersiveEnvironmentBehavior(.coexist)

        #if DEBUG
        Window("Stream UI Preview", id: "stream-preview") {
            StreamChromePreview()
        }
        .windowStyle(.plain)
        .defaultLaunchBehavior(
            ProcessInfo.processInfo.arguments.contains("-streamPreview") ? .presented : .suppressed
        )
        .defaultSize(width: 1280, height: 720)
        #endif
    }
}
