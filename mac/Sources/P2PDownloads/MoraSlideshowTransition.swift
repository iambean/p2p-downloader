import AppKit
import QuartzCore
import SwiftUI

enum SlideshowEffect: String, CaseIterable {
    case fade = "淡入淡出"
    case tiles = "小方格"
    case blinds = "百叶窗"
    case left = "向左抽拉"
    case right = "向右抽拉"
    case up = "向上抽拉"
    case down = "向下抽拉"

    static let preferenceKey = "MoraSlideshowEffect"
    static let defaultPreference = "随机"
    static var preferences: [String] { [defaultPreference] + allCases.map(\.rawValue) }
}

struct SlideshowFrame: NSViewRepresentable {
    let image: CGImage
    let index: Int
    let effect: SlideshowEffect?
    let duration: TimeInterval

    func makeNSView(context: Context) -> SlideshowSurface { SlideshowSurface() }

    func updateNSView(_ view: SlideshowSurface, context: Context) {
        view.show(image, index: index, effect: effect, duration: duration)
    }
}

/// Keep at most the outgoing and incoming frames, even during key repeat.
final class SlideshowSurface: NSView {
    private let stage = CALayer()
    private var displayedIndex: Int?
    private var current: CALayer?
    private var outgoing: CALayer?
    private var lastEffect: SlideshowEffect?

    override init(frame: NSRect) {
        super.init(frame: frame)
        stage.backgroundColor = NSColor.black.cgColor
        stage.masksToBounds = true
        stage.isGeometryFlipped = true
        layer = stage
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        guard let current, current.frame != stage.bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        finishTransition()
        current.frame = stage.bounds
        CATransaction.commit()
    }

    func show(_ image: CGImage, index: Int, effect preferredEffect: SlideshowEffect?, duration: TimeInterval) {
        guard displayedIndex != index else { return }
        displayedIndex = index
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        finishTransition()

        let incoming = CALayer()
        incoming.frame = stage.bounds
        incoming.backgroundColor = NSColor.black.cgColor
        incoming.contents = image
        incoming.contentsGravity = .resizeAspect
        outgoing = current
        current = incoming
        stage.addSublayer(incoming)
        guard let outgoing, duration > 0, !incoming.bounds.isEmpty else {
            finishTransition()
            return
        }

        CATransaction.setCompletionBlock { [weak self, weak incoming] in
            DispatchQueue.main.async {
                guard let self, let incoming, self.current === incoming else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.finishTransition()
                CATransaction.commit()
            }
        }
        func animate(_ target: CALayer, _ key: String, from: Any, to: Any) {
            let motion = CABasicAnimation(keyPath: key)
            motion.fromValue = from
            motion.toValue = to
            motion.duration = duration
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            motion.fillMode = .forwards
            motion.isRemovedOnCompletion = false
            target.add(motion, forKey: key)
        }
        let box = incoming.bounds
        let effect = preferredEffect ?? SlideshowEffect.allCases.filter { $0 != lastEffect }.randomElement() ?? .fade
        lastEffect = effect
        switch effect {
        case .fade:
            animate(incoming, "opacity", from: 0, to: 1)
        case .tiles, .blinds:
            let mask = CAShapeLayer()
            mask.frame = box
            let open = Self.revealPath(in: box, tiles: effect == .tiles, fraction: 1)
            mask.path = open
            incoming.mask = mask
            animate(mask, "path", from: Self.revealPath(in: box, tiles: effect == .tiles, fraction: 0.0001), to: open)
        case .left, .right, .up, .down:
            let horizontal = effect == .left || effect == .right
            let distance = horizontal ? box.width : box.height
            // Layer translations on macOS use positive Y toward the top of the screen.
            let start = effect == .left || effect == .down ? distance : -distance
            let axis = horizontal ? "transform.translation.x" : "transform.translation.y"
            animate(incoming, axis, from: start, to: 0)
            animate(outgoing, axis, from: 0, to: -start)
        }
    }

    private func finishTransition() {
        outgoing?.removeFromSuperlayer()
        outgoing = nil
        current?.removeAllAnimations()
        current?.mask = nil
    }

    private static func revealPath(in box: CGRect, tiles: Bool, fraction: CGFloat) -> CGPath {
        let rows = tiles ? 10 : 12
        let columns = tiles ? max(1, Int((CGFloat(rows) * box.width / box.height).rounded())) : 1
        let w = box.width / CGFloat(columns), h = box.height / CGFloat(rows)
        let path = CGMutablePath()
        for row in 0..<rows {
            for column in 0..<columns {
                let cell = CGRect(x: CGFloat(column) * w, y: CGFloat(row) * h, width: w, height: h)
                if tiles {
                    path.addRect(cell.insetBy(dx: w * (1 - fraction) / 2, dy: h * (1 - fraction) / 2))
                } else {
                    path.addRect(CGRect(x: 0, y: cell.minY, width: w, height: h * fraction))
                }
            }
        }
        return path
    }
}
