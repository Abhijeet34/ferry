import FerryKit
import SwiftUI
import UIKit

/// Harbour v22's colours, each a light and a dark value; contrast figures are in the design page.
enum Palette {
    static let ground = dynamic(0xF3F6F9, 0x080F17)
    static let raised = dynamic(0xFFFFFF, 0x121A23)
    static let ink = dynamic(0x111F2E, 0xF0F4F7)
    static let slate = dynamic(0x596571, 0xA2ACB6)
    static let mist = dynamic(0x747E89, 0x7E8893)
    static let rule = dynamic(0xDBE0E5, 0x222B35)
    /// Orange is for the progress line and the mark's arrow only, never text.
    static let signal = dynamic(0xEC5100, 0xFF7C37)
    static let fault = dynamic(0xC2272D, 0xF97770)
    static let ok = dynamic(0x14874E, 0x63D18F)
    static let tint = dynamic(0x111F2E, 0xA2C2E0)
    /// Text on a tint fill: 16.7:1 light, 9.9:1 dark. White on the dark tint was 1.8:1.
    static let onTint = dynamic(0xFFFFFF, 0x0B1620)

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: dark) : UIColor(rgb: light) })
    }
}

private extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

extension Font {
    /// A Dynamic Type style in SF Pro with the high-legibility set (ss06): serifed I, tailed l
    /// and slashed zero, since I and l are otherwise one shape in file names.
    static func legible(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular) -> Font {
        let base = UIFont.preferredFont(forTextStyle: style)
        let sized = UIFont.systemFont(ofSize: base.pointSize, weight: weight)
        let descriptor = sized.fontDescriptor.addingAttributes([
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kStylisticAlternativesType,
                UIFontDescriptor.FeatureKey.selector: kStylisticAltSixOnSelector,
            ]],
        ])
        return Font(UIFont(descriptor: descriptor, size: base.pointSize))
    }
}

/// Byte, speed and time text, one place for every screen.
enum Format {
    static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }

    /// One decimal under 100 MB/s, whole numbers above; the value itself is never rounded away.
    static func speed(_ bytesPerSecond: Double) -> String {
        let mb = bytesPerSecond / 1_000_000
        if mb >= 100 { return "\(Int(mb.rounded())) MB/s" }
        if mb >= 1 { return String(format: "%.1f MB/s", mb) }
        return "\(Int((bytesPerSecond / 1_000).rounded())) KB/s"
    }

    /// Follows the phone's 12- or 24-hour setting.
    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// How long something took, never rounded up past what happened.
    static func duration(_ seconds: Double) -> String {
        if seconds < 1 { return "under a second" }
        if seconds < 60 { return "\(Int(seconds.rounded())) s" }
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
    }

    static func minutes(_ minutes: Int) -> String {
        minutes >= 60 ? "about \(minutes / 60) h \(minutes % 60) min" : "about \(minutes) min"
    }
}

/// The progress line: a hairline track, the crossed water in orange, and a small ferry at its
/// head. It glides between two real readings and is never drawn ahead of the last one.
struct FerryLine: View {
    var fraction: Double
    var color: Color = Palette.signal
    var height: CGFloat = 2

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let head = width * min(max(fraction, 0), 1)
            ZStack(alignment: .leading) {
                Rectangle().fill(Palette.rule).frame(height: 1)
                Rectangle().fill(color).frame(width: head, height: height)
                Hull().fill(color).frame(width: 12, height: 6).offset(x: max(0, head - 10), y: -2)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 10)
        .animation(.linear(duration: 1), value: fraction)
        .accessibilityHidden(true)
    }
}

/// The hull from Ferry's mark: a flat deck and a sloping keel.
struct Hull: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.18, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.18, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// The one large figure, used only where progress is the screen's job.
struct Figure: View {
    var value: String
    var unit: String
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 96

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(value)
                .font(.system(size: min(size, 192), weight: .semibold))
                .tracking(-0.02 * min(size, 192))
                .monospacedDigit()
                .contentTransition(.identity)
            Text(unit)
                .font(.system(size: min(size, 192) * 0.36, weight: .medium))
                .foregroundStyle(Palette.slate)
        }
        .foregroundStyle(Palette.ink)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .accessibilityElement(children: .combine)
    }
}

/// A fault without a box: a red headline with its glyph, plain words, and the way out as a link.
struct FaultText: View {
    var headline: String
    var detail: String
    var action: (title: String, run: () -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(headline, systemImage: "exclamationmark.triangle")
                .font(.legible(.headline, weight: .semibold))
                .foregroundStyle(Palette.fault)
            Text(detail)
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
            if let action {
                Button(action.title, action: action.run)
                    .font(.legible(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.tint)
                    .frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension DownloadRecord {
    /// The name to show: the saved name, else the link's last path part, else its site.
    var displayName: String {
        if let fileName { return fileName }
        if let last = URL(string: url)?.lastPathComponent, last != "/", !last.isEmpty {
            return last.removingPercentEncoding ?? last
        }
        return host ?? url
    }
}

/// Glyph and words close together, as one line of row metadata.
struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// The one filled button: ink capsule, words in the colour made for it, plain when disabled.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PrimaryLabel(configuration: configuration)
    }

    private struct PrimaryLabel: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(.legible(.body, weight: .semibold))
                .foregroundStyle(enabled ? Palette.onTint : Palette.slate)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(minHeight: 50)
                .background(Capsule().fill(enabled ? Palette.tint : Palette.rule))
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.8 : 1)
        }
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension View {
    /// The ground fading in behind a bottom bar, so scrolled content never shows through its words.
    func bottomBarBacking() -> some View {
        padding(.top, 14)
            .background {
                LinearGradient(stops: [.init(color: Palette.ground.opacity(0), location: 0), .init(color: Palette.ground, location: 0.35)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
    }
}
