#if canImport(UIKit)
import AVFoundation
import UIKit

/// The video, or a Live Photo's motion, drawn over its photo: a plain `AVPlayerLayer`, no player chrome of its own.
@MainActor
final class PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }   // swiftlint:disable:this force_cast
    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
        isUserInteractionEnabled = false
        alpha = 0
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// Photos' video bar: play/pause beside a strip of the video's own frames, with a playhead that can be dragged.
@MainActor
final class VideoControlsView: UIView {
    let playButton = Glass.plainButton(symbol: "pause.fill", label: localized("Pause"))
    var onPlayPause: (() -> Void)?
    /// A position in seconds; `ended` when the finger lifts.
    var onSeek: ((_ seconds: Double, _ ended: Bool) -> Void)?
    private(set) var duration: Double = 0

    private let glass = Glass.capsule()
    private let strip = UIView()
    private let playhead = UIView()
    private let timeLabel = UILabel()
    private var frameLayers: [CALayer] = []
    private var framesTask: Task<Void, Never>?
    private var progress: Double = 0
    private var loadedAsset: AVAsset?

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        glass.contentView.addSubview(playButton)
        playButton.addAction(UIAction { [weak self] _ in self?.onPlayPause?() }, for: .primaryActionTriggered)
        strip.clipsToBounds = true
        strip.layer.cornerRadius = 6
        strip.layer.cornerCurve = .continuous
        strip.backgroundColor = UIColor(white: 0.5, alpha: 0.25)
        glass.contentView.addSubview(strip)
        playhead.backgroundColor = .white
        playhead.layer.cornerRadius = 1.5
        playhead.layer.shadowColor = UIColor.black.cgColor
        playhead.layer.shadowOpacity = 0.4
        playhead.layer.shadowRadius = 2
        playhead.layer.shadowOffset = .zero
        glass.contentView.addSubview(playhead)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        timeLabel.textColor = .white
        timeLabel.layer.shadowColor = UIColor.black.cgColor
        timeLabel.layer.shadowOpacity = 0.5
        timeLabel.layer.shadowRadius = 2
        timeLabel.layer.shadowOffset = .zero
        timeLabel.alpha = 0
        glass.contentView.addSubview(timeLabel)
        strip.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(scrub)))
        strip.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(scrub)))
        isAccessibilityElement = false
        strip.isAccessibilityElement = true
        strip.accessibilityLabel = localized("Video Position")
        strip.accessibilityTraits = .adjustable
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        playButton.frame = CGRect(x: 4, y: (bounds.height - 44) / 2, width: 44, height: 44)
        strip.frame = CGRect(x: 52, y: 6, width: max(bounds.width - 52 - 10, 0), height: bounds.height - 12)
        layoutFrames()
        placePlayhead()
    }

    /// Whether the bar shows the video as playing (the viewer resumes on this after a drag or a scrub).
    private(set) var isPlaying = false

    func setPlaying(_ playing: Bool) {
        isPlaying = playing
        playButton.configuration?.image = UIImage(systemName: playing ? "pause.fill" : "play.fill")
        playButton.accessibilityLabel = playing ? localized("Pause") : localized("Play")
    }

    /// The playing position, in seconds.
    func setProgress(_ seconds: Double) {
        progress = seconds
        placePlayhead()
        strip.accessibilityValue = Self.format(seconds)
    }

    /// A new video: its length and its frames along the strip.
    func load(_ asset: AVAsset, duration: Double) {
        self.duration = max(duration, 0)
        guard asset !== loadedAsset else { return }
        loadedAsset = asset
        framesTask?.cancel()
        frameLayers.forEach { $0.removeFromSuperlayer() }
        frameLayers = []
        setNeedsLayout()
        layoutIfNeeded()
        let count = frameLayers.count, length = self.duration
        guard count > 0, length > 0 else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        let times = (0..<count).map { CMTime(seconds: length * (Double($0) + 0.5) / Double(count), preferredTimescale: 600) }
        framesTask = Task { [weak self] in
            var i = 0
            for await result in generator.images(for: times) {
                guard let self, !Task.isCancelled else { return }
                if let image = try? result.image, i < frameLayers.count { frameLayers[i].contents = image }
                i += 1
            }
        }
    }

    func reset() {
        isPlaying = false
        framesTask?.cancel()
        loadedAsset = nil
        frameLayers.forEach { $0.removeFromSuperlayer() }
        frameLayers = []
        progress = 0
        placePlayhead()
    }

    private func layoutFrames() {
        guard strip.bounds.width > 0 else { return }
        let side = strip.bounds.height * 0.75
        let count = max(Int((strip.bounds.width / side).rounded(.up)), 1)
        if frameLayers.count != count {
            frameLayers.forEach { $0.removeFromSuperlayer() }
            frameLayers = (0..<count).map { _ in
                let l = CALayer()
                l.contentsGravity = .resizeAspectFill
                l.masksToBounds = true
                return l
            }
            frameLayers.forEach(strip.layer.addSublayer)
        }
        let w = strip.bounds.width / CGFloat(count)
        for (i, l) in frameLayers.enumerated() { l.frame = CGRect(x: CGFloat(i) * w, y: 0, width: w + 0.5, height: strip.bounds.height) }
    }

    private func placePlayhead() {
        let share = duration > 0 ? min(max(progress / duration, 0), 1) : 0
        let x = strip.frame.minX + strip.frame.width * share
        playhead.frame = CGRect(x: x - 1.5, y: strip.frame.minY - 3, width: 3, height: strip.frame.height + 6)
        timeLabel.text = Self.format(progress)
        timeLabel.sizeToFit()
        timeLabel.center = CGPoint(x: min(max(x, strip.frame.minX + timeLabel.bounds.width / 2), strip.frame.maxX - timeLabel.bounds.width / 2),
                                   y: strip.frame.midY)
    }

    @objc private func scrub(_ gesture: UIGestureRecognizer) {
        guard duration > 0 else { return }
        let x = gesture.location(in: strip).x
        let seconds = Double(min(max(x / max(strip.bounds.width, 1), 0), 1)) * duration
        let ended = gesture.state == .ended || gesture.state == .cancelled || gesture is UITapGestureRecognizer
        UIView.animate(withDuration: 0.15) { self.timeLabel.alpha = ended ? 0 : 1 }
        setProgress(seconds)
        onSeek?(seconds, ended)
    }

    override func accessibilityIncrement() { onSeek?(min(progress + 5, duration), true) }
    override func accessibilityDecrement() { onSeek?(max(progress - 5, 0), true) }

    private static func format(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
#endif
