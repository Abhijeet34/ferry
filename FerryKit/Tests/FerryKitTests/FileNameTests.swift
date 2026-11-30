import Foundation
import Testing
import FerryKit

@Suite("File names from servers")
struct FileNameTests {
    private let url = URL(string: "https://example.com/path/archive.tar.gz?token=1")!

    @Test(arguments: [
        // RFC 6266 section 5 examples, and the extended form winning over the plain one.
        (#"attachment; filename="example.html""#, "example.html"),
        (#"INLINE; FILENAME= "an example.html""#, "an example.html"),
        (#"attachment; filename*= UTF-8''%e2%82%ac%20rates"#, "€ rates"),
        (#"attachment; filename="EURO rates"; filename*=utf-8''%e2%82%ac%20rates"#, "€ rates"),
        (#"attachment; filename*=iso-8859-1'en'%A3%20rates"#, "£ rates"),
        // Quoted-pair escapes and an unquoted token.
        (#"attachment; filename="a \"quoted\" name.txt""#, #"a "quoted" name.txt"#),
        ("attachment; filename=plain.zip", "plain.zip"),
        // RFC 2047 encoded words in filename, which servers send although RFC 6266 forbids it.
        ("attachment; filename=\"=?UTF-8?B?0J/RgNC40LLQtdGCLnR4dA==?=\"", "Привет.txt"),
        ("attachment; filename=\"=?ISO-8859-1?Q?caf=E9_menu.pdf?=\"", "café menu.pdf"),
        // An unknown charset in filename* falls back to the plain filename.
        (#"attachment; filename="fallback.bin"; filename*=koi8-r''%C1"#, "fallback.bin"),
    ])
    func contentDispositionIsDecoded(header: String, expected: String) {
        #expect(FileName.resolve(contentDisposition: header, url: url) == expected)
    }

    @Test func withoutTheHeaderTheURLsLastComponentIsUsed() {
        #expect(FileName.resolve(contentDisposition: nil, url: url) == "archive.tar.gz")
        #expect(FileName.resolve(contentDisposition: "inline", url: url) == "archive.tar.gz")
        #expect(FileName.resolve(contentDisposition: nil, url: URL(string: "https://example.com/")!) == "download")
    }

    @Test(arguments: [
        ("../../etc/passwd", "passwd"),
        ("/var/mobile/Library/evil.plist", "evil.plist"),
        (#"..\..\windows\system.ini"#, "system.ini"),
        ("..", "download"),
        (".hidden", "hidden"),
        ("a\u{0}b\u{7}c\nd.txt", "abcd.txt"),
        ("C:report.pdf", "Creport.pdf"),
        ("invoice\u{202E}fdp.exe", "invoicefdp.exe"),
        ("   ", "download"),
    ])
    func hostileNamesCannotLeaveTheFolder(raw: String, expected: String) {
        #expect(FileName.sanitize(raw) == expected)
    }

    /// A title's slashes and colons are part of it, never a path to cut it at.
    @Test func aTitleKeepsWhatASlashOrColonWouldCut() {
        #expect(FileName.fromTitle("AC/DC: Live at River Plate") == "AC-DC - Live at River Plate")
        #expect(FileName.fromTitle("Part 1\\2:3") == "Part 1-2-3")
        #expect(FileName.fromTitle("..hidden") == "hidden")
    }

    @Test func longNamesAreCutTo255BytesKeepingTheExtension() {
        let name = FileName.sanitize(String(repeating: "é", count: 300) + ".mkv")
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".mkv"))
        // A cut never splits a multi-byte character.
        #expect(name.dropLast(4).allSatisfy { $0 == "é" })
    }
}
