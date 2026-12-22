import Foundation

/// A kaomoji or a symbol: text the drawer types as it stands.
public struct YapTextGlyph: Identifiable, Hashable, Sendable {
    public let text: String
    /// "Shrug". What VoiceOver says, where the characters themselves say nothing.
    public let name: String
    public let group: YapTextGlyphGroup
    /// Other words it is found by.
    public let aliases: [String]

    public var id: String { text }
}

/// The sections of the Kaomoji & Symbols tab, in order.
public enum YapTextGlyphGroup: String, CaseIterable, Codable, Identifiable, Sendable {
    case happy
    case love
    case sad
    case upset
    case gestures
    case animals
    case arrows
    case punctuation
    case math
    case keys
    case marks
    case currency

    public var id: String { rawValue }

    public static let kaomoji: [YapTextGlyphGroup] = [.happy, .love, .sad, .upset, .gestures, .animals]
    public static let symbols: [YapTextGlyphGroup] = [.arrows, .punctuation, .math, .keys, .marks, .currency]

    public var isKaomoji: Bool { Self.kaomoji.contains(self) }

    public var title: String {
        switch self {
        case .happy: return "Happy"
        case .love: return "Love"
        case .sad: return "Sad"
        case .upset: return "Upset"
        case .gestures: return "Gestures"
        case .animals: return "Animals"
        case .arrows: return "Arrows"
        case .punctuation: return "Punctuation"
        case .math: return "Math"
        case .keys: return "Mac Keys"
        case .marks: return "Marks"
        case .currency: return "Currency"
        }
    }
}

/// The Kaomoji & Symbols tab: a short list, not a complete one.
public final class YapKaomojiCatalog: Sendable {
    public static let shared = YapKaomojiCatalog()

    public let all: [YapTextGlyph]
    private let index: YapPhraseIndex

    init() {
        var all: [YapTextGlyph] = []
        var index = YapPhraseIndex()
        for (group, glyphs) in Self.data {
            for (text, name, aliases) in glyphs {
                let words = aliases.split(separator: ",").map(String.init)
                all.append(YapTextGlyph(text: text, name: name, group: group, aliases: words))
                index.append(names: ([name] + words).map(YapSearchText.fold), others: [YapSearchText.fold(group.title)])
            }
        }
        self.all = all
        self.index = index
    }

    public func glyphs(in group: YapTextGlyphGroup) -> [YapTextGlyph] {
        all.filter { $0.group == group }
    }

    public var kaomoji: [YapTextGlyph] { all.filter(\.group.isKaomoji) }
    public var symbols: [YapTextGlyph] { all.filter { !$0.group.isKaomoji } }

    /// What `query` finds, ranked as the emoji are. The text itself finds itself.
    public func search(_ query: String, limit: Int = YapEmojiCatalog.defaultSearchLimit) -> [YapTextGlyph] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = all.first(where: { $0.text == trimmed }) { return [exact] }
        return index.matches(trimmed, limit: limit).map { all[$0] }
    }

    private static let data: [(YapTextGlyphGroup, [(String, String, String)])] = [
        (.happy, [
            ("(◕‿◕)", "Smile", "happy,cute"),
            ("(^_^)", "Happy", "smile,joy"),
            ("(＾▽＾)", "Big smile", "happy,laugh"),
            ("(≧▽≦)", "Delighted", "happy,excited,yay"),
            ("(¬‿¬)", "Smirk", "sly,wink"),
            ("(•‿•)", "Content", "smile,calm"),
            ("(⌐■_■)", "Sunglasses", "cool,deal with it"),
            ("(☞ﾟヮﾟ)☞", "Finger guns", "point,ayy"),
            ("٩(◕‿◕)۶", "Hooray", "yay,cheer"),
            ("\\(^o^)/", "Arms up", "yay,cheer,hooray"),
            ("(づ｡◕‿‿◕｡)づ", "Hug", "love,cuddle"),
            ("(✿◠‿◠)", "Flower smile", "cute,happy")
        ]),
        (.love, [
            ("(♥‿♥)", "Heart eyes", "love,adore"),
            ("(´∀｀)♡", "Fond", "love,heart"),
            ("(っ˘з(˘⌣˘)", "Kiss", "love"),
            ("♡(˃͈ દ ˂͈ ༶ )", "Smitten", "love,heart"),
            ("( ˘ ³˘)♥", "Blowing a kiss", "love,heart")
        ]),
        (.sad, [
            ("(╥_╥)", "Crying", "sad,tears"),
            ("(T_T)", "Tears", "sad,cry,crying"),
            ("(；ω；)", "Teary", "sad,cry"),
            ("(｡•́︿•̀｡)", "Pout", "sad,upset"),
            ("(._.)", "Down", "sad,meh"),
            ("orz", "Bowed down", "defeat,sorry")
        ]),
        (.upset, [
            ("(╯°□°)╯︵ ┻━┻", "Table flip", "angry,rage,flip"),
            ("┬─┬ノ( º _ ºノ)", "Table back", "calm,unflip,sorry"),
            ("ಠ_ಠ", "Disapproval", "stare,really,look"),
            ("(ಠ益ಠ)", "Rage", "angry,mad"),
            ("(｀Д´)", "Angry", "mad,shout"),
            ("(-_-)", "Unimpressed", "meh,annoyed"),
            ("(⊙_⊙)", "Shocked", "surprised,wow"),
            ("(°ロ°)", "Startled", "surprised,omg"),
            ("(・_・;)", "Nervous", "sweat,awkward")
        ]),
        (.gestures, [
            (#"¯\_(ツ)_/¯"#, "Shrug", "idk,dunno,whatever"),
            ("(￣^￣)ゞ", "Salute", "yes sir,roger"),
            ("m(_ _)m", "Bow", "sorry,thanks,please"),
            ("(｡◕‿◕)ノ", "Wave", "hi,hello,bye"),
            ("(ง'̀-'́)ง", "Fighting", "fight,you can do it"),
            ("ᕕ( ᐛ )ᕗ", "Strut", "walk,run,go"),
            ("ヽ(•‿•)ノ", "Dance", "party,yay"),
            ("(－_－) zzZ", "Asleep", "sleep,tired,zzz"),
            ("(・・?)", "Puzzled", "confused,what,huh"),
            ("_(:3」∠)_", "Lying down", "tired,lazy"),
            ("( •_•)>⌐■-■", "Putting on sunglasses", "cool")
        ]),
        (.animals, [
            ("ʕ•ᴥ•ʔ", "Bear", "cute"),
            ("(=^･ω･^=)", "Cat", "kitty,meow"),
            ("(U・x・U)", "Dog", "puppy"),
            ("(・⊝・)", "Penguin", "bird"),
            ("(\\_/)", "Bunny", "rabbit"),
            ("<><", "Fish", "sea")
        ]),
        (.arrows, [
            ("→", "Right arrow", "next,to"),
            ("←", "Left arrow", "back,from"),
            ("↑", "Up arrow", ""),
            ("↓", "Down arrow", ""),
            ("↔", "Left and right arrow", "both,swap"),
            ("↕", "Up and down arrow", "both"),
            ("↗", "Up-right arrow", "external,link"),
            ("↘", "Down-right arrow", ""),
            ("⇒", "Double right arrow", "implies,therefore"),
            ("⇐", "Double left arrow", ""),
            ("⇔", "Double left and right arrow", "iff,equivalent"),
            ("↩", "Return arrow", "reply,undo"),
            ("↻", "Clockwise arrow", "refresh,reload,redo")
        ]),
        (.punctuation, [
            ("—", "Em dash", "long dash"),
            ("–", "En dash", "range"),
            ("·", "Middle dot", "interpunct,separator"),
            ("•", "Bullet", "list,dot"),
            ("…", "Ellipsis", "dots"),
            ("«", "Left guillemet", "quote"),
            ("»", "Right guillemet", "quote"),
            ("¿", "Inverted question mark", "spanish"),
            ("¡", "Inverted exclamation mark", "spanish"),
            ("§", "Section", "legal"),
            ("¶", "Paragraph", "pilcrow"),
            ("†", "Dagger", "footnote")
        ]),
        (.math, [
            ("±", "Plus or minus", "plus minus"),
            ("×", "Times", "multiply,by"),
            ("÷", "Divided by", "divide,division"),
            ("≈", "Approximately", "about,roughly"),
            ("≠", "Not equal", "different"),
            ("≤", "Less than or equal", "at most"),
            ("≥", "Greater than or equal", "at least"),
            ("°", "Degree", "temperature,angle"),
            ("∞", "Infinity", "forever"),
            ("√", "Square root", "root"),
            ("π", "Pi", ""),
            ("∑", "Sum", "sigma"),
            ("∆", "Delta", "change,difference"),
            ("µ", "Micro", "mu"),
            ("½", "One half", "fraction"),
            ("¼", "One quarter", "fraction"),
            ("¾", "Three quarters", "fraction"),
            ("²", "Squared", "power,superscript"),
            ("³", "Cubed", "power,superscript"),
            ("‰", "Per mille", "thousand")
        ]),
        (.keys, [
            ("⌘", "Command", "cmd"),
            ("⌥", "Option", "alt"),
            ("⌃", "Control", "ctrl"),
            ("⇧", "Shift", ""),
            ("⇪", "Caps Lock", ""),
            ("⎋", "Escape", "esc"),
            ("⇥", "Tab", ""),
            ("⏎", "Return key", "enter"),
            ("⌫", "Delete", "backspace"),
            ("⌦", "Forward delete", ""),
            ("␣", "Space key", ""),
            ("⏏", "Eject", "")
        ]),
        (.marks, [
            ("✓", "Check mark", "tick,done,yes"),
            ("✗", "Cross mark", "x,no,wrong"),
            ("☐", "Empty checkbox", "todo"),
            ("☑", "Checked box", "done,todo"),
            ("★", "Star", "favorite"),
            ("☆", "Empty star", "favorite"),
            ("♥", "Heart", "love"),
            ("♪", "Music note", "song"),
            ("©", "Copyright", ""),
            ("®", "Registered", ""),
            ("™", "Trademark", "tm"),
            ("№", "Number", "numero"),
            ("※", "Reference mark", "note")
        ]),
        (.currency, [
            ("€", "Euro", "eur"),
            ("£", "Pound", "gbp,sterling"),
            ("¥", "Yen", "jpy,yuan"),
            ("₹", "Rupee", "inr"),
            ("₩", "Won", "krw"),
            ("₿", "Bitcoin", "btc"),
            ("¢", "Cent", "")
        ])
    ]
}
