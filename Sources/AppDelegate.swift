import AppKit
import SwiftUI
import ScreenCaptureKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var recorder = MeetingRecorder()
    private var recordingMenuItem: NSMenuItem!
    private var durationMenuItem: NSMenuItem!
    private var modeMenuItem: NSMenuItem!
    private var appSubmenu: NSMenu!
    private var timer: Timer?

    private var selectedMode: RecordingMode = .audioOnly
    private var runningApps: [AppInfo] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        refreshApps()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "mic.circle", accessibilityDescription: "Meeting Recorder") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "🎙"
            }
        }

        let menu = NSMenu()
        menu.delegate = self

        recordingMenuItem = NSMenuItem(title: "Iniciar Gravação", action: #selector(toggleRecording), keyEquivalent: "r")
        recordingMenuItem.target = self
        menu.addItem(recordingMenuItem)

        durationMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        durationMenuItem.isHidden = true
        menu.addItem(durationMenuItem)

        menu.addItem(.separator())

        // Mode: Audio Only
        let audioOnlyItem = NSMenuItem(title: "🎙 Só Áudio", action: #selector(selectAudioOnly), keyEquivalent: "")
        audioOnlyItem.target = self
        audioOnlyItem.state = .on
        audioOnlyItem.tag = 100
        menu.addItem(audioOnlyItem)

        // Mode: Video of App
        let videoItem = NSMenuItem(title: "🖥 Áudio + Tela do App", action: nil, keyEquivalent: "")
        videoItem.tag = 200
        appSubmenu = NSMenu()
        videoItem.submenu = appSubmenu
        menu.addItem(videoItem)

        modeMenuItem = audioOnlyItem

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Atualizar Lista de Apps", action: #selector(refreshAppsList), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let openFolder = NSMenuItem(title: "Abrir Pasta de Gravações", action: #selector(openRecordingsFolder), keyEquivalent: "o")
        openFolder.target = self
        menu.addItem(openFolder)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Sair", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    // MARK: - Mode Selection

    @objc private func selectAudioOnly() {
        selectedMode = .audioOnly
        updateModeChecks()
    }

    @objc private func selectApp(_ sender: NSMenuItem) {
        guard let idx = sender.representedObject as? Int, idx < runningApps.count else { return }
        let app = runningApps[idx]
        selectedMode = .videoOfApp(app.app)
        updateModeChecks(selectedAppBundleId: app.id)
    }

    private func updateModeChecks(selectedAppBundleId: String? = nil) {
        guard let menu = statusItem.menu else { return }

        if let audioItem = menu.item(withTag: 100) {
            audioItem.state = selectedAppBundleId == nil ? .on : .off
        }

        for item in appSubmenu.items {
            if let idx = item.representedObject as? Int, idx < runningApps.count {
                item.state = runningApps[idx].id == selectedAppBundleId ? .on : .off
            }
        }
    }

    // MARK: - Apps List

    private func refreshApps() {
        Task {
            do {
                let apps = try await MeetingRecorder.listRunningApps()
                await MainActor.run {
                    self.runningApps = apps
                    self.rebuildAppSubmenu()
                }
            } catch {}
        }
    }

    @objc private func refreshAppsList() {
        refreshApps()
    }

    private func rebuildAppSubmenu() {
        appSubmenu.removeAllItems()
        for (idx, app) in runningApps.enumerated() {
            let item = NSMenuItem(title: app.displayName, action: #selector(selectApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = idx
            if case .videoOfApp(let sel) = selectedMode, sel.bundleIdentifier == app.id {
                item.state = .on
            }
            if let icon = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first?.icon {
                let resized = NSImage(size: NSSize(width: 16, height: 16))
                resized.lockFocus()
                icon.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
                resized.unlockFocus()
                item.image = resized
            }
            appSubmenu.addItem(item)
        }
    }

    // MARK: - Recording

    @objc private func toggleRecording() {
        if recorder.isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        Task {
            do {
                try await recorder.start(mode: selectedMode)
                await MainActor.run {
                    let label: String
                    switch self.selectedMode {
                    case .audioOnly:
                        label = "⏹ Parar Gravação (Áudio)"
                    case .videoOfApp(let app):
                        label = "⏹ Parar Gravação (\(app.applicationName))"
                    }
                    self.recordingMenuItem.title = label
                    self.durationMenuItem.isHidden = false
                    self.setMenuItemsEnabled(false)
                    self.updateIcon(recording: true)
                    self.startTimer()
                }
            } catch {
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "Erro ao iniciar gravação"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .critical
                    alert.runModal()
                }
            }
        }
    }

    private func stopRecording() {
        let url = recorder.stop()
        recordingMenuItem.title = "Iniciar Gravação"
        durationMenuItem.isHidden = true
        setMenuItemsEnabled(true)
        updateIcon(recording: false)
        stopTimer()

        if let url {
            NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
        }
    }

    private func setMenuItemsEnabled(_ enabled: Bool) {
        guard let menu = statusItem.menu else { return }
        menu.item(withTag: 100)?.isEnabled = enabled
        menu.item(withTag: 200)?.isEnabled = enabled
    }

    private func updateIcon(recording: Bool) {
        let isVideo: Bool
        if case .videoOfApp = selectedMode { isVideo = true } else { isVideo = false }

        let name = recording
            ? (isVideo ? "video.circle.fill" : "record.circle.fill")
            : "mic.circle"
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Meeting Recorder")
        statusItem.button?.image?.isTemplate = !recording
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.recorder.isRecording else { return }
            let elapsed = Int(self.recorder.elapsedTime)
            let h = elapsed / 3600
            let m = (elapsed % 3600) / 60
            let s = elapsed % 60
            self.durationMenuItem.title = h > 0
                ? String(format: "⏺ %d:%02d:%02d", h, m, s)
                : String(format: "⏺ %02d:%02d", m, s)
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func openRecordingsFolder() {
        NSWorkspace.shared.open(MeetingRecorder.recordingsDirectory)
    }

    @objc private func quitApp() {
        if recorder.isRecording { _ = recorder.stop() }
        NSApp.terminate(nil)
    }
}

// MARK: - Menu Delegate (refresh apps on open)

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        if !recorder.isRecording {
            refreshApps()
        }
    }
}
