import ClearpathBrowser
import SwiftUI

/// The large shield that leads the panel and setup: Clearpath's winding path when protection is on,
/// "!" when it isn't, and "?" while checking. Beside it the headline always says the same in words.
struct ShieldMark: View {
    enum Mark: Equatable {
        case on, attention, checking

        init(_ report: ProtectionReport) {
            self = report.isOn ? .on : report.isChecking ? .checking : .attention
        }
    }

    let mark: Mark
    var height: CGFloat = 50
    /// Whether the user can see it. Protection usually comes on while the panel is closed, so the path
    /// draws itself the next time the panel opens.
    var visible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Protection came on and the path hasn't drawn itself since.
    @State private var due = false
    /// Counts the drawings; each change starts one.
    @State private var drawings = 0

    var body: some View {
        ZStack {
            ShieldShape().fill(fill)
            switch mark {
            case .on:
                // At rest the path is whole, so it is never missing when nothing animates.
                KeyframeAnimator(initialValue: CGFloat(1), trigger: drawings) { drawn in
                    WindingPath().trim(from: 0, to: drawn)
                        .stroke(.white, style: StrokeStyle(lineWidth: height * 0.085, lineCap: .round))
                } keyframes: { _ in
                    MoveKeyframe(0)
                    LinearKeyframe(1, duration: 0.9, timingCurve: .easeOut)
                }
            case .attention:
                Text("!").font(.system(size: height * 0.5, weight: .bold, design: .rounded)).foregroundStyle(.white)
            case .checking:
                Text("?").font(.system(size: height * 0.44, weight: .bold, design: .rounded)).foregroundStyle(.white)
            }
        }
        .frame(width: height * 0.86, height: height)
        .accessibilityHidden(true)
        .onAppear { protectionCameOn() }
        .onChange(of: mark) { protectionCameOn() }
        .onChange(of: visible) { drawIfDue() }
    }

    private func protectionCameOn() {
        due = mark == .on
        drawIfDue()
    }

    private func drawIfDue() {
        guard due, visible else { return }
        due = false
        if !reduceMotion { drawings += 1 }
    }

    private var fill: LinearGradient {
        let colors: [Color]
        switch mark {
        case .on: colors = [Color(red: 0.29, green: 0.61, blue: 0.97), Color(red: 0.08, green: 0.34, blue: 0.72)]
        case .attention: colors = [Color(red: 0.94, green: 0.64, blue: 0.29), Color(red: 0.72, green: 0.38, blue: 0.05)]
        case .checking: colors = [Color(white: 0.62), Color(white: 0.42)]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
}

/// Both shapes are drawn in the app icon's proportions, in a 43 by 50 box.
private struct ShieldShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 21.5, y: 0))
        path.addLine(to: CGPoint(x: 43, y: 7.5))
        path.addLine(to: CGPoint(x: 43, y: 24))
        path.addCurve(to: CGPoint(x: 21.5, y: 50), control1: CGPoint(x: 43, y: 37), control2: CGPoint(x: 33.5, y: 45.5))
        path.addCurve(to: CGPoint(x: 0, y: 24), control1: CGPoint(x: 9.5, y: 45.5), control2: CGPoint(x: 0, y: 37))
        path.addLine(to: CGPoint(x: 0, y: 7.5))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width / 43, y: rect.height / 50))
    }
}

private struct WindingPath: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 26, y: 9))
        path.addCurve(to: CGPoint(x: 24, y: 26), control1: CGPoint(x: 11, y: 16), control2: CGPoint(x: 34.5, y: 19.5))
        path.addCurve(to: CGPoint(x: 17, y: 41), control1: CGPoint(x: 17, y: 31), control2: CGPoint(x: 15, y: 34))
        return path.applying(CGAffineTransform(scaleX: rect.width / 43, y: rect.height / 50))
    }
}
