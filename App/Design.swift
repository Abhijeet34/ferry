import FerryKit
import QuickLook
import SwiftUI
import UIKit

/// Harbour v22's colours, each a light and a dark value; contrast figures are in the design page.
/// The secondary colours also carry an Increase Contrast pair: text at 7:1 or more on the
/// ground, raised and selected fills, where the regular pair aims at 4.5:1.
enum Palette {
    static let ground = dynamic(0xF3F6F9, 0x080F17)
    static let raised = dynamic(0xFFFFFF, 0x121A23)
    static let ink = dynamic(0x111F2E, 0xF0F4F7)
    static let slate = dynamic(0x596571, 0xA2ACB6, high: (0x3E4955, 0xC9D0D7))
    static let mist = dynamic(0x747E89, 0x7E8893, high: (0x4A5560, 0xB4BCC5))
    static let rule = dynamic(0xDBE0E5, 0x222B35, high: (0x8F99A4, 0x5E6976))
    /// Orange is for the progress line and the mark's arrow only, never text. Light is 3.2:1 on
    /// the selected fill, where #EC5100 was 2.9, under the 3:1 a graphic needs.
    static let signal = dynamic(0xE04B00, 0xFF7C37, high: (0xB33D00, 0xFF9A63))
    static let fault = dynamic(0xC2272D, 0xF97770, high: (0x99161B, 0xFFA19C))
    /// Green is text ("Arrived", "Link works"): light is 4.9:1 on a selected row and 5.6 on the
    /// ground, where #117A45 fell to 4.3 on the selected fill (measured 2026-11-19).
    static let ok = dynamic(0x0E713E, 0x63D18F, high: (0x0B6A3B, 0x86E0AA))
    static let tint = dynamic(0x111F2E, 0xA2C2E0)
    /// The lit key, Harbour's --pri-b: navy in light, the light key in dark, where the blue tint
    /// read as a link rather than the one main action.
    static let key = dynamic(0x111F2E, 0xE9EEF2)
    static let onKey = dynamic(0xFFFFFF, 0x08111A)
    /// The tonal key behind a second action such as Remove, Harbour's --fill. Dark is 1.31:1 on
    /// a sheet's raised surface and 1.43 on the ground: #18202A was 1.07 there, so a sheet's
    /// second key had no visible shape (2026-11-19). Red words on it stay 5.1:1.
    static let fill = dynamic(0xE5EAEF, 0x24303D, high: (0xCDD4DB, 0x2E3A48))
    /// A selected row's fill. Ink reads 13.3:1 (light) and 11.3:1 (dark) on it, slate 4.8 and
    /// 5.4, fault 4.6 and 4.7; the ink tint as a fill hid the row's own name.
    static let selected = dynamic(0xDCE7F2, 0x22354A)

    private static func dynamic(_ light: UInt32, _ dark: UInt32, high: (light: UInt32, dark: UInt32)? = nil) -> Color {
        Color(UIColor { traits in
            let pair = traits.accessibilityContrast == .high ? high ?? (light: light, dark: dark) : (light: light, dark: dark)
            return UIColor(rgb: traits.userInterfaceStyle == .dark ? pair.dark : pair.light)
        })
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
    /// Built once per style, weight and text size: rows call this for every text as they scroll
    /// in, and building a CoreText font each time cost frames on the iPhone 13.
    @MainActor
    static func legible(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular) -> Font {
        // The point size already follows the text size setting, and reading it needs no
        // UIApplication, which the Share extension may not touch.
        let size = UIFont.preferredFont(forTextStyle: style).pointSize
        let key = LegibleKey(style: style, weight: weight, size: size)
        if let font = legibleFonts[key] { return font }
        let font = Font(Legibility.font(UIFont.systemFont(ofSize: size, weight: weight)) as UIFont)
        legibleFonts[key] = font
        return font
    }

    @MainActor private static var legibleFonts: [LegibleKey: Font] = [:]
}

private struct LegibleKey: Hashable {
    var style: UIFont.TextStyle
    var weight: UIFont.Weight
    var size: CGFloat
}

/// Byte, speed and time text, one place for every screen.
enum Format {
    /// Harbour's sizes: three significant figures, trailing zeros dropped ("483 MB", "1.05 GB",
    /// "6.2 GB", "57.4 GB"), decimal units as Files counts them. The system style mixed "570.4 MB"
    /// with "368.96 GB" on one screen.
    static func bytes(_ count: Int64) -> String {
        guard count >= 1000 else { return count == 1 ? "1 byte" : "\(count) bytes" }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(count) / 1000
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        var places = value < 10 ? 2 : value < 100 ? 1 : 0
        // 999.7 MB would round up to "1,000 MB"; say "1 GB".
        if (value * pow(10, Double(places))).rounded() / pow(10, Double(places)) >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
            places = 2
        }
        return value.formatted(.number.precision(.fractionLength(0...places))) + " " + units[unit]
    }

    /// Up to one decimal under 100 MB/s, whole numbers above, and no trailing zero, as sizes.
    static func speed(_ bytesPerSecond: Double) -> String {
        let mb = bytesPerSecond / 1_000_000
        if mb >= 100 { return "\(Int(mb.rounded())) MB/s" }
        if mb >= 1 { return mb.formatted(.number.precision(.fractionLength(0...1))) + " MB/s" }
        return "\(Int((bytesPerSecond / 1_000).rounded())) KB/s"
    }

    /// A live rate: always one decimal under 100 MB/s, so a tick from 18.7 to 19.0 keeps its
    /// width and the words after it stay put (PLAN.md goal 4); `speed` is for fixed values.
    static func rate(_ bytesPerSecond: Double) -> String {
        let mb = bytesPerSecond / 1_000_000
        if mb >= 100 { return "\(Int(mb.rounded())) MB/s" }
        if mb >= 1 { return mb.formatted(.number.precision(.fractionLength(1))) + " MB/s" }
        return "\(Int((bytesPerSecond / 1_000).rounded())) KB/s"
    }

    /// Follows the phone's 12- or 24-hour setting.
    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// "today 08:41", "yesterday 21:05", else the date and time: a moment, not an age that ticks.
    static func day(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "today \(clock(date))" }
        if calendar.isDateInYesterday(date) { return "yesterday \(clock(date))" }
        return date.formatted(date: .abbreviated, time: .shortened)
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

    static func peers(_ count: Int) -> String {
        count == 1 ? "1 peer" : "\(count) peers"
    }
}

/// The progress line, as Harbour v22 draws it: a hairline of water ahead, the crossed water
/// behind, and at its head the ferry from the icon, hull and arrow. Under way it rocks, faster as
/// the speed rises, and casts off wake ripples at a ship's 19.47 degree wake angle; above about
/// 10 MB/s they join into a trail. Stalled or paused it is grey and still. Reduce Motion keeps
/// it level with no wake. Between two real readings it glides for a second, never ahead of the
/// last one.
struct FerryLine: View {
    var fraction: Double
    /// Bytes a second; nil or a trickle means stalled or paused.
    var speed: Double? = nil
    /// A fixed colour for work that is not the network, such as the green checksum check.
    var color: Color? = nil
    var height: CGFloat = 16

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var voyage = Voyage()

    private var moving: Bool { (speed ?? 0) > 50_000 }

    var body: some View {
        let target = min(max(fraction, 0), 1)
        let ink = color ?? (moving ? Palette.signal : Palette.mist)
        // Only a moving ferry or a glide needs frames; a still one is drawn once.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !moving && !voyage.gliding(to: target))) { timeline in
            Canvas { context, size in
                voyage.draw(in: &context, size: size, target: target, now: timeline.date.timeIntervalSinceReferenceDate,
                            rate: moving ? (speed ?? 0) / 1_000_000 : 0, animate: moving && !reduceMotion,
                            ink: ink, water: Palette.rule)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// What a FerryLine remembers between frames: where the glide started and the live wake.
@MainActor
final class Voyage {
    private var from: Double?
    private var to = 0.0
    private var changedAt = 0.0
    private var lastFrame: Double?
    private var phase = 0.0
    private var ripples: [Double] = []
    private static let rippleLife = 1.4
    private static let sine = 1.0 / 3
    private static let cosine = 8.0.squareRoot() / 3

    func gliding(to target: Double) -> Bool {
        target != to || Date().timeIntervalSinceReferenceDate - changedAt < 1
    }

    func draw(in context: inout GraphicsContext, size: CGSize, target: Double, now: Double, rate: Double, animate: Bool, ink: Color, water: Color) {
        // Glide linearly from where the ferry is to the new reading over one second.
        if from == nil {
            from = target
            to = target
            changedAt = now - 1
        }
        if target != to {
            from = position(at: now)
            to = target
            changedAt = now
        }
        let p = position(at: now)
        let dt = min(0.1, max(0, now - (lastFrame ?? now)))
        lastFrame = now

        let s = size.height / 16, cy = size.height * 0.62
        let bow = 14 * s + p * (size.width - 16 * s), stern = bow - 14 * s

        var ahead = Path()
        ahead.move(to: CGPoint(x: bow + 2 * s, y: cy))
        ahead.addLine(to: CGPoint(x: size.width - s, y: cy))
        context.stroke(ahead, with: .color(water), style: StrokeStyle(lineWidth: s, lineCap: .round))
        var crossed = Path()
        crossed.move(to: CGPoint(x: s, y: cy))
        crossed.addLine(to: CGPoint(x: max(s, stern + 2 * s), y: cy))
        context.stroke(crossed, with: .color(ink), style: StrokeStyle(lineWidth: 2 * s, lineCap: .round))

        // Ripples leave the stern at a cadence that rises with speed, and fade as they spread.
        if animate {
            let cadence = rate <= 0.05 ? 0 : min(7, 0.9 * pow(rate, 0.6))
            phase += cadence * dt
            while phase >= 1 {
                ripples.append(now - (phase - 1) / max(cadence, 0.01))
                phase -= 1
            }
            ripples.removeAll { now - $0 >= Self.rippleLife }
        } else {
            ripples.removeAll()
            phase = 0
        }
        for born in ripples {
            let age = (now - born) / Self.rippleLife
            let x = stern - s - age * 30 * s, length = (1.5 + 6 * age) * s
            guard x >= s else { continue }
            var ripple = Path()
            ripple.move(to: CGPoint(x: x - length * Self.cosine, y: cy - length * Self.sine))
            ripple.addLine(to: CGPoint(x: x, y: cy))
            ripple.addLine(to: CGPoint(x: x - length * Self.cosine, y: cy + length * Self.sine))
            context.stroke(ripple, with: .color(ink.opacity(pow(1 - age, 1.5) * 0.85)),
                           style: StrokeStyle(lineWidth: s, lineCap: .round, lineJoin: .round))
        }

        let rock = 0.5 + 0.06 * rate
        let bob = animate ? sin(now * 2 * .pi * rock) * 0.5 * s : 0
        let tilt = animate ? sin(now * 2 * .pi * rock + 1) * 0.035 : 0
        var ferry = context
        ferry.translateBy(x: bow, y: cy + bob)
        ferry.rotate(by: .radians(tilt))
        ferry.fill(Self.ferry(scale: s), with: .color(ink))
    }

    private func position(at now: Double) -> Double {
        let start = from ?? to
        return start + (to - start) * min(1, max(0, now - changedAt))
    }

    /// The icon's hull and the arrow above its deck, from Harbour v22's drawing, bow at the origin.
    private static func ferry(scale s: CGFloat) -> Path {
        let k = 14 * s / 616
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (x - 820) * k, y: (y - 680) * k) }
        var path = Path()
        path.move(to: pt(204, 600))
        path.addLine(to: pt(820, 600))
        path.addLine(to: pt(726, 772))
        path.addQuadCurve(to: pt(686, 796), control: pt(712, 796))
        path.addLine(to: pt(338, 796))
        path.addQuadCurve(to: pt(298, 772), control: pt(312, 796))
        path.closeSubpath()
        path.move(to: pt(468, 560))
        path.addLine(to: pt(556, 560))
        path.addLine(to: pt(512, 590))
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

/// A fault without a box: a red headline with its glyph, plain words, and the way out as a key.
struct FaultText: View {
    var headline: String
    var detail: String
    var action: (title: String, run: () -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(headline, systemImage: "exclamationmark.triangle")
                .labelStyle(TightLabel())
                .font(.legible(.headline, weight: .semibold))
                .foregroundStyle(Palette.fault)
            Text(detail)
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
            if let action {
                // A tonal key, so the way out reads as a control; bold ink text did not.
                Button(action: action.run) {
                    Label(action.title, systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.tonal)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension DownloadRecord {
    /// The name to show: the saved name, else the link's last path part, else its site.
    var displayName: String {
        if let fileName { return fileName }
        // A magnet has no path; its dn names it until the engine learns the torrent's own name.
        if kind == .torrent {
            let name = URLComponents(string: url)?.queryItems?.first { $0.name == "dn" }?.value
            return name.flatMap { $0.isEmpty ? nil : $0 } ?? "Magnet link"
        }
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

/// Harbour's two keys for bottom bars: the lit key for the main action, and the tonal key for a
/// second one, its words coloured by consequence (red for Remove). Both are 52 points high and
/// press to 0.97 over 120 ms.
struct KeyButtonStyle: ButtonStyle {
    var lit: Bool

    func makeBody(configuration: Configuration) -> some View {
        KeyLabel(configuration: configuration, lit: lit)
    }

    private struct KeyLabel: View {
        let configuration: Configuration
        let lit: Bool
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let destructive = configuration.role == .destructive
            configuration.label
                .font(.legible(.body, weight: lit ? .semibold : .medium))
                .foregroundStyle(!enabled ? Palette.slate : lit ? Palette.onKey : destructive ? Palette.fault : Palette.ink)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 52)
                .background(Capsule().fill(!enabled ? Palette.rule : lit ? Palette.key : Palette.fill))
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .motion(Motion.press, value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == KeyButtonStyle {
    static var primary: KeyButtonStyle { KeyButtonStyle(lit: true) }
    static var tonal: KeyButtonStyle { KeyButtonStyle(lit: false) }
}

extension Text {
    /// A list section's heading, one style on every screen: the system's grey was fainter than
    /// the Queue's slate headings and under 4.5:1 (design review, 2026-11-19).
    @MainActor func sectionHeading() -> some View {
        textCase(nil).font(.legible(.subheadline, weight: .semibold)).foregroundStyle(Palette.slate)
    }
}

extension View {
    /// The ground fading in behind a bottom bar, so scrolled content never shows through its words.
    func bottomBarBacking() -> some View {
        padding(.top, 14)
            .background {
                // The fade ends within the top padding, so a row under the bar is gone before
                // it reaches the key; a longer fade drew the row's edge against the key.
                LinearGradient(stops: [.init(color: Palette.ground.opacity(0), location: 0), .init(color: Palette.ground, location: 0.18)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
    }
}

/// Harbour's lockup: the icon's arrow, hull and wave with the word built on the mark's own
/// baseline, from the design's 2060 by 800 drawing. Only the arrow is signal orange.
struct Lockup: View {
    var body: some View {
        Canvas { context, size in
            // From the word's ascender (y 230) to the reflection's tip (910), in the icon's space.
            let k = size.height / 680
            context.translateBy(x: -172 * k, y: -230 * k)
            context.scaleBy(x: k, y: k)
            FerryMark().draw(in: context)
            let word = context.resolve(Text("ferry").font(.system(size: 575, weight: .bold, design: .rounded)).tracking(-14).foregroundStyle(Palette.ink))
            let baseline = word.firstBaseline(in: CGSize(width: 2000, height: 800))
            // The word sits on the ship's waterline.
            context.draw(word, at: CGPoint(x: 940, y: 662 - baseline), anchor: .topLeading)
        }
        .aspectRatio(2038.0 / 680, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("Ferry")
        .accessibilityAddTraits(.isImage)
    }
}

/// The app icon's mark in its 1024-point drawing space: a ferry crossing the sun, whose
/// reflection narrows to a point beneath it, a down arrow made of light. Without the icon's
/// sky and water the ship is ink, so it reads on either ground.
struct FerryMark {
    /// The drawn area: x 172 to 852, y 328 (top of the sun) to 908 (tip of the reflection).
    static let bounds = CGRect(x: 172, y: 328, width: 680, height: 580)

    func draw(in context: GraphicsContext) {
        var sky = context
        // The sun ends at the deck, which is exactly as wide there; ending it at the waterline
        // left slivers beside the hull (owner, 2026-11-19).
        sky.clip(to: Path(CGRect(x: 0, y: 0, width: 1024, height: 584)))
        sky.fill(Path(ellipseIn: CGRect(x: 240, y: 328, width: 544, height: 544)), with: .color(Palette.signal))
        for (bar, opacity) in reflection {
            context.fill(bar, with: .color(Palette.signal.opacity(opacity)))
        }
        context.fill(ship, with: .color(Palette.ink))
        for window in windows {
            context.fill(Path(roundedRect: window, cornerRadius: 9), with: .color(Palette.signal))
        }
    }

    private let ship: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 248, y: 584))
        path.addLine(to: CGPoint(x: 792, y: 584))
        path.addLine(to: CGPoint(x: 752, y: 646))
        path.addQuadCurve(to: CGPoint(x: 724, y: 662), control: CGPoint(x: 742, y: 662))
        path.addLine(to: CGPoint(x: 312, y: 662))
        path.addQuadCurve(to: CGPoint(x: 284, y: 646), control: CGPoint(x: 294, y: 662))
        path.closeSubpath()
        path.addRoundedRect(in: CGRect(x: 326, y: 506, width: 388, height: 92), cornerSize: CGSize(width: 24, height: 24))
        path.addRoundedRect(in: CGRect(x: 398, y: 442, width: 230, height: 78), cornerSize: CGSize(width: 22, height: 22))
        path.addRoundedRect(in: CGRect(x: 566, y: 378, width: 52, height: 80), cornerSize: CGSize(width: 14, height: 14))
        // On the sun's centre line, x 512; the hull was drawn 8 to the right of it.
        return path.applying(CGAffineTransform(translationX: -8, y: 0))
    }()

    /// Six equal windows spaced evenly across the cabin.
    private let windows = (0..<6).map { CGRect(x: 350 + 57 * Double($0), y: 538, width: 40, height: 30) }

    /// Each band narrower and fainter, ending in the point.
    private let reflection: [(Path, Double)] = {
        var tip = Path()
        tip.move(to: CGPoint(x: 452, y: 828))
        tip.addLine(to: CGPoint(x: 572, y: 828))
        tip.addQuadCurve(to: CGPoint(x: 576, y: 840), control: CGPoint(x: 584, y: 828))
        tip.addLine(to: CGPoint(x: 520, y: 900))
        tip.addQuadCurve(to: CGPoint(x: 504, y: 900), control: CGPoint(x: 512, y: 908))
        tip.addLine(to: CGPoint(x: 448, y: 840))
        tip.addQuadCurve(to: CGPoint(x: 452, y: 828), control: CGPoint(x: 440, y: 828))
        return [
            (Path(roundedRect: CGRect(x: 172, y: 672, width: 680, height: 30), cornerRadius: 15), 1),
            (Path(roundedRect: CGRect(x: 292, y: 726, width: 440, height: 28), cornerRadius: 14), 0.8),
            (Path(roundedRect: CGRect(x: 384, y: 778, width: 256, height: 26), cornerRadius: 13), 0.62),
            (tip, 0.46),
        ]
    }()
}

/// The icon's mark on its own, without the tile: the first-run picture.
struct Mark: View {
    var body: some View {
        Canvas { context, size in
            let bounds = FerryMark.bounds
            let k = size.height / bounds.height
            context.translateBy(x: -bounds.minX * k, y: -bounds.minY * k)
            context.scaleBy(x: k, y: k)
            FerryMark().draw(in: context)
        }
        .aspectRatio(FerryMark.bounds.width / FerryMark.bounds.height, contentMode: .fit)
    }
}

/// Ferry's folder, browsed in the system's Files sheet inside Ferry. A `shareddocuments://` link
/// went to whichever app claimed it, and on the owner's iPhone that was VLC (2026-11-19); this
/// never leaves Ferry. A file picked here opens in Quick Look.
struct FolderBrowser: UIViewControllerRepresentable {
    var folder: URL = .documentsDirectory
    let open: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.directoryURL = folder
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(open: open) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let open: (URL) -> Void
        init(open: @escaping (URL) -> Void) { self.open = open }

        func documentPicker(_ picker: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            // Held while Ferry runs: Quick Look reads the file after this returns, and a file in
            // a folder outside Ferry is readable only with its access started.
            if let first = urls.first {
                _ = first.startAccessingSecurityScopedResource()
                open(first)
            }
        }
    }
}

extension View {
    /// Shows `folder`, Ferry's own by default, while `isPresented`, and previews the file picked there.
    func ferryFolder(_ folder: URL = .documentsDirectory, isPresented: Binding<Bool>) -> some View {
        modifier(FerryFolderSheet(folder: folder, isPresented: isPresented))
    }
}

private struct FerryFolderSheet: ViewModifier {
    let folder: URL
    @Binding var isPresented: Bool
    @State private var preview: URL?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented) {
                FolderBrowser(folder: folder) { picked in
                    isPresented = false
                    preview = picked
                }
                .ignoresSafeArea()
            }
            .quickLookPreview($preview)
    }
}

/// Ferry's motion. Only state changes move; live numbers swap in place (PLAN goal 4), and
/// Reduce Motion turns every one of these off.
enum Motion {
    /// A key under the finger.
    static let press = Animation.easeOut(duration: 0.12)
    /// Something the owner or a download changed: a row moving section, a sheet part opening.
    static let state = Animation.snappy(duration: 0.3)
}

extension View {
    /// `animation(_:value:)` that stands still under Reduce Motion.
    func motion<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }
}

private struct MotionModifier<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

/// Harbour's fact row (`.kv`): the label in slate, the value in ink at medium weight, both at
/// 15 points on one line, the value cut in the middle so a link keeps its host and its name.
struct FactStyle: LabeledContentStyle {
    @Environment(\.dynamicTypeSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        // At accessibility sizes the value moves under the label rather than shrinking to dots.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            configuration.label
                .foregroundStyle(Palette.slate)
                .layoutPriority(1)
            if !size.isAccessibilitySize { Spacer(minLength: 0) }
            configuration.content
                .font(.legible(.subheadline, weight: .medium))
                .foregroundStyle(Palette.ink)
                .lineLimit(size.isAccessibilitySize ? 3 : 1)
                .truncationMode(.middle)
                .multilineTextAlignment(size.isAccessibilitySize ? .leading : .trailing)
        }
        .font(.legible(.subheadline))
        .monospacedDigit()
        .frame(minHeight: 28)
        // Harbour's fact rows are 44 pt; the list's default insets made them 58.
        .listRowInsets(.vertical, 8)
    }
}

extension LabeledContentStyle where Self == FactStyle {
    static var fact: FactStyle { FactStyle() }
}

extension View {
    /// Harbour's card surface for a section's rows. Unset, a grouped list's rows take the system
    /// grey, which in dark is not Ferry's navy (#121A23 in the design, about #1C1C1E unset).
    func card() -> some View {
        listRowBackground(Palette.raised)
    }

    /// A list of facts: the fact style, whose 8-point insets make Harbour's 44-point rows only
    /// with the list's minimum row height set to match.
    func factList() -> some View {
        labeledContentStyle(.fact).environment(\.defaultMinListRowHeight, 44)
    }
}

/// Harbour's round glass key: one symbol in a 52-point circle, beside a lit key or in the
/// selection bar. The caller names it for VoiceOver.
struct RoundKey: View {
    let systemImage: String
    var color: Color = Palette.ink
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(enabled ? color : Palette.slate)
            .frame(width: 52, height: 52)
    }
}

extension View {
    /// The glass drawn at the key's own 52 points: `.buttonStyle(.glass)` padded it to about 65,
    /// taller than the lit key beside it.
    func roundKeyStyle() -> some View {
        buttonStyle(.plain).glassEffect(.regular.interactive(), in: Circle())
    }
}

/// One choice in a `confirmSheet`.
struct ConfirmChoice: Identifiable {
    let title: String
    var role: ButtonRole?
    let run: () -> Void
    var id: String { title }
}

extension View {
    /// Harbour's confirmation (frame 47): a sheet from the bottom edge, sized to its words, with
    /// the choices as full-width keys within thumb reach. A confirmationDialog on the root has no
    /// source to point at, so iOS 26 drew it as a popover at the top of the screen (owner,
    /// 2026-11-19). Swiping down or tapping outside cancels.
    func confirmSheet(_ title: String, isPresented: Binding<Bool>, message: String, footnote: String? = nil, choices: [ConfirmChoice]) -> some View {
        sheet(isPresented: isPresented) {
            ConfirmSheet(title: title, message: message, footnote: footnote, choices: choices, isPresented: isPresented)
        }
    }
}

private struct ConfirmSheet: View {
    let title: String
    let message: String
    let footnote: String?
    let choices: [ConfirmChoice]
    @Binding var isPresented: Bool
    @State private var height: CGFloat = 300

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text(title)
                    .font(.legible(.headline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(message)
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.slate)
            }
            .multilineTextAlignment(.center)
            VStack(spacing: 10) {
                ForEach(choices) { choice in
                    Button(role: choice.role) {
                        isPresented = false
                        choice.run()
                    } label: {
                        Text(choice.title).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.tonal)
                }
                // A visible way back, not only the swipe: people look for one (design review).
                Button("Cancel") { isPresented = false }
                    .font(.legible(.subheadline, weight: .medium))
                    .foregroundStyle(Palette.slate)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            if let footnote {
                Text(footnote)
                    .font(.legible(.footnote))
                    .foregroundStyle(Palette.slate)
                    .multilineTextAlignment(.center)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 20)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
        // Solid, as frame 47 draws it: on the floating glass the slate message fell to about 3:1.
        .presentationBackground(Palette.raised)
    }
}
