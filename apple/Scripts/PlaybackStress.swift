import AppKit
import CorePlayer

// Run with generated fixtures only. Exercise the app's Metal surface, not vo=null.
@main struct PlaybackStress {
    @MainActor static func main() {
        Task { @MainActor in
            do { try await run() }
            catch { print("Stress test failed:", error); exit(1) }
            NSApp.terminate(nil)
        }
        NSApplication.shared.run()
    }

    @MainActor static func run() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let frame = NSRect(x: 0, y: 0, width: 960, height: 540)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let view = MetalHostNSView(frame: frame)
        window.contentView = view
        window.center()
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        for path in CommandLine.arguments.dropFirst() {
            let driver = DynamicLibMPVDriver()
            driver.attachMetalLayer(view.metalLayer)
            let player = MPVBackend(driver: driver)
            defer { player.stop() }
            let before = driver.presentedFrames ?? 0
            let start = Date()
            try await player.load(url: URL(fileURLWithPath: path))
            let load = Date().timeIntervalSince(start)
            if !player.audioTracks.isEmpty {
                guard driver.selectAudio(device: "auto"),
                      !driver.selectAudio(device: "invalid-device") else { throw PlayerError.loadFailed("Audio device") }
                for channels in ["stereo", "5.1", "7.1", "auto"] {
                    guard driver.selectAudio(channels: channels),
                          driver.queryStringProperty("audio-channels") == channels else {
                        throw PlayerError.loadFailed("Audio layout " + channels)
                    }
                }
                print("audio configuration passed")
            }
            player.play()
            if ProcessInfo.processInfo.environment["ORBIRAY_TEST_STALL"] == "1" {
                // Inject a stalled presentation counter without stalling the actual decoder.
                let stalled = MetalHostNSView(frame: frame)
                view.addSubview(stalled)
                defer { stalled.removeFromSuperview() }
                stalled.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(350))
                guard driver.queryStringProperty("hwdec-current") == "videotoolbox" else {
                    throw PlayerError.loadFailed("Expected hardware decoder")
                }
                driver.attachMetalLayer(stalled.metalLayer)
                try await Task.sleep(for: .seconds(5))
                driver.attachMetalLayer(view.metalLayer)
                let position = player.currentTime
                let count = driver.presentedFrames ?? 0
                try await Task.sleep(for: .milliseconds(600))
                guard driver.queryStringProperty("hwdec-current") == "no", player.currentTime > position,
                      (driver.presentedFrames ?? 0) > count else { throw PlayerError.loadFailed("Recovery") }
                print("Recovery passed", player.currentTime)
                continue
            }
            var rates = [Double]()
            var hw = "", fields = "", codec = ""
            func read(_ k: String) -> String { driver.queryStringProperty(k) ?? "?" }
            let seconds = Double(ProcessInfo.processInfo.environment["ORBIRAY_STRESS_SECONDS"] ?? "") ?? 6
            let samples = max(1, Int(seconds / 0.75))
            for tick in 0..<samples {
                try await Task.sleep(for: .milliseconds(750))
                if !player.state.isPlaying { break }
                hw = read("hwdec-current")
                fields = read("deinterlace-active")
                codec = read("video-format")
                if let fps = driver.renderFPS { rates.append(fps) }
                if tick % 40 == 39 {
                    print("elapsed", player.currentTime, "hw", hw, "render", driver.renderFPS ?? -1, "drops",read("frame-drop-count"))
                    fflush(stdout)
                }
            }
            let avg = rates.isEmpty ? -1 : rates.reduce(0,+) / Double(rates.count)
            print(driver.lastLoadedWidth, driver.lastLoadedHeight, codec, hw, "deint",fields,
                  "load",load,"time",player.currentTime,"present",avg,"drops",read("decoder-frame-drop-count"),
                  read("frame-drop-count"),"bitrate",read("video-bitrate"),driver.decoderNotice ?? "")
            if seconds > 6 && player.currentTime < seconds * 0.95 { throw PlayerError.loadFailed("Playback interrupted") }
            guard (driver.presentedFrames ?? 0) > before, player.currentTime > 0, player.duration < 3 || avg > 0 else { throw PlayerError.loadFailed("No presentation") }
        }
        window.orderOut(nil)
    }
}
