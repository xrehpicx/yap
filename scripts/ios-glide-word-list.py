#!/usr/bin/env python3
"""Writes YapGlideWordList.swift, the words Slide to Type can spell, commonest first, and
YapGlideContextPairs.swift, which of them tend to follow which.

    python3 scripts/ios-glide-word-list.py books   <fiction.tsv >            # step 1, a stream
    python3 scripts/ios-glide-word-list.py build DATA [--words 25000]        # step 2

Step 1 boils the Google Books English Fiction 1-grams down to one count a word:

    curl -s http://storage.googleapis.com/books/ngrams/books/20200217/eng-fiction/1-00000-of-00001.gz \
        | gunzip -c | python3 scripts/ios-glide-word-list.py books > DATA/fiction.tsv

Step 2 needs, in DATA:

    fiction.tsv             from step 1                                      (CC BY 3.0)
    eng_sentences.tsv       https://downloads.tatoeba.org/exports/per_language/eng/   (CC BY 2.0 FR)
    scowl/                  http://wordlist.aspell.net, scowl-2020.12.07     (see NOTICE)

A word is kept when SCOWL knows it, or when it is written by hand below. Its place in the
list is how common it is in fiction since 2005 and in Tatoeba's everyday sentences, and for
the words of a message halfway to where `EVERYDAY` has them. No swipe recording is used here:
those only tune the decoder.
"""
import collections
import math
import re
import sys
from pathlib import Path

OUTPUT = Path(__file__).resolve().parent.parent / (
    "ios/YapCore/Sources/YapCore/Keyboard/Glide/YapGlideWordList.swift"
)
PAIRS_OUTPUT = OUTPUT.with_name("YapGlideContextPairs.swift")
PAIRS = 6_000

# The words of a message, which books and example sentences use less than people do: "hello"
# and "thanks" are nowhere near as common in either. Each is put halfway, on the logarithmic
# scale ranks count on, between where the counts have it and where it stands here.
EVERYDAY = {
    0: (
        "the I to you a and it is that of in me my for on have be this so not what do with just I'm but are "
        "was we like at know can your all no don't it's get if up about out will one go how yeah OK okay good "
        "now they he there got want think time see here right when from or she too well oh yes come her him "
        "his them then did an as by back going really why been had would could should who some more need love "
        "thanks thank hey hi hello sorry please day today tomorrow tonight night morning work home way make "
        "take let say said tell look much very still even sure great thing things something anything nothing "
        "everything someone anyone everyone people man over off again never always maybe also only were has "
        "am can't that's didn't I'll you're we're they're he's she's there's what's let's won't isn't doesn't "
        "wasn't I've you've we've I'd you'll haven't aren't couldn't wouldn't shouldn't lol haha yep nope "
    ),
    320: (
        "our us their its than because any these those into after before first last next new old little big "
        "long down give call talk feel help wait keep try find made mean does doing done being having where "
        "which while through around many most other another every each few lot bit week year month hour "
        "minute life world house place school friend friends family mom dad baby guys guy girl boy kid kids "
        "name number phone money job car food water room door game show movie music book story word words "
        "question answer idea plan problem reason fact point part end start side case kind sort stuff soon "
        "later already yet ever once twice together alone away far near late early fast slow hard easy nice "
        "bad better best worse worst fine cool fun funny happy sad mad tired sick busy free ready real true "
        "wrong whole half full enough two three four five six seven eight nine ten hundred thousand million "
        "second minutes hours days weeks months years Monday Tuesday Wednesday Thursday Friday Saturday "
        "Sunday weekend January February march April may June July August September October November December "
        "meeting meet met saw seen heard hear listen watch watching read write wrote written send sent text "
        "called calling message email mail reply check checked knew known thought thinking believe hope "
        "hoping guess wonder remember forget forgot understand understood agree seems seem looks looking "
        "sounds sound feels feeling felt works working worked play playing played run running ran walk "
        "walking drive driving drove ride fly eat eating ate drink drinking sleep sleeping wake woke live "
        "living lived stay staying stayed leave leaving left arrive coming came went gone goes getting gets "
        "taking took taken takes makes making gives giving gave given tells telling told says saying asks ask "
        "asked asking needs needed wants wanted loved likes liked hate use used using uses buy bought sell "
        "sold pay paid cost spend spent bring brought put set sit stand stop stopped started finish finished "
        "begin began open opened close closed turn turned move moved change changed happen happened happens "
        "showed pick picked hold held lose lost win won miss missed missing wish care cares worry worried "
        "mind matter matters "
    ),
    900: (
        "able above across actually against ago ahead almost along although among anyway apart aside between "
        "beyond both during either else especially except however instead least less might must neither nor "
        "often perhaps probably quite rather since though till toward towards under unless until upon whether "
        "within without whatever whenever wherever whoever whose whom myself yourself himself herself itself "
        "ourselves themselves mine yours hers ours theirs anybody everybody somebody nobody anywhere "
        "everywhere somewhere nowhere anymore somehow sometimes someday otherwise definitely absolutely "
        "exactly totally completely basically honestly seriously literally obviously apparently hopefully "
        "finally suddenly usually normally generally recently lately currently immediately eventually quickly "
        "slowly easily nearly barely hardly simply truly certainly clearly directly possibly likely "
        "unfortunately fortunately welcome cheers congrats congratulations awesome amazing wonderful "
        "beautiful perfect excellent fantastic lovely sweet cute pretty gorgeous brilliant incredible "
        "terrible horrible awful crazy weird strange interesting boring exciting excited glad proud lucky "
        "afraid scared nervous angry upset annoyed annoying confused surprised curious serious meetings "
        "schedule scheduled calendar appointment deadline project projects team teams client clients customer "
        "customers company business office boss manager colleague report reports document documents file "
        "files folder link links update updates updated review reviewed feedback notes note agenda "
        "presentation proposal contract budget invoice payment order orders delivery shipping address account "
        "password login website site page app apps application software computer laptop keyboard screen mouse "
        "printer internet Wi-Fi network server data database code bug fix fixed issue issues test tests "
        "testing release version feature features design designer developer engineer engineering product "
        "marketing sales support service services yesterday afternoon evening noon midnight breakfast lunch "
        "dinner coffee tea beer wine pizza burger chicken rice bread cheese salad soup fruit apple apples "
        "banana orange milk sugar salt egg eggs meat fish cake chocolate cookie cookies snack restaurant "
        "kitchen cook cooking cooked hungry thirsty delicious mother father parents brother sister son "
        "daughter wife husband girlfriend boyfriend uncle aunt cousin grandma grandpa grandmother grandfather "
        "child children woman women men person adult teenager neighbor roommate partner couple wedding "
        "birthday party holiday vacation trip travel traveling flight airport hotel beach mountain lake river "
        "park city town country state street road bridge building apartment bedroom bathroom garden yard "
        "garage store shop mall market bank hospital doctor nurse dentist church library gym pool station bus "
        "train plane taxi bike boat truck ticket tickets passport quick swipe swiping type typing typed tap "
        "tapping click clicked press pressed scroll search searching download upload install share shared "
        "post posted comment comments follow following picture pictures photo photos video videos camera "
        "image images audio voice song songs album band concert dance dancing sing singing art artist paint "
        "painting draw drawing color colors red blue green yellow black white brown pink purple gray grey "
        "gold silver light dark bright weather rain raining rainy snow snowing sunny cloudy windy storm hot "
        "cold warm temperature summer winter spring fall autumn season sun moon star stars sky cloud wind "
        "fire ice earth ocean sea island forest tree trees flower flowers grass plant plants animal animals "
        "dog dogs cat cats bird birds horse cow pig bear lion tiger monkey rabbit snake body head face eye "
        "eyes ear ears nose mouth lip lips tooth teeth tongue hair neck shoulder arm arms hand hands finger "
        "fingers leg legs foot feet knee chest stomach heart brain blood skin bone health healthy pain hurt "
        "hurts headache fever cough medicine pill ill rest exercise "
    ),
}
# What people text and no dictionary lists, by about how common it is: the rank it is put at.
TEXTING = {
    250: "lol gonna yeah OK okay",
    500: "wanna gotta haha omg hey hi yep yup nope idk btw app plz pls thx "
         "swipe keyboard yap",
    900: "kinda bro dude lmao tbh hahaha wtf brb ty np ur ngl rn omw ikr imo dm wifi email online "
         "phone text lunch dinner tonight tomorrow yay aww hmm",
    1500: "bruh gotcha lemme gimme sorta dunno cuz coz bday congrats sis fam lit vibe vibes selfie emoji "
          "apps iPhone iPad Mac MacBook AirPods Siri iOS macOS iCloud FaceTime iMessage Google YouTube "
          "Instagram WhatsApp TikTok Netflix Uber Spotify Amazon Bluetooth Wi-Fi ChatGPT AI PDF URL "
          "login logout signup download upload screenshot podcast playlist hashtag unfollow blog vlog "
          "sync swiped swiping yapping dictation dictate charger laptop",
    2600: "omfg lmfao rofl smh fyi asap tmrw tmr thru tho altho prob probs def obvi obv legit sus yolo "
          "fomo goat goated bestie besties bae babe babes boi homie lowkey highkey slay cringe simp "
          "ghosted rizz yeet yikes oops oopsie whoops ew eww ugh meh nah nvm jk ily ilysm gn gm hbu wyd "
          "wya wbu tbf iirc afaik imho irl bff bffs dms dming texted texting texts googled googling "
          "photoshop photoshopped outta tryna finna ain't y'all whatcha gotchu c'mon ma'am o'clock "
          "hahahaha hehe hehehe heh lolol yesss nooo sooo awww hiya howdy sup yo wassup whatsup okie "
          "okey-dokey thanx tysm tyvm welp yessir noice pics pic vid vids convo convos deets info "
          "admin admins repo repos api APIs backend frontend codebase config configs dev devs prod infra "
          "UI UX QA SDK HTML CSS SQL JSON Python JavaScript TypeScript SwiftUI Xcode GitHub Linux "
          "Android Discord Reddit Twitter Facebook LinkedIn Snapchat Telegram Gmail "
          "Figma Airbnb PayPal Venmo Tesla Samsung Microsoft OpenAI Claude Gemini startup startups "
          "crypto bitcoin blockchain NFT esports livestream livestreams streamer influencer influencers "
          "podcasts reels unsubscribe unmute unmuted muted offline dropdown checkbox chatbot "
          "chatbots smartwatch smartphone smartphones touchscreen trackpad homescreen webpage webinar "
          "keyboards swipes laptops hotspot adapter wireless ringtone voicemail autocorrect emojis meme memes gif gifs "
          "notification notifications viewer viewers gamer gamers weekday weekdays queries query totals workflow "
          "workflows spreadsheet spreadsheets dashboard dashboards deadline deadlines agenda onboarding "
          "feedback roadmap stakeholder stakeholders invoice invoices reimbursement prioritize analytics "
          "metrics workspace screenshots uploads uploading uploaded downloads downloading downloaded "
          "username usernames passcode passwords logins update updates updated updating reboot rebooted "
          "restart restarted reschedule rescheduled reschedules rescheduling calendar calendars meetup "
          "lender jointly nominate prohibit restriction restrictions cafe cafes "
          "takeout brunch latte lattes boba matcha ramen sushi burrito burritos guac avocado pizza "
          "gym workout workouts yoga pilates skincare covid vaxxed zoomed uber'd rideshare",
}
NAMES = (
    "Dan Sam Raj Priya Rahul Amit Neha Arjun Anjali Rohan Sanjay Vijay Ravi Pooja Kavita Deepak Sunita Aditya Mayank "
    "Mumbai Delhi Bangalore Hyderabad Chennai Pune Kolkata Diwali Holi Ganesh Singh Sharma Patel Gupta Kumar Khan "
    "Mohammed Ahmed Fatima Ali Wei Chen Wang Li Zhang Liu Nguyen Kim Lee Garcia Rodriguez Martinez Lopez "
    "Aiden Liam Noah Mason Ethan Logan Lucas Owen Caleb Isaac Dylan Tyler Kyle Zoe Chloe Ava Isabella Sofia Mila "
    "Harper Avery Madison Brooklyn Aaliyah Zara Layla Nora Hazel Aria"
).split()
# SCOWL lists no pronoun with "'s", and Google Books counts none.
PRONOUNS = (
    "it's that's he's she's there's what's let's that'll who's where's when's how's here's why's everyone's "
    "someone's nobody's everything's something's one's today's might've must've there'd there'll what'll who'd "
    "that'd it'll it'd"
).split()
# Swear words are typed, so they can be swiped, but a sloppy "duck" must not come out as one:
# they are filed as rarer than they are. SCOWL's list of slurs is left out altogether.
SWEAR_RANK = 20_000
AWKWARD = set(
    "ass asses asshole assholes bullshit shitty bitch bitching dick dicks prick pricks arse arsehole porn porno pornography sperm penis penises vagina vaginal erection erections orgasm orgasms "
    "nipple nipples boob boobs tits tit slut sluts slutty whore whores whoring rape raped rapes rapist rapists "
    "cock cocks cum horny dildo anal anus semen genitals crotch groin nude nudes naked sexy sexual sexually "
    "aroused arousal masturbate suicide suicidal nazi nazis bastards bitches bitchy fucker fuckers".split()
)
# Slurs that are not in SCOWL's list of them. Never offered for a swipe that was something else.
ALSO_LEFT_OUT = set(
    "cunt cunts negro negroes negress gypsy gypsies cripple cripples retard retards retarded fag fags faggot "
    "faggots chink chinks dyke dykes tranny trannies coon coons gook gooks spic spics kike kikes wog wogs "
    "darky darkies halfbreed redskin redskins squaw squaws shemale shemales sami ziri yanni skura "
    "algiers algerian algerians".split()
)
# Two letters and shorter: only what is really written. SCOWL has every abbreviation.
SHORT = set(
    "am an as at be by do go he hi ho if in is it me my no of oh ok on or ow ox pa so to up us we ye yo "
    "ma mr ms dr uh um ah aw eh ex pi id tv pc uk uk la jo ed al".split()
)
SPELLING = {
    "i'm": "I'm", "i'll": "I'll", "i've": "I've", "i'd": "I'd", "tv": "TV", "pc": "PC", "uk": "UK", "usa": "USA",
    "id": "ID", "mr": "Mr", "ms": "Ms", "mrs": "Mrs", "dr": "Dr", "ceo": "CEO", "dvd": "DVD", "cd": "CD",
    "nyc": "NYC", "fbi": "FBI", "cia": "CIA", "atm": "ATM", "gps": "GPS", "usb": "USB", "pdf": "PDF", "nba": "NBA",
    "nfl": "NFL", "diy": "DIY", "faq": "FAQ", "xmas": "Xmas", "english": "English", "jo": "Jo", "ed": "Ed",
    "al": "Al", "la": "LA", "china": "China", "matt": "Matt", "josh": "Josh", "raj": "Raj",
}
WORDS_FIRST = set("frank rob sue max bible congress senate mac".split())
# Tatoeba's stock characters, languages and places, which it writes about all day long.
TATOEBA_REGULARS = set(
    "tom mary sami layla ziri yanni skura rima mennad tom's mary's sami's esperanto french boston john alice "
    "algeria kabyle berber islam muslim australia german toki pona klava felix".split()
)


def books():
    for raw in sys.stdin.buffer:
        cut = raw.find(b"\t")
        word = raw[:cut]
        if b"_" in word or not 1 <= len(word) <= 24:
            continue
        try:
            text = word.decode("ascii")
        except UnicodeDecodeError:
            continue
        if not text.replace("'", "").isalpha():
            continue
        count = 0
        for field in raw[cut + 1:].split(b"\t")[-14:]:
            year, matches, _ = field.split(b",")
            if int(year) >= 2005:
                count += int(matches)
        if count >= 400:
            print(f"{text}\t{count}")


def scowl(folder, kinds, sizes):
    words = set()
    for kind in kinds:
        for size in sizes:
            path = folder / f"{kind}.{size}"
            if path.exists():
                words.update(path.read_text("latin-1").split())
    return words


def build(data, limit):
    fiction, capitals = collections.Counter(), collections.Counter()
    for line in (data / "fiction.tsv").open():
        word, count = line.rstrip("\n").split("\t")
        fiction[word.lower()] += int(count)
        if word[0].isupper():
            capitals[word.lower()] += int(count)
    spoken, followed = collections.Counter(), collections.Counter()
    for line in (data / "eng_sentences.tsv").open(encoding="utf8"):
        sentence = line.rstrip("\n").split("\t")[2].replace("’", "'").lower()
        previous = None
        for word in re.findall(r"[a-z]+(?:'[a-z]+)*|[^\sa-z]", sentence):
            if not word[0].isalpha():
                previous = None
                continue
            spoken[word] += 1
            if previous:
                followed[previous, word] += 1
            previous = word
    for word in TATOEBA_REGULARS:
        spoken[word] = 0
    fiction_total, spoken_total = sum(fiction.values()), sum(spoken.values())

    folder = next(data.glob("scowl/**/final"))
    small = [10, 20, 35, 40, 50, 55, 60]
    ordinary = scowl(folder, ["english-words", "american-words"], small + [70])
    british = scowl(folder, ["british-words"], [10, 20, 35, 40, 50])
    contractions = scowl(folder, ["english-contractions"], [10, 35, 40, 50])
    proper = scowl(folder, ["english-upper", "american-upper", "english-proper-names", "american-proper-names"], small)
    slurs = {w.lower() for f in (folder.parent / "misc").glob("offensive.*") for w in f.read_text("latin-1").split()}
    swears = AWKWARD | {w.lower() for f in (folder.parent / "misc").glob("profane.1") for w in f.read_text("latin-1").split()}

    def frequency(word):
        in_books, in_speech = fiction[word] / fiction_total, spoken[word] / spoken_total
        if "'" in word:  # Books splits "don't" in two, so Tatoeba alone counts these.
            return in_speech * 0.7
        # The geometric mean: a word of stories alone ("swore", "tossed") is not common.
        return math.sqrt((in_books + 1e-8) * (in_speech + 1e-7)) if in_books + in_speech > 0 else 0

    written = {}
    for word in sorted(contractions) + PRONOUNS:
        if word.count("'") == 1 and not word.startswith("'") and not word.endswith("'"):
            written.setdefault(word.lower(), word)
    for word in ordinary | british:
        if word.isascii() and word.isalpha() and word.islower():
            written.setdefault(word, word)
    for word in proper:
        if not (word.isascii() and word.isalpha()):
            continue
        key = word.lower()
        # "Mark" and "Bill" are words first. "John" and "French" are in SCOWL as both, and
        # are nearly always written with a capital.
        if key not in written or (capitals[key] > 0.8 * fiction[key] and key not in WORDS_FIRST):
            written[key] = word
    written.update({key: word for key, word in SPELLING.items() if key in written or key in SHORT})

    scored = {}
    for key, word in written.items():
        if key in slurs or key in ALSO_LEFT_OUT or (len(key) <= 2 and key not in SHORT):
            continue
        value = frequency(key)
        if not word.islower() and "'" not in word:
            # A name is common in stories about it, and in the examples of whoever wrote
            # them. It is as common as the source that has least of it says.
            in_books, in_speech = fiction[key] / fiction_total, spoken[key] / spoken_total
            value = 0.35 * in_books if key in TATOEBA_REGULARS else 0.7 * min(in_books, in_speech)
        if value > 0:
            scored[key] = value
    order = sorted(scored, key=lambda key: (-scored[key], key))[:limit]
    stands = {}
    for rank, words in EVERYDAY.items():
        for index, word in enumerate(words.split()):
            stands[word.lower()] = index if rank == 0 else rank
    halfway = {
        key: math.sqrt((index + 1) * (min(stands.get(key, index), index) + 1)) for index, key in enumerate(order)
    }
    order.sort(key=lambda key: (halfway[key], key))
    ranked = [written[key] for key in order if key not in swears]

    place = {word.lower(): index for index, word in enumerate(ranked)}
    # What is written by hand goes in at its place, from the bottom up so places hold.
    by_hand = {word.lower(): (rank, word) for rank, words in TEXTING.items() for word in words.split()}
    for name in NAMES:
        if name.lower() not in place or not written[name.lower()].islower():
            by_hand.setdefault(name.lower(), (6_000, name))
    for swear in sorted(swears & set(order)):
        by_hand[swear] = (SWEAR_RANK, swear)
    moved = {key: min(rank, place.get(key, rank)) for key, (rank, _) in by_hand.items()}
    ranked = [word for word in ranked if word.lower() not in by_hand]
    for key, (_, word) in sorted(by_hand.items(), key=lambda item: (-moved[item[0]], item[0])):
        ranked.insert(min(moved[key], len(ranked)), word)

    # A word on one key cannot be glided, and neither can a character that is on no key.
    ranked = [word for word in ranked if len(set(word.lower().replace("'", "").replace("-", ""))) > 1]
    assert len({word.lower() for word in ranked}) == len(ranked), "a word is listed twice"

    lines, line = [], ""
    for word in ranked:
        if line and len(line) + 1 + len(word) > 110:
            lines.append(line)
            line = ""
        line = f"{line} {word}" if line else word
    lines.append(line)
    body = "\n".join("    " + text for text in lines)
    head = OUTPUT.read_text().split("    static let wordCount")[0]
    OUTPUT.write_text(
        f'{head}    static let wordCount = {len(ranked)}\n\n    static let source = """\n    #0\n{body}\n    """\n}}\n'
    )
    print(f"{len(ranked)} words, {OUTPUT.stat().st_size} bytes")

    # The pairs that tell the most: common, and far commoner together than by chance.
    listed = {word.lower() for word in ranked} - swears
    openers = collections.Counter()
    for (previous, _), count in followed.items():
        openers[previous] += count
    pairs = []
    for (previous, word), count in followed.items():
        if count < 5 or word not in listed or (previous not in listed and previous not in ("i", "a")):
            continue
        if previous in TATOEBA_REGULARS or word in TATOEBA_REGULARS:
            continue
        gain = math.log(count / openers[previous] * spoken_total / spoken[word])
        if gain > 0.7:
            pairs.append((count * gain, previous, word, min(6, max(1, round(gain)))))
    pairs.sort(key=lambda pair: (-pair[0], pair[1], pair[2]))
    table = collections.defaultdict(list)
    for _, previous, word, gain in pairs[:PAIRS]:
        table[previous].append(f"{word}{gain}")
    lines = "\n".join(f"    {previous} {' '.join(table[previous])}" for previous in sorted(table))
    PAIRS_OUTPUT.write_text(f'''/// Which words follow which, for `YapGlideContext`: a word, then the words it makes likelier,
/// each with the natural logarithm of how many times likelier, rounded. Written by
/// `scripts/ios-glide-word-list.py` from Tatoeba's English sentences; see `NOTICE`.
enum YapGlideContextPairs {{
    static let wordCount = {len(table)}

    static let source = """
{lines}
    """
}}
''')
    print(f"{PAIRS} pairs after {len(table)} words, {PAIRS_OUTPUT.stat().st_size} bytes")


if __name__ == "__main__":
    if sys.argv[1:2] == ["books"]:
        books()
    elif sys.argv[1:2] == ["build"] and len(sys.argv) >= 3:
        words = int(sys.argv[sys.argv.index("--words") + 1]) if "--words" in sys.argv else 25_000
        build(Path(sys.argv[2]), words)
    else:
        sys.exit(__doc__)
