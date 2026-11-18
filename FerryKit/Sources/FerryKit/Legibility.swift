import CoreText

/// SF Pro's high-legibility stylistic set (ss06): a serifed I, a tailed l and a slashed zero.
/// Without it I and l are the same shape, which makes a file name such as "Il1.zip" ambiguous.
public enum Legibility {
    /// `base` with ss06 switched on; every app text style goes through this.
    public static func font(_ base: CTFont) -> CTFont {
        let descriptor = CTFontDescriptorCreateCopyWithFeature(
            CTFontCopyFontDescriptor(base),
            kStylisticAlternativesType as CFNumber,
            kStylisticAltSixOnSelector as CFNumber
        )
        return CTFontCreateWithFontDescriptor(descriptor, CTFontGetSize(base), nil)
    }
}
