import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ImageIO
import QuartzCore
import Security
import UserNotifications

/// Switching between collapsed, drag pill and expanded with the spring animation.
extension MainFlutterWindow {
  func edgeScaleTransform(
    size: NSSize,
    sx: CGFloat,
    sy: CGFloat,
    tx: CGFloat = 0,
    anchorYRatio: CGFloat = 0.5
  ) -> CATransform3D {
    let px: CGFloat = (dockSide == .left) ? 0.0 : size.width
    let py: CGFloat = size.height * min(max(anchorYRatio, 0.14), 0.86)
    let signedTx: CGFloat = (dockSide == .left) ? -tx : tx
    var t = CATransform3DIdentity
    t = CATransform3DTranslate(t, px + signedTx, py, 0)
    t = CATransform3DScale(t, sx, sy, 1.0)
    t = CATransform3DTranslate(t, -px, -py, 0)
    return t
  }

  /// A spring with damping ratio 1: settles quickly without overshooting, so the
  /// drawer never visibly bounces past its final size.
  static func criticallyDampedSpring(
    from start: CATransform3D, mass: CGFloat, stiffness: CGFloat
  ) -> CASpringAnimation {
    let spring = CASpringAnimation(keyPath: "transform")
    spring.fromValue = NSValue(caTransform3D: start)
    spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
    spring.mass = mass
    spring.stiffness = stiffness
    spring.damping = 2.0 * sqrt(stiffness * mass)
    spring.duration = spring.settlingDuration
    return spring
  }

  /// Runs `reveal` once Flutter reports a frame drawn for `targetMode`, so the
  /// previous mode's layout is never shown in the resized window. Falls back
  /// after a short timeout (older Dart side, or a dropped message).
  func revealWhenFlutterDrew(_ targetMode: DrawerMode, reveal: @escaping () -> Void) {
    revealToken += 1
    let token = revealToken
    pendingReveal = (targetMode, token, reveal)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
      self?.runPendingReveal(token: token)
    }
  }

  func flutterDrewFrame(modeName: String?) {
    guard let pending = pendingReveal, pending.mode.rawValue == modeName else { return }
    // Give the raster thread one display frame to present what Dart just built.
    let token = pending.token
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
      self?.runPendingReveal(token: token)
    }
  }

  func runPendingReveal(token: Int) {
    guard let pending = pendingReveal, pending.token == token else { return }
    pendingReveal = nil
    pending.run()
  }

  func relativeAnchorYRatio(for frame: NSRect, on screen: NSRect) -> CGFloat {
    let anchorY = screen.minY + (screen.height * dockYRatio)
    return (anchorY - frame.minY) / max(frame.height, 1.0)
  }

  func transitionTo(
    _ target: DrawerMode,
    on targetScreen: NSRect? = nil,
    animated: Bool,
    activateFocus: Bool = false,
    restoreFocus: Bool = false
  ) {
    guard isEdgeMode else { return }
    if mode == target { return }

    expandedDragOffset = nil
    let previous = mode
    let screen = targetScreen ?? activeScreen().visibleFrame
    let targetFrame = frameFor(target, on: screen)

    if target == .expanded && activateFocus {
      capturePreviousAppIfNeeded()
    } else if previous == .expanded && target == .collapsed {
      openedByDrag = false
      if restoreFocus {
        restorePreviousAppFocus()
      } else if self.isKeyWindow {
        self.resignKey()
      }
    }

    // Show right-center drag guide pill with crisp spring bloom from the right edge handle.
    if target == .dragPill {
      self.contentView?.layer?.removeAllAnimations()
      self.mode = .dragPill
      syncFullscreenVisibility()
      self.effectView?.layer?.cornerRadius = cornerRadiusFor(.dragPill)
      self.hasShadow = true

      // Uniform scale only: non-uniform scaling squashes text and icons.
      let startTx = edgeScaleTransform(size: dragPillSize, sx: 0.9, sy: 0.9, tx: 10)
      self.alphaValue = 0.0
      self.setFrame(targetFrame, display: true, animate: false)
      self.orderFrontRegardless()
      // Tell Flutter only after the resize so its first new-mode frame has the new size.
      self.notifyDrawerState()

      guard let layer = self.contentView?.layer else {
        self.alphaValue = 1.0
        return
      }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.transform = startTx
      CATransaction.commit()

      revealWhenFlutterDrew(.dragPill) { [weak self] in
        guard let self = self else { return }
        let spring = Self.criticallyDampedSpring(from: startTx, mass: 0.75, stiffness: 340)
        layer.transform = CATransform3DIdentity
        layer.add(spring, forKey: "dragPillBloom")

        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0.12
          self.animator().alphaValue = 1.0
        }
      }
      return
    }

    // Expand directly into our own full cross-device drawer at right-center!
    if target == .expanded {
      hiddenForFullscreen = false
      if self.collectionBehavior != [.canJoinAllSpaces, .fullScreenAuxiliary] {
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      }
      isAnimating = animated
      mode = .expanded
      self.effectView?.layer?.cornerRadius = cornerRadiusFor(.expanded)
      self.hasShadow = true

      let presentWindow = {
        if activateFocus {
          NSApp.activate(ignoringOtherApps: true)
          self.makeKeyAndOrderFront(nil)
        } else {
          self.orderFrontRegardless()
        }
      }

      if !animated {
        self.contentView?.layer?.transform = CATransform3DIdentity
        self.alphaValue = 1.0
        self.setFrame(targetFrame, display: true, animate: false)
        presentWindow()
        notifyDrawerState()
        return
      }

      self.alphaValue = 0.0
      self.setFrame(targetFrame, display: true, animate: false)
      presentWindow()
      notifyDrawerState()

      guard let layer = self.contentView?.layer else {
        self.alphaValue = 1.0
        self.isAnimating = false
        return
      }

      // Grow from the edge (or the guide pill) with a uniform scale; scaling the
      // axes differently squashes the drawer's text and cards mid-animation.
      let anchorRatio = relativeAnchorYRatio(for: targetFrame, on: screen)
      let startScale: CGFloat = previous == .dragPill ? 0.94 : 0.9
      let startTx = edgeScaleTransform(
        size: expandedSize, sx: startScale, sy: startScale, tx: 8, anchorYRatio: anchorRatio)

      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.removeAllAnimations()
      layer.transform = startTx
      CATransaction.commit()

      revealWhenFlutterDrew(.expanded) { [weak self] in
        guard let self = self else { return }
        let spring = Self.criticallyDampedSpring(from: startTx, mass: 0.85, stiffness: 310)
        layer.transform = CATransform3DIdentity
        layer.add(spring, forKey: "drawerSpringExpand")

        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0.14
          ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
          self.animator().alphaValue = 1.0
        }

        let unlockDelay = min(max(spring.settlingDuration * 0.65, 0.20), 0.34)
        DispatchQueue.main.asyncAfter(deadline: .now() + unlockDelay) { [weak self] in
          self?.isAnimating = false
        }
      }
      return
    }

    // Collapse back to quiet right-center edge handle.
    if !animated {
      mode = .collapsed
      self.contentView?.layer?.transform = CATransform3DIdentity
      self.effectView?.layer?.cornerRadius = cornerRadiusFor(.collapsed)
      self.hasShadow = false
      self.setFrame(targetFrame, display: true, animate: false)
      self.alphaValue = 1.0
      notifyDrawerState()
      syncFullscreenVisibility()
      return
    }

    isAnimating = true
    guard let layer = self.contentView?.layer else {
      mode = .collapsed
      isAnimating = false
      self.effectView?.layer?.cornerRadius = cornerRadiusFor(.collapsed)
      self.hasShadow = false
      self.setFrame(targetFrame, display: true, animate: false)
      self.alphaValue = 1.0
      notifyDrawerState()
      syncFullscreenVisibility()
      return
    }

    let anchorRatio = relativeAnchorYRatio(for: self.frame, on: screen)
    let endTx = edgeScaleTransform(
      size: self.frame.size,
      sx: 0.92,
      sy: 0.92,
      tx: 12,
      anchorYRatio: anchorRatio
    )
    let shrink = CABasicAnimation(keyPath: "transform")
    shrink.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
    shrink.toValue = NSValue(caTransform3D: endTx)
    shrink.duration = 0.19
    shrink.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)
    layer.transform = endTx
    layer.add(shrink, forKey: "drawerShrinkCollapse")

    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = 0.18
      ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
      self.animator().alphaValue = 0.0
    }, completionHandler: { [weak self] in
      guard let self = self else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.removeAllAnimations()
      layer.transform = CATransform3DIdentity
      CATransaction.commit()

      self.mode = .collapsed
      self.effectView?.layer?.cornerRadius = self.cornerRadiusFor(.collapsed)
      self.hasShadow = false
      self.setFrame(targetFrame, display: true, animate: false)
      self.notifyDrawerState()

      self.revealWhenFlutterDrew(.collapsed) { [weak self] in
        guard let self = self else { return }
        if self.hideInFullscreen && self.isFullscreenAppOnDrawerScreen() {
          self.isAnimating = false
          self.alphaValue = 1.0
          self.syncFullscreenVisibility()
          return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
          ctx.duration = 0.10
          self.animator().alphaValue = 1.0
        }, completionHandler: { [weak self] in
          self?.isAnimating = false
          self?.syncFullscreenVisibility()
        })
      }
    })
  }
}
