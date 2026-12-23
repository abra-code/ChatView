// Sources/ChatView/ChatGeometry.swift
//
// The two geometry types the model and the scroll-pin logic use, so those files do not import CoreGraphics:
// CoreGraphics' own types on Apple platforms, plain Doubles where there is no CoreGraphics (Linux, Windows).
// Distinct names, so they never compete with a CGSize or CGFloat another module declares there.

#if canImport(CoreGraphics)
import CoreGraphics

/// A width and height: CGSize on Apple platforms.
public typealias ChatSize = CGSize
/// A length in points: CGFloat on Apple platforms, Double elsewhere.
typealias ChatLength = CGFloat
#else
/// A width and height (CGSize on Apple platforms).
public struct ChatSize: Sendable, Hashable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}
/// A length in points (CGFloat on Apple platforms).
typealias ChatLength = Double
#endif
