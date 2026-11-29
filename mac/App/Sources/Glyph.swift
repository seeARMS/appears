import AppKit

/// The menu bar glyph, drawn in code as template images so it reads in light, dark and
/// tinted menu bars. Orbit leaves a gap at the upper right for a discovery.
enum GlyphImage {
    static let rotationDuration: TimeInterval = 4
    /// Rotate for two full turns (8 seconds) as a calm attention cue, then settle on the still dot.
    static let rotationTurns = 2
    static let framesPerSecond = 20
    static let frameCount = Int(rotationDuration) * framesPerSecond

    static func rotation(at elapsed: TimeInterval) -> CGFloat {
        let frame = Int(max(0, elapsed) * Double(framesPerSecond)) % frameCount
        return CGFloat(frame) / CGFloat(frameCount) * 2 * .pi
    }

    /// Pre-rasterized 2× Retina bitmap template image so animating the status item doesn't
    /// invoke a software CG drawing closure across every display 20–30 times a second.
    static func image(for glyph: AppModel.Glyph, rotation: CGFloat = 0) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let scale = 2
        let pixels = Int(size.width) * scale
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        if let graphics = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = graphics
            let context = graphics.cgContext
            // Flip to top-left origin matching OrbitGeometry's 24×24 coordinate space.
            context.translateBy(x: 0, y: CGFloat(pixels))
            context.scaleBy(x: CGFloat(pixels) / 24, y: -CGFloat(pixels) / 24)
            if glyph == .found {
                // Rotate the whole mark inside its existing image bounds. All angles fit,
                // including the detached dot; the status item's hit target stays still.
                context.translateBy(x: 12, y: 12)
                context.rotate(by: rotation)
                context.translateBy(x: -12, y: -12)
            }
            context.setStrokeColor(NSColor.black.cgColor)
            context.setFillColor(NSColor.black.cgColor)
            context.setLineWidth(OrbitGeometry.lineWidth)
            context.setLineCap(.round)
            context.addPath(OrbitGeometry.ring(indexing: glyph == .working))
            context.strokePath()
            switch glyph {
            case .idle, .working:
                break
            case .found:
                context.fillEllipse(in: OrbitGeometry.dot())
            case .paused:
                context.setLineWidth(1.8)
                for x in [9.5, 13.5] {
                    context.move(to: CGPoint(x: x, y: 10.3))
                    context.addLine(to: CGPoint(x: x, y: 15.3))
                }
                context.strokePath()
            case .needsSetup:
                context.setLineWidth(1.9)
                context.move(to: CGPoint(x: 11.5, y: 9.1))
                context.addLine(to: CGPoint(x: 11.5, y: 12.3))
                context.strokePath()
                context.fillEllipse(in: CGRect(x: 10.5, y: 14.5, width: 2, height: 2))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        image.isTemplate = true
        image.accessibilityDescription = switch glyph {
        case .idle: "Appears"
        case .working: "Appears is indexing"
        case .found: "Appears has something"
        case .paused: "Appears is paused"
        case .needsSetup: "Appears needs setup"
        }
        return image
    }
}

/// Animates only a discovery that's still waiting. Template images retain the system's
/// menu bar tint and highlighted appearance, without rotating the button or its hit target.
@MainActor
final class StatusGlyphAnimator: NSObject {
    private weak var button: NSStatusBarButton?
    private var glyph: AppModel.Glyph?
    private var alertStyle: MatchAlertStyle = .motion
    private var discoveryAt: Date?
    private var settledForCurrentMatch = false
    private var animation: Task<Void, Never>?
    private var displayAsleep = false
    private var sessionInactive = false
    private lazy var frames = (0..<GlyphImage.frameCount).map {
        GlyphImage.image(for: .found, rotation: CGFloat($0) / CGFloat(GlyphImage.frameCount) * 2 * .pi)
    }

    init(button: NSStatusBarButton) {
        self.button = button
        super.init()
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.addObserver(self, selector: #selector(refresh), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        notifications.addObserver(self, selector: #selector(displaySlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        notifications.addObserver(self, selector: #selector(displayWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        notifications.addObserver(self, selector: #selector(sessionResigned), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        notifications.addObserver(self, selector: #selector(sessionActivated), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .NSProcessInfoPowerStateDidChange, object: nil)
    }

    deinit {
        animation?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    func update(_ glyph: AppModel.Glyph, style: MatchAlertStyle = .motion, discoveryAt: Date? = nil) {
        let isNewDiscovery = glyph == .found && discoveryAt != nil && discoveryAt != self.discoveryAt
        guard self.glyph != glyph || alertStyle != style || isNewDiscovery else { return }
        if self.glyph != glyph || isNewDiscovery || style == .motion {
            settledForCurrentMatch = false
        }
        self.glyph = glyph
        alertStyle = style
        self.discoveryAt = glyph == .found ? discoveryAt : nil
        refresh()
    }

    @objc private func displaySlept() { displayAsleep = true; refresh() }
    @objc private func displayWoke() { displayAsleep = false; refresh() }
    @objc private func sessionResigned() { sessionInactive = true; refresh() }
    @objc private func sessionActivated() { sessionInactive = false; refresh() }

    @objc private func refresh() {
        animation?.cancel()
        animation = nil
        guard let glyph else { return }
        let resting = glyph == .found ? frames[0] : GlyphImage.image(for: glyph)
        button?.image = resting
        guard glyph == .found, alertStyle == .motion, !settledForCurrentMatch, !displayAsleep, !sessionInactive,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let totalDuration = GlyphImage.rotationDuration * Double(GlyphImage.rotationTurns)
        let frameInterval = 1.0 / Double(GlyphImage.framesPerSecond)
        animation = Task { [weak self] in
            while !Task.isCancelled {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                if elapsed >= totalDuration {
                    self?.settledForCurrentMatch = true
                    self?.button?.image = self?.frames[0]
                    return
                }
                self?.drawFrame(elapsed: elapsed)
                do { try await Task.sleep(for: .seconds(frameInterval)) }
                catch { return }
            }
        }
    }

    private func drawFrame(elapsed: TimeInterval) {
        let frame = Int(elapsed * Double(GlyphImage.framesPerSecond)) % GlyphImage.frameCount
        button?.image = frames[frame]
    }
}
