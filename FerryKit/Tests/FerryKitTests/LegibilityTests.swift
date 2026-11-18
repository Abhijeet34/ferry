import CoreText
import Foundation
import Testing
@testable import FerryKit

@Suite("Legible type")
struct LegibilityTests {
    private func glyphs(_ text: String, _ font: CTFont) -> [CGGlyph] {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
        return (CTLineGetGlyphRuns(line) as! [CTRun]).flatMap { run in
            var out = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &out)
            return out
        }
    }

    /// Every Dynamic Type size from the smallest caption to the largest accessibility body.
    @Test(arguments: [11.0, 13, 15, 17, 22, 28, 34, 53])
    func capitalILowercaseLAndZeroTakeTheirDistinctShapes(size: Double) throws {
        let base = try #require(CTFontCreateUIFontForLanguage(.system, size, nil))
        let plain = glyphs("Il1 0O", base)
        let legible = glyphs("Il1 0O", Legibility.font(base))
        #expect(plain.count == 6 && legible.count == 6)
        // I, l and 0 change shape; 1, the space and O are already distinct and stay as they are.
        #expect(legible[0] != plain[0])
        #expect(legible[1] != plain[1])
        #expect(legible[4] != plain[4])
        #expect(legible[2] == plain[2] && legible[5] == plain[5])
        #expect(Set(legible).count == 6)
    }
}
