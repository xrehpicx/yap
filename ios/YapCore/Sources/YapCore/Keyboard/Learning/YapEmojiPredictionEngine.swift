import Foundation

/// Which emoji goes with a word: a small table of common ones, after whatever this user has
/// put there themselves.
public struct YapEmojiPredictionEngine: Sendable {
    /// The longest phrase in the table, in words.
    static let longestPhrase = 3

    public init() {}

    /// Emoji for one word or phrase, likeliest first. The user's own come before the table's.
    public func predictions(
        for phrase: String, model: YapPersonalKeyboardModel? = nil, limit: Int = 3
    ) -> [String] {
        guard limit > 0 else { return [] }
        let key = Self.normalized(phrase)
        guard !key.isEmpty else { return [] }
        let own = model?.emoji(after: key, limit: limit) ?? []
        let common = Self.table[key] ?? []
        return Array((own + common.filter { !own.contains($0) }).prefix(limit))
    }

    /// Emoji for the words just before the cursor: the longest phrase the table knows
    /// ("happy birthday" before "birthday"), then the last word alone. Spaces after it do
    /// not matter. Anything else after it does: "fire." is a finished sentence.
    public func predictions(
        forTextBeforeCursor text: String, model: YapPersonalKeyboardModel? = nil, limit: Int = 3
    ) -> [String] {
        var words: [String] = []
        var rest = text[...]
        while words.count < Self.longestPhrase {
            while let last = rest.last, YapTextClass.isInlineSpace(last) { rest.removeLast() }
            let word = rest.reversed().prefix { $0.isLetter || YapTextClass.isApostrophe($0) }
            guard !word.isEmpty else { break }
            words.insert(String(word.reversed()), at: 0)
            rest = rest.dropLast(word.count)
            guard rest.last.map(YapTextClass.isInlineSpace) == true else {
                // "#fire", "x.love" and "3am": the word is part of something else.
                if let glued = rest.last, !glued.isNewline, !YapTextClass.openingDelimiters.contains(glued) {
                    words.removeFirst()
                }
                break
            }
        }
        while !words.isEmpty {
            let found = predictions(for: words.joined(separator: " "), model: model, limit: limit)
            if !found.isEmpty { return found }
            words.removeFirst()
        }
        return []
    }

    /// How many words and phrases the table has.
    public static var entryCount: Int { table.count }

    private static func normalized(_ phrase: String) -> String {
        YapKeyboardEditDistance.normalized(phrase)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Parsed once, the first time it is asked.
    static let table: [String: [String]] = {
        var table: [String: [String]] = [:]
        for line in source.split(separator: "\n") {
            for entry in line.split(separator: "|") {
                let halves = entry.split(separator: ":", maxSplits: 1)
                guard halves.count == 2 else { continue }
                let emoji = halves[1].split(separator: " ").map(String.init)
                for word in halves[0].split(separator: ",") {
                    table[word.trimmingCharacters(in: .whitespaces)] = emoji
                }
            }
        }
        return table
    }()

    /// `word,word:emoji emoji|…`
    private static let source = """
    haha,hahaha,lol,lmao,rofl,hilarious,funny:😂 🤣 😆|joke,kidding,jk:😜 😂|smile,happy,glad:😊 😄 🙂|yay,woohoo,hooray:🎉 🥳 🙌
    love,i love you,love you:❤️ 😍 🥰|heart,hearts:❤️ 💕 💙|kiss,xoxo:😘 💋|hug,hugs:🤗 🫂|crush:😍 🥰|miss you:🥺 💕|sweet,sweetheart:🥰 😊
    sad,upset:😢 😞 🥺|cry,crying,tears:😭 😢|angry,mad,furious:😡 😠 🤬|sorry,my bad,apologies:🙏 😔 😅|oops,whoops:😅 🙈|ugh,annoying:🙄 😩
    tired,exhausted:😴 😩 🥱|sleep,sleepy,good night,goodnight,bedtime:😴 🌙 💤|bored,boring:😑 🥱|scared,scary,creepy:😱 👻|shocked,omg,no way:😱 😮 🤯
    wow,amazing,incredible:🤩 😮 ✨|cool,chill:😎 🆒|awesome,epic:🙌 🤩 🔥|perfect:👌 💯|great,good job,well done,nice job:👍 👏 🙌|nice:👌 👍|excellent:💯 👏
    thanks,thank you,thx,ty,grateful:🙏 😊 ❤️|please,pls,plz:🙏 🥺|welcome,you're welcome:😊 🤗|congrats,congratulations:🎉 👏 🥳|bravo,applause:👏 🙌
    yes,yep,yeah,ok,okay,sure,agreed,sounds good:👍 👌 ✅|no,nope,never:👎 ❌ 🙅|maybe,not sure,dunno:🤷 🤔|think,thinking,hmm,wonder:🤔 💭|idea:💡 🧠
    hello,hi,hey,hiya:👋 😊|bye,goodbye,see you,cya:👋 😘|good morning,morning:☀️ 🌅 ☕️|good luck,luck,lucky:🍀 🤞|fingers crossed,hope:🤞 🙏|promise:🤙 🤞
    fire,lit,hot:🔥 🥵|cold,freezing:🥶 ❄️|sick,ill:🤒 🤢 😷|mind blown,mindblown:🤯|crazy,insane:🤪 🤯|weird:🤨 😬|awkward,cringe:😬 🙈|secret:🤫 🔐|quiet,shh:🤫
    party,celebrate,celebration:🎉 🥳 🎊|birthday,happy birthday,bday:🎂 🥳 🎉|happy new year,new year:🎆 🥂 🎉|merry christmas,christmas,xmas:🎄 🎅 🎁|halloween,spooky:🎃 👻
    thanksgiving,turkey:🦃 🍂|easter:🐣 🐰|valentine,valentines:💘 🌹|diwali:🪔 ✨|wedding,married:💍 👰 💒|engaged,ring:💍|gift,present:🎁|cheers,toast:🥂 🍻|dance,dancing:💃 🕺
    coffee,espresso,latte:☕️|tea,matcha:🍵 🫖|beer,beers:🍺 🍻|wine:🍷|cocktail,cocktails,drinks:🍸 🍹|water:💧 🚰|juice:🧃|milk:🥛|champagne:🍾 🥂
    pizza:🍕|burger,burgers:🍔|fries:🍟|taco,tacos:🌮|burrito:🌯|sushi:🍣|ramen,noodles:🍜|pasta,spaghetti:🍝|salad:🥗|sandwich:🥪|bread:🍞|cheese:🧀|egg,eggs:🥚 🍳|bacon:🥓
    breakfast:🍳 🥞 ☕️|lunch,dinner,food,hungry:🍽️ 😋|yum,yummy,delicious,tasty:😋 🤤|cake:🍰 🎂|cookie,cookies:🍪|chocolate:🍫|ice cream:🍦 🍨|donut,doughnut:🍩|popcorn:🍿|candy:🍬
    apple:🍎|banana:🍌|orange:🍊|lemon:🍋|strawberry:🍓|watermelon:🍉|avocado:🥑|peach:🍑|grapes:🍇|pineapple:🍍|cherry:🍒|spicy,chili:🌶️ 🥵|curry:🍛|rice:🍚|steak:🥩|chicken:🍗 🐔
    dog,puppy:🐶 🐕|cat,kitty,kitten:🐱 🐈|bird:🐦|fish:🐟|bear:🐻|lion:🦁|tiger:🐯|monkey:🐵 🙈|horse:🐴|unicorn:🦄|pig:🐷|cow:🐮|rabbit,bunny:🐰|fox:🦊|panda:🐼|bug:🐛|bee:🐝
    butterfly:🦋|snake:🐍|dragon:🐉|dinosaur:🦖|whale:🐳|penguin:🐧|flower,flowers:💐 🌸|rose:🌹|tree:🌳|plant,plants:🪴 🌱|leaf:🍃|earth,world:🌍 🌎
    sun,sunny:☀️ 😎|moon:🌙|star,stars:⭐️ 🌟 ✨|magic,sparkle:✨ 🪄|rain,raining,rainy:🌧️ ☔️|snow,snowing:❄️ ☃️|storm,thunder,lightning:⛈️ ⚡️|rainbow:🌈|cloud,cloudy:☁️|wind,windy:💨|summer:☀️ 🏖️|winter:❄️|spring:🌸|autumn:🍂
    beach:🏖️ 🌊|ocean,sea,waves:🌊|mountain,mountains,hike,hiking:⛰️ 🥾|camping:🏕️|travel,trip,vacation,holiday:✈️ 🌴 🧳|flight,plane,airport:✈️|train:🚆|bus:🚌|car,drive,driving:🚗|bike,cycling:🚲|taxi,uber:🚕|boat:⛵️|hotel:🏨
    rocket,ship,shipped,launch,ship it:🚀 🛳️|work,working,office:💼 💻|meeting:📅 👥|email:📧|phone,call:📞 📱|call me:🤙 📞|computer,laptop,code,coding:💻 👨‍💻|robot,ai:🤖|build,building:🛠️ 🏗️|fix,fixed:🔧 ✅
    done,finished,complete,completed:✅ 🎉|deadline,urgent,alert:⏰ 🚨|warning,careful:⚠️|late,time,clock:⏰ ⌛️|waiting,wait:⏳|calendar,schedule:📅|money,cash,paid,rich:💰 💸 🤑|sale:🏷️ 🛍️|shopping:🛍️ 🛒|chart,growth:📈
    win,winner,won,champion:🏆 🥇|goal,target:🎯 ⚽️|strong,gym,workout:💪 🏋️|run,running:🏃 💨|soccer,football:⚽️ 🏈|basketball:🏀|tennis:🎾|baseball:⚾️|golf:⛳️|cricket:🏏|yoga,meditate:🧘|swim,swimming:🏊
    music,song:🎵 🎶|sing,singing,karaoke:🎤|guitar:🎸|piano:🎹|headphones:🎧|movie,movies,film:🎬 🍿|game,games,gaming:🎮|art,paint:🎨|photo,camera,picture:📸|book,books,reading:📚 📖|tv:📺|news:📰|school,homework,study:📚 ✏️|graduation,graduated:🎓
    home,house:🏠|baby:👶 🍼|family:👨‍👩‍👧‍👦 ❤️|king:👑 🤴|queen:👑 👸|boss:😎 💼|doctor:👩‍⚕️ 🩺|hospital:🏥|medicine,pills:💊|police:👮 🚓|key,keys:🔑|lock,locked:🔒|door:🚪|shower:🚿|clean,cleaning:🧹 🧼|laundry:🧺
    ghost:👻|alien:👽|poop,shit:💩|skull,dead,i'm dead:💀 😂|devil,evil:😈|angel:😇|clown:🤡|ninja:🥷|zombie:🧟|eyes,look,looking:👀|brain,smart,genius:🧠 🤓|muscle:💪|clap:👏|pray,prayers,amen:🙏|peace:✌️ ☮️|wink:😉|facepalm,smh:🤦|shrug,whatever,idk:🤷
    100,hundred:💯|boom,explosion:💥|bomb:💣|diamond:💎|crown:👑|trophy:🏆|balloon:🎈|confetti:🎊|candle:🕯️|link:🔗|pin,location,here:📍|question:❓|important:❗️ ‼️|new:🆕 ✨|top:🔝|check:✅ ✔️|stop:🛑 ✋|recycle:♻️|battery:🔋|search:🔍|write,note,notes:📝
    """
}
