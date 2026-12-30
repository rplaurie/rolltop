import AppKit

// Core Animation does these in its own process. The views are in their new state at once, so they
// get clicks and keys, and nothing is laid out or drawn again in each frame.
extension NSView {
    /// Shows the view `distance` to the right of its place and moves it there. Slides add up, so
    /// one that starts during another continues smoothly.
    func slide(from distance: CGFloat, duration: TimeInterval) {
        guard distance != 0, duration > 0 else { return }
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = distance
        animation.toValue = 0
        animation.isAdditive = true
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // A key of its own, or it would replace a slide that's under way.
        layer?.add(animation, forKey: "slide \(UUID())")
    }

    /// Fades from a picture of what this shows now to what it shows after the changes that are
    /// under way. If the last fade hasn't ended, it only ends that one: someone who goes on this
    /// quickly doesn't look at it, and several in a row would flicker.
    public func fadeToChanges(duration: TimeInterval) {
        guard let layer else { return }
        if isFading { return endFade() }
        guard duration > 0 else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // What is new can be read from the first frame.
        fade.startProgress = 0.3
        layer.add(fade, forKey: kCATransition)
    }

    public var isFading: Bool { layer?.animation(forKey: kCATransition) != nil }

    public func endFade() { layer?.removeAnimation(forKey: kCATransition) }
}
