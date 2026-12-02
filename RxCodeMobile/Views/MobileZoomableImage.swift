import SwiftUI
import UIKit

struct MobileZoomableImage: UIViewRepresentable {
    let image: UIImage
    let label: String
    var startsFilled = false
    var onTap: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> ZoomScrollView {
        ZoomScrollView(label: label, startsFilled: startsFilled)
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        view.update(image: image, onTap: onTap)
    }

    final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
        private let imageView = UIImageView()
        private var viewportSize = CGSize.zero
        private var fittedSize = CGSize.zero
        private var onTap: ((CGPoint) -> Void)?

        private let startsFilled: Bool

        init(label: String, startsFilled: Bool) {
            self.startsFilled = startsFilled
            super.init(frame: .zero)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 4
            contentInsetAdjustmentBehavior = .never
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false

            imageView.isAccessibilityElement = true
            imageView.accessibilityTraits = .image
            imageView.accessibilityLabel = label
            addSubview(imageView)
            if startsFilled {
                let doubleTap = UITapGestureRecognizer(target: self, action: #selector(togglePhotoZoom(_:)))
                doubleTap.numberOfTapsRequired = 2
                addGestureRecognizer(doubleTap)
            } else {
                addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
            }
            pinchGestureRecognizer?.addTarget(self, action: #selector(pinched(_:)))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(image: UIImage, onTap: ((CGPoint) -> Void)?) {
            let sizeChanged = imageView.image?.size != image.size
            imageView.image = image
            self.onTap = onTap
            if sizeChanged { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let image = imageView.image, bounds.width > 0, bounds.height > 0,
                  image.size.width > 0, image.size.height > 0 else { return }

            let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
            let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
            guard bounds.size != viewportSize || size != fittedSize else { return }

            // Keep the same part of the screen in view when rotating or showing the keyboard.
            let fillScale = max(bounds.width / size.width, bounds.height / size.height)
            let previousZoom = startsFilled && viewportSize == .zero ? fillScale : zoomScale
            maximumZoomScale = startsFilled ? max(4, fillScale * 4) : 4
            let focus = CGPoint(
                x: contentSize.width > 0 ? (contentOffset.x + viewportSize.width / 2) / contentSize.width : 0.5,
                y: contentSize.height > 0 ? (contentOffset.y + viewportSize.height / 2) / contentSize.height : 0.5
            )
            viewportSize = bounds.size
            fittedSize = size
            setZoomScale(minimumZoomScale, animated: false)
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            setZoomScale(previousZoom, animated: false)
            centerImage()

            contentOffset = CGPoint(
                x: min(max(focus.x * contentSize.width - bounds.width / 2, -contentInset.left),
                       contentSize.width - bounds.width + contentInset.right),
                y: min(max(focus.y * contentSize.height - bounds.height / 2, -contentInset.top),
                       contentSize.height - bounds.height + contentInset.bottom)
            )
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerImage()
        }

        private func centerImage() {
            let horizontal = max(0, (bounds.width - contentSize.width) / 2)
            let vertical = max(0, (bounds.height - contentSize.height) / 2)
            let insets = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
            if contentInset != insets { contentInset = insets }
        }

        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .ended { MobileHaptics.buttonTap() }
        }

        @objc private func togglePhotoZoom(_ gesture: UITapGestureRecognizer) {
            guard fittedSize.width > 0, fittedSize.height > 0 else { return }
            let fillScale = max(bounds.width / fittedSize.width, bounds.height / fittedSize.height)
            let point = gesture.location(in: imageView)
            guard imageView.bounds.contains(point) else { return }
            MobileHaptics.buttonTap()
            let animated = !UIAccessibility.isReduceMotionEnabled
            if zoomScale > fillScale * 1.01 {
                setZoomScale(fillScale, animated: animated)
            } else {
                let scale = min(fillScale * 2, maximumZoomScale)
                let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height), animated: animated)
            }
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let onTap else { return }
            let point = gesture.location(in: imageView)
            let bounds = imageView.bounds
            guard bounds.contains(point) else { return }
            onTap(CGPoint(x: point.x / bounds.width, y: point.y / bounds.height))
        }
    }
}
