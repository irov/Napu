import AppKit
import AVFoundation
import QuartzCore
import UniformTypeIdentifiers

struct MediaDetails: Sendable {
    let duration: TimeInterval?
    let hasVideo: Bool
    let videoSize: CGSize?

    var durationLabel: String? {
        guard let duration else { return nil }
        if duration < 1 { return "\(Int((duration * 1_000).rounded())) ms" }
        let pattern: Duration.TimeFormatStyle.Pattern = duration >= 3_600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(duration).formatted(.time(pattern: pattern))
    }

    func bitrateLabel(byteCount: Int) -> String? {
        guard let duration else { return nil }
        let bitrate = Double(byteCount) * 8 / duration
        guard bitrate.isFinite else { return nil }
        let megabits = bitrate >= 1_000_000
        let value = bitrate / (megabits ? 1_000_000 : 1_000)
        return "\(value.formatted(.number.precision(.fractionLength(0...1)))) \(megabits ? "Mb/s" : "kb/s")"
    }
}

struct LoadedMedia: Sendable {
    let url: URL
    let version: FileVersion
    let details: MediaDetails
}

enum MediaOpenError: LocalizedError {
    case unplayable

    var errorDescription: String? { "This file could not be played by the macOS player." }
}

extension FileStore {
    static func hasMediaExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        // TypeScript shares these extensions with MPEG transport streams.
        guard ext != "ts", ext != "mts", let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .audio)
    }

    func loadMedia(_ requestedURL: URL) async throws -> LoadedMedia {
        let (url, before) = try await perform {
            let url = Self.canonical(requestedURL)
            guard let version = try Self.version(url) else { throw CocoaError(.fileReadNoSuchFile) }
            return (url, version)
        }
        let asset = AVURLAsset(url: url)
        let details: MediaDetails
        do {
            let (playable, tracks) = try await asset.load(.isPlayable, .tracks)
            let video = tracks.first { $0.mediaType == .video }
            guard playable, video != nil || tracks.contains(where: { $0.mediaType == .audio }) else { throw MediaOpenError.unplayable }
            let seconds = (try? await asset.load(.duration))?.seconds ?? 0
            let duration = seconds.isFinite && seconds > 0 && seconds < Double(Int64.max) ? seconds : nil
            var videoSize: CGSize?
            if let video, let (size, transform) = try? await video.load(.naturalSize, .preferredTransform) {
                let displaySize = CGRect(origin: .zero, size: size).applying(transform).size
                if displaySize.width > 0, displaySize.width < CGFloat(Int.max),
                   displaySize.height > 0, displaySize.height < CGFloat(Int.max) {
                    videoSize = displaySize
                }
            }
            details = MediaDetails(duration: duration, hasVideo: video != nil, videoSize: videoSize)
        } catch {
            throw MediaOpenError.unplayable
        }
        let unchanged = try await perform {
            try Self.version(url)?.matchesDataAttributes(before) == true
        }
        guard unchanged else { throw DocumentError.changedOnDisk }
        return LoadedMedia(url: url, version: before, details: details)
    }
}

@MainActor
private final class PlaybackSurface: NSView {
    var leaveFullScreen: (() -> Void)?
    var layoutIndicators: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        layoutIndicators?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, isInFullScreenMode { leaveFullScreen?() }
        else { super.keyDown(with: event) }
    }
}

@MainActor
private final class PlaybackTimeline: NSSlider {
    private(set) var isDragging = false

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        defer { isDragging = false }
        super.mouseDown(with: event)
    }
}

@MainActor
private final class PlaybackViewport: NSView {
    var onClick: (() -> Void)?
    private var clickStart: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        clickStart = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = clickStart else { return }
        clickStart = nil
        let end = event.locationInWindow
        if bounds.contains(convert(end, from: nil)), hypot(end.x - start.x, end.y - start.y) <= 4 {
            onClick?()
        }
    }
}

@MainActor
private final class AudioPlaybackIndicator: NSView {
    private static let size = NSSize(width: 42, height: 44)
    private let bars: [CALayer]
    private var playing = false

    init() {
        let heights: [CGFloat] = [9, 17, 28, 37, 26, 18, 10]
        bars = heights.enumerated().map { index, height in
            let bar = CALayer()
            bar.bounds = CGRect(x: 0, y: 0, width: 2.5, height: height)
            bar.position = CGPoint(x: Self.size.width / 2 + CGFloat(index - 3) * 5, y: Self.size.height / 2)
            bar.cornerRadius = 1.25
            return bar
        }
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        let backing = CALayer()
        for bar in bars { backing.addSublayer(bar) }
        layer = backing
        wantsLayer = true
        setAccessibilityIdentifier("audioPlaybackIndicator")
        setAccessibilityElement(false)
        updateColor()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { Self.size }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    func setPlaying(_ playing: Bool) {
        guard self.playing != playing else { return }
        self.playing = playing
        updateColor()
        let keyPath = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "opacity" : "transform.scale.y"
        for (index, bar) in bars.enumerated() {
            if playing {
                let pulse = CAKeyframeAnimation(keyPath: keyPath)
                pulse.values = [1, 0.42, 0.93, 0.64, 1]
                pulse.calculationMode = .cubic
                pulse.duration = 0.68 + Double(index % 3) * 0.17
                pulse.timeOffset = Double(index) * 0.11
                pulse.repeatCount = .infinity
                bar.add(pulse, forKey: "audioPlayback")
            } else {
                bar.removeAnimation(forKey: "audioPlayback")
            }
        }
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = (playing ? NSColor.secondaryLabelColor : .tertiaryLabelColor).cgColor
            for bar in bars { bar.backgroundColor = color }
        }
    }
}

@MainActor
private final class PlaybackOverlay: NSView {
    private static let size = NSSize(width: 58, height: 58)
    private let glyph = NSImageView()
    private var playing: Bool?
    private var transition: Task<Void, Never>?

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        layer?.cornerRadius = Self.size.width / 2
        setAccessibilityIdentifier("playbackOverlay")
        setAccessibilityElement(false)
        glyph.imageScaling = .scaleNone
        glyph.contentTintColor = .white
        glyph.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glyph)
        NSLayoutConstraint.activate([glyph.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     glyph.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { nil }

    deinit { transition?.cancel() }

    override var intrinsicContentSize: NSSize { Self.size }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setPlaying(_ playing: Bool) {
        guard self.playing != playing else { return }
        let showPause = self.playing == true && !playing
        self.playing = playing
        transition?.cancel()
        layer?.removeAnimation(forKey: "playbackFade")
        setOpacity(1)
        setIcon(pausing: showPause)

        guard playing || showPause else { return }
        transition = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(playing ? 140 : 180))
            guard !Task.isCancelled, let self else { return }
            if playing { fadeOut() }
            else { setIcon(pausing: false) }
        }
    }

    private func setIcon(pausing: Bool) {
        glyph.image = NSImage(systemSymbolName: pausing ? "pause.fill" : "play.fill", accessibilityDescription: pausing ? "Pause" : "Play")?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .semibold))
    }

    private func setOpacity(_ opacity: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.opacity = opacity
        CATransaction.commit()
    }

    private func fadeOut() {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.28
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        setOpacity(0)
        layer?.add(fade, forKey: "playbackFade")
    }
}

@MainActor
final class MediaPlayerView: NSView {
    let fileURL: URL
    let player: AVPlayer
    private let details: MediaDetails
    private let surface = PlaybackSurface(frame: NSRect(x: 0, y: 0, width: 650, height: 220))
    private let viewport = PlaybackViewport()
    private let audioIndicator: AudioPlaybackIndicator?
    private let playbackOverlay = PlaybackOverlay()
    private let playButton = NSButton()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let muteButton = NSButton()
    private let fullScreenButton = NSButton()
    private let timeline = PlaybackTimeline()
    private let elapsed = NSTextField(labelWithString: "0:00")
    private let total = NSTextField(labelWithString: "—")
    private let volume = NSSlider()
    private let speed = NSPopUpButton(frame: .zero, pullsDown: false)
    private let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    private var timeObserver: Any?
    private var playbackObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?

    init(url: URL, details: MediaDetails) {
        fileURL = url
        self.details = details
        player = AVPlayer(url: url)
        audioIndicator = details.hasVideo ? nil : AudioPlaybackIndicator()
        super.init(frame: surface.frame)
        setAccessibilityIdentifier("mediaPlayer")
        buildLayout()
        updateBackground()
        refreshPlayback()
        watchPlayback()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        if surface.superview === self { surface.frame = bounds }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    func deactivate() {
        player.pause()
        leaveFullScreen()
    }

    private func buildLayout() {
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        surface.leaveFullScreen = { [weak self] in self?.leaveFullScreen() }
        surface.layoutIndicators = { [weak self] in self?.updateIndicatorVisibility() }

        viewport.setAccessibilityIdentifier("mediaViewport")
        viewport.onClick = { [weak self] in self?.togglePlayback() }
        if details.hasVideo {
            let videoLayer = AVPlayerLayer(player: player)
            videoLayer.videoGravity = .resizeAspect
            viewport.layer = videoLayer
        }
        viewport.wantsLayer = true

        let bar = NSVisualEffectView()
        bar.material = .windowBackground
        bar.blendingMode = .withinWindow
        bar.setAccessibilityIdentifier("mediaControls")
        for view in [viewport, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(view)
        }
        // Several stacked rows can leave less than the normal control bar height for the whole player.
        let controlHeight = bar.heightAnchor.constraint(equalToConstant: 44)
        controlHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            viewport.leadingAnchor.constraint(equalTo: surface.leadingAnchor), viewport.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            viewport.topAnchor.constraint(equalTo: surface.topAnchor), viewport.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: surface.leadingAnchor), bar.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: surface.bottomAnchor), controlHeight
        ])

        if let audioIndicator {
            audioIndicator.translatesAutoresizingMaskIntoConstraints = false
            viewport.addSubview(audioIndicator)
            NSLayoutConstraint.activate([audioIndicator.centerXAnchor.constraint(equalTo: viewport.centerXAnchor),
                                         audioIndicator.centerYAnchor.constraint(equalTo: viewport.centerYAnchor)])
        }
        playbackOverlay.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(playbackOverlay, positioned: .above, relativeTo: viewport)
        NSLayoutConstraint.activate([playbackOverlay.centerXAnchor.constraint(equalTo: viewport.centerXAnchor),
                                     playbackOverlay.centerYAnchor.constraint(equalTo: viewport.centerYAnchor)])

        configure(backButton, symbol: "gobackward.15", title: "Back 15 Seconds", action: #selector(skipBack))
        configure(playButton, symbol: "play.fill", title: "Play", action: #selector(togglePlayback))
        configure(forwardButton, symbol: "goforward.15", title: "Forward 15 Seconds", action: #selector(skipForward))
        configure(muteButton, symbol: "speaker.wave.2", title: "Mute", action: #selector(toggleMute))
        playButton.setAccessibilityIdentifier("mediaPlayPause")
        playButton.keyEquivalent = " "
        playButton.keyEquivalentModifierMask = []

        for label in [elapsed, total] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        timeline.target = self
        timeline.action = #selector(scrub)
        timeline.isContinuous = false
        timeline.setAccessibilityIdentifier("mediaTimeline")
        timeline.setAccessibilityLabel("Playback Position")
        timeline.setContentHuggingPriority(.defaultLow, for: .horizontal)

        speed.addItems(withTitles: rates.map { "\($0.formatted(.number.precision(.fractionLength(0...2))))×" })
        speed.selectItem(at: 2)
        speed.controlSize = .small
        speed.toolTip = "Playback Speed"
        speed.setAccessibilityIdentifier("mediaSpeed")
        speed.setAccessibilityLabel("Playback Speed")
        speed.target = self
        speed.action = #selector(changeSpeed)

        volume.minValue = 0
        volume.maxValue = 1
        volume.doubleValue = Double(player.volume)
        volume.controlSize = .small
        volume.isContinuous = true
        volume.target = self
        volume.action = #selector(changeVolume)
        volume.setAccessibilityIdentifier("mediaVolume")
        volume.setAccessibilityLabel("Volume")
        volume.translatesAutoresizingMaskIntoConstraints = false
        volume.widthAnchor.constraint(equalToConstant: 66).isActive = true

        let row = NSStackView(views: [backButton, playButton, forwardButton, elapsed, timeline, total, speed, muteButton, volume])
        if details.hasVideo {
            configure(fullScreenButton, symbol: "arrow.up.left.and.arrow.down.right", title: "Full Screen", action: #selector(toggleFullScreen))
            fullScreenButton.setAccessibilityIdentifier("mediaFullScreen")
            row.addArrangedSubview(fullScreenButton)
        }
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        // Fixed controls used to squeeze the timeline to zero and draw its knob over the times. Detach
        // secondary controls in pairs where appropriate and let AppKit bring them back as the pane grows.
        row.setClippingResistancePriority(.init(749), for: .horizontal)
        timeline.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        row.setVisibilityPriority(.init(500), for: volume)
        row.setVisibilityPriority(.init(550), for: speed)
        for button in [backButton, forwardButton] { row.setVisibilityPriority(.init(600), for: button) }
        for label in [elapsed, total] { row.setVisibilityPriority(.init(650), for: label) }
        row.setVisibilityPriority(.init(700), for: muteButton)
        if details.hasVideo { row.setVisibilityPriority(.init(750), for: fullScreenButton) }
        row.setVisibilityPriority(.init(800), for: timeline)
        row.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(separator)
        bar.addSubview(row)
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: bar.topAnchor), separator.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12), row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
    }

    private func configure(_ button: NSButton, symbol: String, title: String, action: Selector) {
        button.isBordered = false
        button.bezelStyle = .inline
        button.imagePosition = .imageOnly
        button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 28), button.heightAnchor.constraint(equalToConstant: 28)])
        setIcon(on: button, symbol: symbol, title: title)
    }

    private func setIcon(on button: NSButton, symbol: String, title: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.toolTip = title
        button.setAccessibilityLabel(title)
    }

    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            viewport.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        }
    }

    private var duration: TimeInterval? {
        let seconds = player.currentItem?.duration.seconds ?? 0
        return seconds.isFinite && seconds > 0 ? seconds : details.duration
    }

    private func watchPlayback() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTimeline() }
        }
        playbackObservation = player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor in self?.refreshPlayback() }
        }
        itemObservation = player.currentItem?.observe(\.status) { [weak self] _, _ in
            Task { @MainActor in self?.refreshPlayback() }
        }
    }

    private func updateIndicatorVisibility() {
        // The centered badge and audio bars otherwise spill into the tabs when a row is dragged short.
        // The surface also lays out independently while it is in a full-screen window.
        func fits(_ indicator: NSView) -> Bool {
            let size = indicator.intrinsicContentSize
            return size.width <= viewport.bounds.width && size.height <= viewport.bounds.height
        }
        playbackOverlay.isHidden = !playButton.isEnabled || !fits(playbackOverlay)
        if let audioIndicator { audioIndicator.isHidden = !fits(audioIndicator) }
    }

    private func refreshPlayback() {
        let status = player.timeControlStatus
        let paused = status == .paused
        if status != .waitingToPlayAtSpecifiedRate { playbackOverlay.setPlaying(!paused) }
        audioIndicator?.setPlaying(status == .playing)
        setIcon(on: playButton, symbol: paused ? "play.fill" : "pause.fill", title: paused ? "Play" : "Pause")
        playButton.isEnabled = player.currentItem?.status != .failed
        updateIndicatorVisibility()
        let canSeek = duration != nil && player.currentItem?.status == .readyToPlay
        timeline.isEnabled = canSeek
        backButton.isEnabled = canSeek
        forwardButton.isEnabled = canSeek
        refreshTimeline()
    }

    private func refreshTimeline() {
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        if !timeline.isDragging {
            timeline.maxValue = duration ?? 1
            timeline.doubleValue = current
        }
        let pattern: Duration.TimeFormatStyle.Pattern = (duration ?? current) >= 3_600 ? .hourMinuteSecond : .minuteSecond
        let time = Duration.seconds(max(0, current)).formatted(.time(pattern: pattern))
        let length = duration.map { Duration.seconds($0).formatted(.time(pattern: pattern)) } ?? "—"
        if elapsed.stringValue != time { elapsed.stringValue = time }
        if total.stringValue != length { total.stringValue = length }
    }

    @objc private func togglePlayback() {
        guard player.currentItem?.status != .failed else { return }
        if player.timeControlStatus == .paused {
            if let duration, player.currentTime().seconds >= duration { seek(to: 0) }
            player.play()
        } else {
            player.pause()
        }
    }

    private func seek(to seconds: TimeInterval) {
        guard let duration, seconds.isFinite else { return }
        let target = CMTime(seconds: min(duration, max(0, seconds)), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    @objc private func skipBack() { seek(to: player.currentTime().seconds - 15) }
    @objc private func skipForward() { seek(to: player.currentTime().seconds + 15) }
    @objc private func scrub() { seek(to: timeline.doubleValue) }

    @objc private func toggleMute() {
        player.isMuted.toggle()
        updateMuteIcon()
    }

    @objc private func changeVolume() {
        player.volume = volume.floatValue
        player.isMuted = false
        updateMuteIcon()
    }

    private func updateMuteIcon() {
        let muted = player.isMuted || player.volume == 0
        setIcon(on: muteButton, symbol: muted ? "speaker.slash" : "speaker.wave.2", title: player.isMuted ? "Unmute" : "Mute")
    }

    @objc private func changeSpeed() {
        let rate = rates[speed.indexOfSelectedItem]
        player.defaultRate = rate
        if player.timeControlStatus != .paused { player.rate = rate }
    }

    @objc private func toggleFullScreen() {
        if surface.isInFullScreenMode {
            leaveFullScreen()
            return
        }
        guard let screen = window?.screen, surface.enterFullScreenMode(screen, withOptions: [.fullScreenModeAllScreens: false]) else { return }
        setIcon(on: fullScreenButton, symbol: "arrow.down.right.and.arrow.up.left", title: "Exit Full Screen")
        surface.window?.makeFirstResponder(surface)
    }

    private func leaveFullScreen() {
        guard surface.isInFullScreenMode else { return }
        surface.exitFullScreenMode(options: nil)
        surface.frame = bounds
        setIcon(on: fullScreenButton, symbol: "arrow.up.left.and.arrow.down.right", title: "Full Screen")
    }
}
