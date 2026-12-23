import Foundation

/// What a long press on a key offers on the US English deck.
public enum YapKeyAlternates {
    /// Accents, digits, currencies, punctuation and quotes, keyed by the character the key
    /// types. The base character is not listed here; `alternates(for:)` puts it first, so a
    /// key that is only held a little long still types its own letter.
    ///
    /// Every letter offers something. The top row has the digit that is over it on a number
    /// row, after a letter's accents, except on `e` and `o`: their accents already take up
    /// the whole width of an iPhone, and a cell more would push the letter off its own key.
    public static let usEnglish: [String: [String]] = [
        "a": ["à", "á", "â", "ä", "æ", "ã", "å", "ā"],
        "c": ["ç", "ć", "č"],
        "e": ["è", "é", "ê", "ë", "ē", "ė", "ę"],
        "i": ["î", "ï", "í", "ī", "į", "ì", "8"],
        "l": ["ł"],
        "n": ["ñ", "ń"],
        "o": ["ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"],
        "s": ["ß", "ś", "š"],
        "u": ["û", "ü", "ù", "ú", "ū", "7"],
        "y": ["ÿ", "6"],
        "z": ["ž", "ź", "ż"],
        "q": ["1"],
        "w": ["2"],
        "r": ["4"],
        "t": ["5"],
        "p": ["0"],
        "d": ["$"],
        "f": ["&"],
        "g": ["-"],
        "h": ["+"],
        "j": ["("],
        "k": [")"],
        "x": ["*"],
        "v": [":"],
        "b": [";"],
        "m": ["?"],
        "0": ["°"],
        "-": ["–", "—", "•"],
        "/": ["\\"],
        "$": ["₽", "¥", "€", "¢", "£", "₩"],
        "&": ["§"],
        "\"": ["«", "»", "„", "“", "”"],
        "'": ["`", "‘", "’"],
        ".": ["…"],
        "?": ["¿"],
        "!": ["¡"],
        "%": ["‰"],
        ",": [";"],
        ":": [";"],
        ";": [":"],
        "(": ["[", "{", "<"],
        ")": ["]", "}", ">"],
        "@": ["©", "®", "™"]
    ]

    /// The domains offered by `.com`, and by `.` in an email field.
    public static let domains: [String] = [".com", ".net", ".org", ".edu", ".us"]

    /// The long-press row for a key typing `output`, base character first. Empty when the
    /// key offers nothing.
    public static func alternates(for output: String) -> [String] {
        if output == ".com" { return domains }
        guard let extras = usEnglish[output] else { return [] }
        return [output] + extras
    }

    /// The row for the `.` beside `@` in an email field: the dot, then the domains.
    public static func emailDotAlternates() -> [String] {
        ["."] + domains
    }

    /// A domain cell is wider than a single-character cell.
    public static func isDomain(_ item: String) -> Bool {
        item.count > 2 && item.hasPrefix(".")
    }

    /// Uppercase for a keycap or an alternate. `ß` becomes `ẞ` rather than "SS", so one key
    /// still types one character.
    public static func uppercased(_ text: String) -> String {
        text == "ß" ? "ẞ" : text.uppercased()
    }
}
