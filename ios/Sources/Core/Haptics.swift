import UIKit

@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static let notification = UINotificationFeedbackGenerator()

    static func tick() { light.impactOccurred() }

    static func detent() {
        rigid.impactOccurred(intensity: 0.65)
        rigid.prepare()
    }

    static func confirm() { notification.notificationOccurred(.success) }
    static func boundary() { heavy.impactOccurred() }
    static func warn() { notification.notificationOccurred(.warning) }
}
