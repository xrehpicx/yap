// The emoji Yap Keyboard knows: every fully-qualified emoji of Unicode Emoji 15.0, in
// Unicode's own order. 15.0 and no later, because every iOS Yap runs on can draw all of
// it: an emoji added since would be an empty box on iOS 17.0.
//
// One line each: `emoji|t|Name|word,word|alias,alias`, where `t` marks one that takes a skin
// tone and the words are what people type for it.
// Names are from `emoji-test.txt` 15.0, aliases from the English annotations of CLDR 45
// with those already in the name left out. The words are Yap's own.
//
// The names and annotations are Unicode data files, used under this license:
//
// UNICODE LICENSE V3
//
// COPYRIGHT AND PERMISSION NOTICE
//
// Copyright © 1991-2026 Unicode, Inc.
//
// NOTICE TO USER: Carefully read the following legal agreement. BY
// DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
// SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
// TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
// DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.
//
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of data files and any associated documentation (the "Data Files") or
// software and any associated documentation (the "Software") to deal in the
// Data Files or Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, and/or sell
// copies of the Data Files or Software, and to permit persons to whom the
// Data Files or Software are furnished to do so, provided that either (a)
// this copyright and permission notice appear with all copies of the Data
// Files or Software, or (b) this copyright and permission notice appear in
// associated Documentation.
//
// THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
// KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
// THIRD PARTY RIGHTS.
//
// IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
// BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
// OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
// WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
// ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
// FILES OR SOFTWARE.
//
// Except as contained in this notice, the name of a copyright holder shall
// not be used in advertising or otherwise to promote the sale, use or other
// dealings in these Data Files or Software without prior written
// authorization of the copyright holder.

enum YapEmojiCatalogData {
    static let smileys = """
    😀||Grinning face|smile,happy,hi|grin
    😃||Grinning face with big eyes||mouth,open,smile
    😄||Grinning face with smiling eyes||eye,mouth,open,smile
    😁||Beaming face with smiling eyes||eye,grin,smile
    😆||Grinning squinting face|haha,xd|laugh,mouth,satisfied,smile
    😅||Grinning face with sweat|phew,nervous laugh,oops,my bad,yikes|cold,open,smile
    🤣||Rolling on the floor laughing|rofl,lmao,lol,haha,dying,hilarious|face,laugh,rotfl
    😂||Face with tears of joy|laugh,lol,lmao,haha,laughing,crying laughing,dying,lolol|tear
    🙂||Slightly smiling face|smiley|smile
    🙃||Upside-down face|upside down,sarcasm,this is fine|
    🫠||Melting face|melting,melt,im melting,cooked|disappear,dissolve,liquid
    😉||Winking face|wink|
    😊||Smiling face with smiling eyes|blushing,happy|blush,eye,smile
    😇||Smiling face with halo|innocent,angel|fantasy
    🥰||Smiling face with hearts|love,adore,love you,ily|crush,in love
    😍||Smiling face with heart-eyes|love,heart eyes,crush,obsessed|eye,smile
    🤩||Star-struck||eyes,face,grinning
    😘||Face blowing a kiss|kiss,love,love you,flirt|
    😗||Kissing face||kiss
    ☺️||Smiling face||outlined,relaxed,smile
    😚||Kissing face with closed eyes||eye,kiss
    😙||Kissing face with smiling eyes||eye,kiss,smile
    🥲||Smiling face with tear||grateful,proud,relieved,touched
    😋||Face savoring food|yum|delicious,savouring,smile
    😛||Face with tongue||
    😜||Winking face with tongue||eye,joke,wink
    🤪||Zany face||eye,goofy,large,small
    😝||Squinting face with tongue||eye,horrible,taste
    🤑||Money-mouth face|rich,money|
    🤗||Smiling face with open hands|hug,welcome,hugs|hugging
    🤭||Face with hand over mouth||whoops
    🫢||Face with open eyes and hand over mouth||amazement,awe,disbelief,embarrass,scared,surprise
    🫣||Face with peeking eye|peek|captivated,peep,stare
    🤫||Shushing face|shh,quiet|shush
    🤔||Thinking face|hmm,think,thinking,wonder,hmmm|
    🫡||Saluting face|salute,yes sir,respect|ok,sunny,troops,yes
    🤐||Zipper-mouth face|secret|zip
    🤨||Face with raised eyebrow|sus,skeptical,side eye|distrust,skeptic
    😐||Neutral face|meh,bruh|deadpan
    😑||Expressionless face|meh,bruh,seriously|inexpressive,unexpressive
    😶||Face without mouth||quiet,silent
    🫥||Dotted line face|ghosted,invisible|depressed,disappear,hide,introvert
    😶‍🌫️||Face in clouds||absentminded,face in the fog,head in clouds
    😏||Smirking face|smug,flirt,smooth|smirk
    😒||Unamused face|side eye,meh,unamused|unhappy
    🙄||Face with rolling eyes|eye roll,whatever,ugh,smh|eyeroll
    😬||Grimacing face|yikes,awkward,cringe,eek,oof|grimace
    😮‍💨||Face exhaling|phew,relief,exhale|gasp,groan,whisper,whistle
    🤥||Lying face|cap,capping,liar,lying|lie,pinocchio
    🫨||Shaking face||earthquake,shock,vibrate
    😌||Relieved face|relax,chill,vibes,calm|
    😔||Pensive face|sad|dejected
    😪||Sleepy face|tired|good night,sleep
    🤤||Drooling face|drool,hungry|
    😴||Sleeping face|zzz,tired,sleep,sleepy,gn,exhausted|good night
    😷||Face with medical mask|sick,mask|cold,doctor
    🤒||Face with thermometer|sick,fever|ill
    🤕||Face with head-bandage||hurt,injury
    🤢||Nauseated face|gross,sick,eww,ew,yuck|vomit
    🤮||Face vomiting|puke,vomit,gross,eww,ew,yuck|sick
    🤧||Sneezing face||gesundheit,sneeze
    🥵||Hot face|hot,sweating,overheated|feverish,heat stroke,red-faced
    🥶||Cold face|cold,freezing|blue-faced,frostbite,icicles
    🥴||Woozy face|drunk,tipsy|dizzy,intoxicated,uneven eyes,wavy mouth
    😵||Face with crossed-out eyes||dead,knocked out
    😵‍💫||Face with spiral eyes|drunk,hypnotized|dizzy,trouble,whoa
    🤯||Exploding head|mind blown,wow,mindblown,whoa,shook|shocked
    🤠||Cowboy hat face||cowgirl
    🥳||Partying face|party,birthday,celebrate,bday,happy birthday,hbd|celebration,hat,horn
    🥸||Disguised face||disguise,glasses,incognito,nose
    😎||Smiling face with sunglasses|cool,sunglasses,vibe,vibing,chill|bright,sun
    🤓||Nerd face|nerd,geek,nerdy,um actually|
    🧐||Face with monocle||stuffy
    😕||Confused face||meh
    🫤||Face with diagonal mouth||disappointed,meh,skeptical,unsure
    😟||Worried face||
    🙁||Slightly frowning face||frown
    ☹️||Frowning face||frown
    😮||Face with open mouth|wow,omg|sympathy
    😯||Hushed face||stunned,surprised
    😲||Astonished face|wow,omg|shocked,totally
    😳||Flushed face|embarrassed,flushed|dazed
    🥺||Pleading face|please,puppy eyes,begging,pls,plz,pleading,simp|mercy
    🥹||Face holding back tears||angry,cry,proud,resist,sad
    😦||Frowning face with open mouth||frown
    😧||Anguished face||
    😨||Fearful face||fear,scared
    😰||Anxious face with sweat||blue,cold,rushed
    😥||Sad but relieved face||disappointed,whew
    😢||Crying face|crying,sad,tear,cry,tears|
    😭||Loudly crying face|crying,sob,bawling,im crying|cry,sad,tear
    😱||Face screaming in fear|omg,scream,scared,shocked,oh my god|munch
    😖||Confounded face||
    😣||Persevering face||persevere
    😞||Disappointed face|sad|
    😓||Downcast face with sweat||cold
    😩||Weary face|ugh|tired
    😫||Tired face||
    🥱||Yawning face|tired,bored|yawn
    😤||Face with steam from nose|ugh,mad,hmph|triumph,won
    😡||Enraged face|mad,angry|pouting,rage,red
    😠||Angry face|mad,angry|anger
    🤬||Face with symbols on mouth|swearing,cursing,angry,mad,wtf|
    😈||Smiling face with horns|devil,naughty|fairy tale,fantasy,smile
    👿||Angry face with horns||demon,devil,fantasy,imp
    💀||Skull|dead,lol,im dead,cooked,bruh,ded|death,face,fairy tale,monster
    ☠️||Skull and crossbones|danger,poison|death,face,monster
    💩||Pile of poo|poop,crap,poo|dung,face,monster
    🤡||Clown face|clown,clowning,fool|
    👹||Ogre||creature,face,fairy tale,fantasy,monster
    👺||Goblin||creature,face,fairy tale,fantasy,monster
    👻||Ghost|boo,halloween,ghosted|creature,face,fairy tale,fantasy,monster
    👽||Alien|ufo|creature,extraterrestrial,face,fantasy
    👾||Alien monster||creature,extraterrestrial,face,ufo
    🤖||Robot|ai,chatgpt,bot|face,monster
    😺||Grinning cat||face,mouth,open,smile
    😸||Grinning cat with smiling eyes||eye,face,grin,smile
    😹||Cat with tears of joy||face,tear
    😻||Smiling cat with heart-eyes||eye,face,love,smile
    😼||Cat with wry smile||face,ironic
    😽||Kissing cat||eye,face,kiss
    🙀||Weary cat||face,oh,surprised
    😿||Crying cat||cry,face,sad,tear
    😾||Pouting cat||face
    🙈||See-no-evil monkey|see no evil,shy|face,forbidden
    🙉||Hear-no-evil monkey||face,forbidden
    🙊||Speak-no-evil monkey||face,forbidden
    💌||Love letter||heart,mail
    💘||Heart with arrow||cupid
    💝||Heart with ribbon||valentine
    💖||Sparkling heart||excited,sparkle
    💗||Growing heart||excited,nervous,pulse
    💓||Beating heart||heartbeat,pulsating
    💞||Revolving hearts||
    💕||Two hearts|hearts|love
    💟||Heart decoration||
    ❣️||Heart exclamation||mark,punctuation
    💔||Broken heart|heartbreak,breakup,heartbroken,sad heart|break
    ❤️‍🔥||Heart on fire||burn,love,lust,sacred heart
    ❤️‍🩹||Mending heart||healthier,improving,recovering,recuperating,well
    ❤️||Red heart|heart,love,ily,love you|
    🩷||Pink heart||cute,like,love
    🧡||Orange heart||
    💛||Yellow heart||
    💚||Green heart||
    💙||Blue heart||
    🩵||Light blue heart||cyan,teal
    💜||Purple heart||
    🤎||Brown heart||
    🖤||Black heart||evil,wicked
    🩶||Grey heart||gray,silver,slate
    🤍||White heart||
    💋||Kiss mark||lips
    💯||Hundred points|hundred,perfect,100,facts,real,no cap,100 percent|full,score
    💢||Anger symbol||angry,comic,mad
    💥||Collision|boom|comic
    💫||Dizzy||comic,star
    💦||Sweat droplets||comic,splashing
    💨||Dashing away|fart,gone|comic,dash,running
    🕳️||Hole||
    💬||Speech balloon|chat,message|bubble,comic,dialog
    👁️‍🗨️||Eye in speech bubble||balloon,witness
    🗨️||Left speech bubble||balloon,dialog
    🗯️||Right anger bubble||angry,balloon,mad
    💭||Thought balloon||bubble,comic
    💤||ZZZ|sleep,sleeping,sleepy,snooze|comic,good night
    """

    static let people = """
    👋|t|Waving hand|hi,hello,bye,wave,heyy,hey|
    🤚|t|Raised back of hand||backhand
    🖐️|t|Hand with fingers splayed|high five|finger
    ✋|t|Raised hand|high five,highfive|high 5
    🖖|t|Vulcan salute||finger,hand,spock
    🫱|t|Rightwards hand||right,rightward
    🫲|t|Leftwards hand||left,leftward
    🫳|t|Palm down hand||dismiss,drop,shoo
    🫴|t|Palm up hand||beckon,catch,come,offer
    🫷|t|Leftwards pushing hand||high five,leftward,push,refuse,stop,wait
    🫸|t|Rightwards pushing hand||high five,push,refuse,rightward,stop,wait
    👌|t|OK hand|ok,perfect,np,okay,sounds good|
    🤌|t|Pinched fingers|italian,chefs kiss,perfection|hand gesture,interrogation,sarcastic
    🤏|t|Pinching hand||small amount
    ✌️|t|Victory hand|peace|v
    🤞|t|Crossed fingers|good luck,fingers crossed,hopefully|cross,finger,hand,luck
    🫰|t|Hand with index finger and thumb crossed||expensive,heart,love,money,snap
    🤟|t|Love-you gesture|love you,ily|hand
    🤘|t|Sign of the horns|rock on,metal|finger,hand,rock-on
    🤙|t|Call me hand|call me,shaka|hang loose
    👈|t|Backhand index pointing left||finger,hand,point
    👉|t|Backhand index pointing right|this|finger,hand,point
    👆|t|Backhand index pointing up||finger,hand,point
    🖕|t|Middle finger||hand
    👇|t|Backhand index pointing down||finger,hand,point
    ☝️|t|Index pointing up||finger,hand,point
    🫵|t|Index pointing at the viewer||point,you
    👍|t|Thumbs up|+1,thumbsup,like,yes,ok,good,approve,yep,sounds good,bet,cool|hand,thumb
    👎|t|Thumbs down|-1,thumbsdown,dislike,no,bad,nope,boo|hand,thumb
    ✊|t|Raised fist|solidarity|clenched,hand,punch
    👊|t|Oncoming fist|fist bump,punch|clenched,hand
    🤛|t|Left-facing fist|fist bump|leftwards
    🤜|t|Right-facing fist|fist bump|rightwards
    👏|t|Clapping hands|clap,bravo,applause|hand
    🙌|t|Raising hands|hooray,praise,yay,lets go,hallelujah|celebration,gesture,hand,raised
    🫶|t|Heart hands|love,love you,ily|
    👐|t|Open hands||hand
    🤲|t|Palms up together||prayer
    🤝|t|Handshake|deal,agreement,gg,bet|hand,meeting,shake
    🙏|t|Folded hands|please,thank you,thanks,ty,pray,namaste,thank u,bless,pls,plz,tysm|ask,hand,high 5,high five
    ✍️|t|Writing hand|writing|write
    💅|t|Nail polish|slay,sassy,queen|care,cosmetics,manicure
    🤳|t|Selfie||camera,phone
    💪|t|Flexed biceps|strong,flex,gym,muscle,flexing,gains,workout,beast mode|comic
    🦾||Mechanical arm||accessibility,prosthetic
    🦿||Mechanical leg||accessibility,prosthetic
    🦵|t|Leg||kick,limb
    🦶|t|Foot||kick,stomp
    👂|t|Ear||body
    🦻|t|Ear with hearing aid||accessibility,hard of hearing
    👃|t|Nose||body
    🧠||Brain|smart,mind,big brain|intelligent
    🫀||Anatomical heart||cardiology,organ,pulse
    🫁||Lungs||breath,exhalation,inhalation,organ,respiration
    🦷||Tooth||dentist
    🦴||Bone||skeleton
    👀||Eyes|look,side eye,looking,sus,peek|eye,face
    👁️||Eye|watching|body
    👅||Tongue||body
    👄||Mouth||lips
    🫦||Biting lip||anxious,fear,flirting,nervous,uncomfortable,worried
    👶|t|Baby||young
    🧒|t|Child||gender-neutral,unspecified gender,young
    👦|t|Boy||young
    👧|t|Girl||virgo,young,zodiac
    🧑|t|Person||adult,gender-neutral,unspecified gender
    👱|t|Person: blond hair||blond-haired person
    👨|t|Man||adult
    🧔|t|Person: beard||
    🧔‍♂️|t|Man: beard||
    🧔‍♀️|t|Woman: beard||
    👨‍🦰|t|Man: red hair||adult
    👨‍🦱|t|Man: curly hair||adult
    👨‍🦳|t|Man: white hair||adult
    👨‍🦲|t|Man: bald||adult
    👩|t|Woman||adult
    👩‍🦰|t|Woman: red hair||adult
    🧑‍🦰|t|Person: red hair||adult,gender-neutral,unspecified gender
    👩‍🦱|t|Woman: curly hair||adult
    🧑‍🦱|t|Person: curly hair||adult,gender-neutral,unspecified gender
    👩‍🦳|t|Woman: white hair||adult
    🧑‍🦳|t|Person: white hair||adult,gender-neutral,unspecified gender
    👩‍🦲|t|Woman: bald||adult
    🧑‍🦲|t|Person: bald||adult,gender-neutral,unspecified gender
    👱‍♀️|t|Woman: blond hair||blond-haired woman,blonde
    👱‍♂️|t|Man: blond hair||blond-haired man
    🧓|t|Older person||adult,gender-neutral,old,unspecified gender
    👴|t|Old man||adult
    👵|t|Old woman||adult
    🙍|t|Person frowning||frown,gesture
    🙍‍♂️|t|Man frowning||gesture
    🙍‍♀️|t|Woman frowning||gesture
    🙎|t|Person pouting||gesture
    🙎‍♂️|t|Man pouting||gesture
    🙎‍♀️|t|Woman pouting||gesture
    🙅|t|Person gesturing NO|nope,no way|forbidden,gesture,hand,prohibited
    🙅‍♂️|t|Man gesturing NO||forbidden,gesture,hand,prohibited
    🙅‍♀️|t|Woman gesturing NO||forbidden,gesture,hand,prohibited
    🙆|t|Person gesturing OK||gesture,hand
    🙆‍♂️|t|Man gesturing OK||gesture,hand
    🙆‍♀️|t|Woman gesturing OK||gesture,hand
    💁|t|Person tipping hand||help,information,sassy
    💁‍♂️|t|Man tipping hand||sassy
    💁‍♀️|t|Woman tipping hand||sassy
    🙋|t|Person raising hand||gesture,happy,raised
    🙋‍♂️|t|Man raising hand||gesture
    🙋‍♀️|t|Woman raising hand||gesture
    🧏|t|Deaf person||accessibility,ear,hear
    🧏‍♂️|t|Deaf man||
    🧏‍♀️|t|Deaf woman||
    🙇|t|Person bowing|sorry,apologies,my bad|apology,bow,gesture
    🙇‍♂️|t|Man bowing||apology,favor,gesture,sorry
    🙇‍♀️|t|Woman bowing||apology,favor,gesture,sorry
    🤦|t|Person facepalming|facepalm,smh,ugh,bruh|disbelief,exasperation,face,palm
    🤦‍♂️|t|Man facepalming|facepalm|disbelief,exasperation
    🤦‍♀️|t|Woman facepalming|facepalm|disbelief,exasperation
    🤷|t|Person shrugging|shrug,idk,dunno,no idea,whatever|doubt,ignorance,indifference
    🤷‍♂️|t|Man shrugging|shrug,idk,dunno|doubt,ignorance,indifference
    🤷‍♀️|t|Woman shrugging|shrug,idk,dunno|doubt,ignorance,indifference
    🧑‍⚕️|t|Health worker||doctor,healthcare,nurse,therapist
    👨‍⚕️|t|Man health worker||doctor,healthcare,nurse,therapist
    👩‍⚕️|t|Woman health worker||doctor,healthcare,nurse,therapist
    🧑‍🎓|t|Student||graduate
    👨‍🎓|t|Man student||graduate
    👩‍🎓|t|Woman student||graduate
    🧑‍🏫|t|Teacher||instructor,lecturer,professor
    👨‍🏫|t|Man teacher||instructor,lecturer,professor
    👩‍🏫|t|Woman teacher||instructor,lecturer,professor
    🧑‍⚖️|t|Judge||justice,law,scales
    👨‍⚖️|t|Man judge||justice,law,scales
    👩‍⚖️|t|Woman judge||justice,law,scales
    🧑‍🌾|t|Farmer||gardener,rancher
    👨‍🌾|t|Man farmer||gardener,rancher
    👩‍🌾|t|Woman farmer||gardener,rancher
    🧑‍🍳|t|Cook|let him cook,cooking,chefs kiss|chef
    👨‍🍳|t|Man cook||chef
    👩‍🍳|t|Woman cook||chef
    🧑‍🔧|t|Mechanic||electrician,plumber,tradesperson
    👨‍🔧|t|Man mechanic||electrician,plumber,tradesperson
    👩‍🔧|t|Woman mechanic||electrician,plumber,tradesperson
    🧑‍🏭|t|Factory worker||assembly,industrial
    👨‍🏭|t|Man factory worker||assembly,industrial
    👩‍🏭|t|Woman factory worker||assembly,industrial
    🧑‍💼|t|Office worker||architect,business,manager,white-collar
    👨‍💼|t|Man office worker||architect,business,manager,white-collar
    👩‍💼|t|Woman office worker||architect,business,manager,white-collar
    🧑‍🔬|t|Scientist||biologist,chemist,engineer,physicist
    👨‍🔬|t|Man scientist||biologist,chemist,engineer,physicist
    👩‍🔬|t|Woman scientist||biologist,chemist,engineer,physicist
    🧑‍💻|t|Technologist||coder,developer,inventor,software
    👨‍💻|t|Man technologist||coder,developer,inventor,software
    👩‍💻|t|Woman technologist||coder,developer,inventor,software
    🧑‍🎤|t|Singer||actor,entertainer,rock,star
    👨‍🎤|t|Man singer||actor,entertainer,rock,star
    👩‍🎤|t|Woman singer||actor,entertainer,rock,star
    🧑‍🎨|t|Artist||palette
    👨‍🎨|t|Man artist||palette
    👩‍🎨|t|Woman artist||palette
    🧑‍✈️|t|Pilot||plane
    👨‍✈️|t|Man pilot||plane
    👩‍✈️|t|Woman pilot||plane
    🧑‍🚀|t|Astronaut||rocket
    👨‍🚀|t|Man astronaut||rocket
    👩‍🚀|t|Woman astronaut||rocket
    🧑‍🚒|t|Firefighter||fire,firetruck
    👨‍🚒|t|Man firefighter||firetruck
    👩‍🚒|t|Woman firefighter||firetruck
    👮|t|Police officer||cop
    👮‍♂️|t|Man police officer||cop
    👮‍♀️|t|Woman police officer||cop
    🕵️|t|Detective||sleuth,spy
    🕵️‍♂️|t|Man detective||sleuth,spy
    🕵️‍♀️|t|Woman detective||sleuth,spy
    💂|t|Guard||
    💂‍♂️|t|Man guard||
    💂‍♀️|t|Woman guard||
    🥷|t|Ninja||fighter,hidden,stealth
    👷|t|Construction worker||hat
    👷‍♂️|t|Man construction worker||
    👷‍♀️|t|Woman construction worker||
    🫅|t|Person with crown||monarch,noble,regal,royalty
    🤴|t|Prince||
    👸|t|Princess||fairy tale,fantasy
    👳|t|Person wearing turban||
    👳‍♂️|t|Man wearing turban||
    👳‍♀️|t|Woman wearing turban||
    👲|t|Person with skullcap||cap,gua pi mao,hat
    🧕|t|Woman with headscarf||hijab,mantilla,tichel
    🤵|t|Person in tuxedo||groom
    🤵‍♂️|t|Man in tuxedo||
    🤵‍♀️|t|Woman in tuxedo||
    👰|t|Person with veil||bride,wedding
    👰‍♂️|t|Man with veil||
    👰‍♀️|t|Woman with veil||
    🤰|t|Pregnant woman|pregnant,expecting|
    🫃|t|Pregnant man||belly,bloated,full
    🫄|t|Pregnant person||belly,bloated,full
    🤱|t|Breast-feeding||baby,nursing
    👩‍🍼|t|Woman feeding baby||nursing
    👨‍🍼|t|Man feeding baby||nursing
    🧑‍🍼|t|Person feeding baby||nursing
    👼|t|Baby angel||face,fairy tale,fantasy
    🎅|t|Santa Claus|xmas,santa|celebration,christmas,father
    🤶|t|Mrs. Claus||celebration,christmas,mother
    🧑‍🎄|t|Mx claus||christmas
    🦸|t|Superhero||good,hero,heroine,superpower
    🦸‍♂️|t|Man superhero||good,hero,superpower
    🦸‍♀️|t|Woman superhero||good,hero,heroine,superpower
    🦹|t|Supervillain||criminal,evil,superpower,villain
    🦹‍♂️|t|Man supervillain||criminal,evil,superpower,villain
    🦹‍♀️|t|Woman supervillain||criminal,evil,superpower,villain
    🧙|t|Mage||sorcerer,sorceress,witch,wizard
    🧙‍♂️|t|Man mage||sorcerer,wizard
    🧙‍♀️|t|Woman mage||sorceress,witch
    🧚|t|Fairy||oberon,puck,titania
    🧚‍♂️|t|Man fairy||oberon,puck
    🧚‍♀️|t|Woman fairy||titania
    🧛|t|Vampire||dracula,undead
    🧛‍♂️|t|Man vampire||dracula,undead
    🧛‍♀️|t|Woman vampire||undead
    🧜|t|Merperson||mermaid,merman,merwoman
    🧜‍♂️|t|Merman||triton
    🧜‍♀️|t|Mermaid||merwoman
    🧝|t|Elf||magical
    🧝‍♂️|t|Man elf||magical
    🧝‍♀️|t|Woman elf||magical
    🧞||Genie||djinn
    🧞‍♂️||Man genie||djinn
    🧞‍♀️||Woman genie||djinn
    🧟||Zombie||undead,walking dead
    🧟‍♂️||Man zombie||undead,walking dead
    🧟‍♀️||Woman zombie||undead,walking dead
    🧌||Troll||fairy tale,fantasy,monster
    💆|t|Person getting massage||face,salon
    💆‍♂️|t|Man getting massage||face
    💆‍♀️|t|Woman getting massage||face
    💇|t|Person getting haircut||barber,beauty,parlor
    💇‍♂️|t|Man getting haircut||
    💇‍♀️|t|Woman getting haircut||
    🚶|t|Person walking||hike,walk
    🚶‍♂️|t|Man walking||hike,walk
    🚶‍♀️|t|Woman walking||hike,walk
    🧍|t|Person standing|awkward|stand
    🧍‍♂️|t|Man standing||
    🧍‍♀️|t|Woman standing||
    🧎|t|Person kneeling||kneel
    🧎‍♂️|t|Man kneeling||
    🧎‍♀️|t|Woman kneeling||
    🧑‍🦯|t|Person with white cane||accessibility,blind
    👨‍🦯|t|Man with white cane||accessibility,blind
    👩‍🦯|t|Woman with white cane||accessibility,blind
    🧑‍🦼|t|Person in motorized wheelchair||accessibility
    👨‍🦼|t|Man in motorized wheelchair||accessibility
    👩‍🦼|t|Woman in motorized wheelchair||accessibility
    🧑‍🦽|t|Person in manual wheelchair||accessibility
    👨‍🦽|t|Man in manual wheelchair||accessibility
    👩‍🦽|t|Woman in manual wheelchair||accessibility
    🏃|t|Person running|run|marathon
    🏃‍♂️|t|Man running||marathon,racing
    🏃‍♀️|t|Woman running||marathon,racing
    💃|t|Woman dancing|dance,party|
    🕺|t|Man dancing|dance,party|
    🕴️|t|Person in suit levitating||business
    👯||People with bunny ears||bunny ear,dancer,partying
    👯‍♂️||Men with bunny ears||bunny ear,dancer,partying
    👯‍♀️||Women with bunny ears||bunny ear,dancer,partying
    🧖|t|Person in steamy room||sauna,steam room
    🧖‍♂️|t|Man in steamy room||sauna,steam room
    🧖‍♀️|t|Woman in steamy room||sauna,steam room
    🧗|t|Person climbing||climber
    🧗‍♂️|t|Man climbing||climber
    🧗‍♀️|t|Woman climbing||climber
    🤺||Person fencing||fencer,sword
    🏇|t|Horse racing||jockey,racehorse
    ⛷️||Skier||ski,snow
    🏂|t|Snowboarder||ski,snow,snowboard
    🏌️|t|Person golfing||ball,golf
    🏌️‍♂️|t|Man golfing||golf
    🏌️‍♀️|t|Woman golfing||golf
    🏄|t|Person surfing||
    🏄‍♂️|t|Man surfing||
    🏄‍♀️|t|Woman surfing||
    🚣|t|Person rowing boat||rowboat
    🚣‍♂️|t|Man rowing boat||rowboat
    🚣‍♀️|t|Woman rowing boat||rowboat
    🏊|t|Person swimming||swim
    🏊‍♂️|t|Man swimming||swim
    🏊‍♀️|t|Woman swimming||swim
    ⛹️|t|Person bouncing ball||
    ⛹️‍♂️|t|Man bouncing ball||
    ⛹️‍♀️|t|Woman bouncing ball||
    🏋️|t|Person lifting weights|gym,workout,lift|lifter,weight
    🏋️‍♂️|t|Man lifting weights||weight lifter
    🏋️‍♀️|t|Woman lifting weights||weight lifter
    🚴|t|Person biking||bicycle,cyclist
    🚴‍♂️|t|Man biking||bicycle,cyclist
    🚴‍♀️|t|Woman biking||bicycle,cyclist
    🚵|t|Person mountain biking||bicycle,bicyclist,bike,cyclist
    🚵‍♂️|t|Man mountain biking||bicycle,bike,cyclist
    🚵‍♀️|t|Woman mountain biking||bicycle,bike,cyclist
    🤸|t|Person cartwheeling||cartwheel,gymnastics
    🤸‍♂️|t|Man cartwheeling||cartwheel,gymnastics
    🤸‍♀️|t|Woman cartwheeling||cartwheel,gymnastics
    🤼||People wrestling||wrestle,wrestler
    🤼‍♂️||Men wrestling||wrestle
    🤼‍♀️||Women wrestling||wrestle
    🤽|t|Person playing water polo||
    🤽‍♂️|t|Man playing water polo||
    🤽‍♀️|t|Woman playing water polo||
    🤾|t|Person playing handball||ball
    🤾‍♂️|t|Man playing handball||
    🤾‍♀️|t|Woman playing handball||
    🤹|t|Person juggling||balance,juggle,multitask,skill
    🤹‍♂️|t|Man juggling||multitask
    🤹‍♀️|t|Woman juggling||multitask
    🧘|t|Person in lotus position||meditation,yoga
    🧘‍♂️|t|Man in lotus position||meditation,yoga
    🧘‍♀️|t|Woman in lotus position||meditation,yoga
    🛀|t|Person taking bath||bathtub
    🛌|t|Person in bed||good night,hotel,sleep
    🧑‍🤝‍🧑||People holding hands||couple,hand,hold,person
    👭|t|Women holding hands||couple,hand
    👫|t|Woman and man holding hands||couple,hand,hold
    👬|t|Men holding hands||couple,gemini,man,twins,zodiac
    💏|t|Kiss||couple
    👩‍❤️‍💋‍👨|t|Kiss: woman, man||couple
    👨‍❤️‍💋‍👨|t|Kiss: man, man||couple
    👩‍❤️‍💋‍👩|t|Kiss: woman, woman||couple
    💑|t|Couple with heart||love
    👩‍❤️‍👨|t|Couple with heart: woman, man||love
    👨‍❤️‍👨|t|Couple with heart: man, man||love
    👩‍❤️‍👩|t|Couple with heart: woman, woman||love
    👪||Family||
    👨‍👩‍👦||Family: man, woman, boy||
    👨‍👩‍👧||Family: man, woman, girl||
    👨‍👩‍👧‍👦||Family: man, woman, girl, boy||
    👨‍👩‍👦‍👦||Family: man, woman, boy, boy||
    👨‍👩‍👧‍👧||Family: man, woman, girl, girl||
    👨‍👨‍👦||Family: man, man, boy||
    👨‍👨‍👧||Family: man, man, girl||
    👨‍👨‍👧‍👦||Family: man, man, girl, boy||
    👨‍👨‍👦‍👦||Family: man, man, boy, boy||
    👨‍👨‍👧‍👧||Family: man, man, girl, girl||
    👩‍👩‍👦||Family: woman, woman, boy||
    👩‍👩‍👧||Family: woman, woman, girl||
    👩‍👩‍👧‍👦||Family: woman, woman, girl, boy||
    👩‍👩‍👦‍👦||Family: woman, woman, boy, boy||
    👩‍👩‍👧‍👧||Family: woman, woman, girl, girl||
    👨‍👦||Family: man, boy||
    👨‍👦‍👦||Family: man, boy, boy||
    👨‍👧||Family: man, girl||
    👨‍👧‍👦||Family: man, girl, boy||
    👨‍👧‍👧||Family: man, girl, girl||
    👩‍👦||Family: woman, boy||
    👩‍👦‍👦||Family: woman, boy, boy||
    👩‍👧||Family: woman, girl||
    👩‍👧‍👦||Family: woman, girl, boy||
    👩‍👧‍👧||Family: woman, girl, girl||
    🗣️||Speaking head||face,silhouette,speak
    👤||Bust in silhouette||
    👥||Busts in silhouette||bust
    🫂||People hugging|here for you|goodbye,hello,hug,thanks
    👣||Footprints||clothing,footprint,print
    """

    static let animals = """
    🐵||Monkey face||
    🐒||Monkey||
    🦍||Gorilla||
    🦧||Orangutan||ape
    🐶||Dog face|dog,puppy|pet
    🐕||Dog||pet
    🦮||Guide dog||accessibility,blind
    🐕‍🦺||Service dog||accessibility,assistance
    🐩||Poodle||dog
    🐺||Wolf||face
    🦊||Fox||face
    🦝||Raccoon||curious,sly
    🐱||Cat face|cat,kitten,kitty|pet
    🐈||Cat||pet
    🐈‍⬛||Black cat||unlucky
    🦁||Lion||face,leo,zodiac
    🐯||Tiger face||
    🐅||Tiger||
    🐆||Leopard||
    🐴||Horse face||
    🫎||Moose||animal,antlers,elk,mammal
    🫏||Donkey||animal,ass,burro,mammal,mule,stubborn
    🐎||Horse||equestrian,racehorse,racing
    🦄||Unicorn|magic|face
    🦓||Zebra||stripe
    🦌||Deer||
    🦬||Bison||buffalo,herd,wisent
    🐮||Cow face||
    🐂||Ox||bull,taurus,zodiac
    🐃||Water buffalo||
    🐄||Cow||
    🐷||Pig face||
    🐖||Pig||sow
    🐗||Boar||pig
    🐽||Pig nose||face
    🐏||Ram||aries,male,sheep,zodiac
    🐑||Ewe||female,sheep
    🐐||Goat|greatest of all time,the goat|capricorn,zodiac
    🐪||Camel||dromedary,hump
    🐫||Two-hump camel||bactrian
    🦙||Llama||alpaca,guanaco,vicuna,wool
    🦒||Giraffe||spots
    🐘||Elephant||
    🦣||Mammoth||extinction,large,tusk,woolly
    🦏||Rhinoceros||
    🦛||Hippopotamus||hippo
    🐭||Mouse face||
    🐁||Mouse||
    🐀||Rat||
    🐹||Hamster||face,pet
    🐰||Rabbit face||bunny,pet
    🐇||Rabbit||bunny,pet
    🐿️||Chipmunk||squirrel
    🦫||Beaver||dam
    🦔||Hedgehog||spiny
    🦇||Bat||vampire
    🐻||Bear||face
    🐻‍❄️||Polar bear||arctic,white
    🐨||Koala||face,marsupial
    🐼||Panda||face
    🦥||Sloth||lazy,slow
    🦦||Otter||fishing,playful
    🦨||Skunk||stink
    🦘||Kangaroo||joey,jump,marsupial
    🦡||Badger||honey badger,pester
    🐾||Paw prints||feet,print
    🦃||Turkey||bird
    🐔||Chicken||bird
    🐓||Rooster||bird
    🐣||Hatching chick||baby,bird
    🐤||Baby chick||bird
    🐥||Front-facing baby chick||bird
    🐦||Bird||
    🐧||Penguin||bird
    🕊️||Dove||bird,fly,peace
    🦅||Eagle||bird
    🦆||Duck||bird
    🦢||Swan||bird,cygnet,ugly duckling
    🦉||Owl||bird,wise
    🦤||Dodo||extinction,large,mauritius
    🪶||Feather||bird,flight,light,plumage
    🦩||Flamingo||flamboyant,tropical
    🦚||Peacock||bird,ostentatious,peahen,proud
    🦜||Parrot||bird,pirate,talk
    🪽||Wing||angelic,aviation,bird,flying,mythology
    🐦‍⬛||Black bird||crow,raven,rook
    🪿||Goose||bird,fowl,honk,silly
    🐸||Frog||face
    🐊||Crocodile||
    🐢||Turtle||terrapin,tortoise
    🦎||Lizard||reptile
    🐍||Snake||bearer,ophiuchus,serpent,zodiac
    🐲||Dragon face||fairy tale
    🐉||Dragon||fairy tale
    🦕||Sauropod||brachiosaurus,brontosaurus,diplodocus
    🦖||T-Rex||tyrannosaurus rex
    🐳||Spouting whale||face
    🐋||Whale||
    🐬||Dolphin||flipper
    🦭||Seal||sea lion
    🐟||Fish||pisces,zodiac
    🐠||Tropical fish||
    🐡||Blowfish||fish
    🦈||Shark||fish
    🐙||Octopus||
    🐚||Spiral shell||
    🪸||Coral||ocean,reef
    🪼||Jellyfish||burn,invertebrate,jelly,marine,ouch,stinger
    🐌||Snail||
    🦋||Butterfly||insect,pretty
    🐛||Bug||insect
    🐜||Ant||insect
    🐝||Honeybee||bee,insect
    🪲||Beetle||bug,insect
    🐞||Lady beetle||insect,ladybird,ladybug
    🦗||Cricket||grasshopper
    🪳||Cockroach||insect,pest,roach
    🕷️||Spider||insect
    🕸️||Spider web||
    🦂||Scorpion||scorpio,zodiac
    🦟||Mosquito||disease,fever,malaria,pest,virus
    🪰||Fly||disease,maggot,pest,rotting
    🪱||Worm||annelid,earthworm,parasite
    🦠||Microbe|covid,virus,germ|amoeba,bacteria
    💐||Bouquet|flowers|flower
    🌸||Cherry blossom|flower,sakura|
    💮||White flower||
    🪷||Lotus||buddhism,flower,hinduism,purity
    🏵️||Rosette||plant
    🌹||Rose|flower|
    🥀||Wilted flower|rip,heartbroken|
    🌺||Hibiscus||flower
    🌻||Sunflower||flower,sun
    🌼||Blossom||flower
    🌷||Tulip||flower
    🪻||Hyacinth||bluebonnet,flower,lavender,lupine,snapdragon
    🌱||Seedling||young
    🪴||Potted plant||boring,grow,house,nurturing,useless
    🌲||Evergreen tree||
    🌳||Deciduous tree||shedding
    🌴||Palm tree||
    🌵||Cactus||plant
    🌾||Sheaf of rice||ear,grain
    🌿||Herb||leaf
    ☘️||Shamrock||plant
    🍀||Four leaf clover|good luck|4
    🍁||Maple leaf||falling
    🍂||Fallen leaf||falling
    🍃||Leaf fluttering in wind||blow,flutter
    🪹||Empty nest||nesting
    🪺||Nest with eggs||nesting
    🍄||Mushroom||toadstool
    """

    static let food = """
    🍇||Grapes||fruit,grape
    🍈||Melon||fruit
    🍉||Watermelon||fruit
    🍊||Tangerine||fruit,orange
    🍋||Lemon||citrus,fruit
    🍌||Banana||fruit
    🍍||Pineapple||fruit
    🥭||Mango||fruit,tropical
    🍎||Red apple||fruit
    🍏||Green apple||fruit
    🍐||Pear||fruit
    🍑||Peach|butt|fruit
    🍒||Cherries||berries,cherry,fruit,red
    🍓||Strawberry||berry,fruit
    🫐||Blueberries||berry,bilberry,blue,blueberry
    🥝||Kiwi fruit||food
    🍅||Tomato||fruit,vegetable
    🫒||Olive||food
    🥥||Coconut||palm,pina colada
    🥑||Avocado||food,fruit
    🍆||Eggplant|aubergine|vegetable
    🥔||Potato||food,vegetable
    🥕||Carrot||food,vegetable
    🌽||Ear of corn||maize,maze
    🌶️||Hot pepper|hot,spicy|
    🫑||Bell pepper||capsicum,vegetable
    🥒||Cucumber||food,pickle,vegetable
    🥬||Leafy green||bok choy,cabbage,kale,lettuce
    🥦||Broccoli||wild cabbage
    🧄||Garlic||flavoring
    🧅||Onion||flavoring
    🥜||Peanuts||food,nut,peanut,vegetable
    🫘||Beans||food,kidney,legume
    🌰||Chestnut||plant
    🫚||Ginger root||beer,spice
    🫛||Pea pod||beans,edamame,legume,vegetable
    🍞||Bread||loaf
    🥐||Croissant||bread,breakfast,food,french,roll
    🥖||Baguette bread||food,french
    🫓||Flatbread||arepa,lavash,naan,pita
    🥨||Pretzel||twisted
    🥯||Bagel||bakery,breakfast,schmear
    🥞||Pancakes||breakfast,crepe,food,hotcake,pancake
    🧇||Waffle||breakfast,indecisive,iron
    🧀||Cheese wedge||
    🍖||Meat on bone||
    🍗||Poultry leg||bone,chicken,drumstick
    🥩||Cut of meat||chop,lambchop,porkchop,steak
    🥓||Bacon||breakfast,food,meat
    🍔||Hamburger|burger|
    🍟||French fries|fries|
    🍕||Pizza||cheese,slice
    🌭||Hot dog||frankfurter,hotdog,sausage
    🥪||Sandwich||bread
    🌮||Taco||mexican
    🌯||Burrito||mexican,wrap
    🫔||Tamale||mexican,wrapped
    🥙||Stuffed flatbread||falafel,food,gyro,kebab
    🧆||Falafel||chickpea,meatball
    🥚||Egg||breakfast,food
    🍳||Cooking|cooked,let him cook|breakfast,egg,frying,pan
    🥘||Shallow pan of food||casserole,paella
    🍲||Pot of food||stew
    🫕||Fondue||cheese,chocolate,melted,pot,swiss
    🥣||Bowl with spoon||breakfast,cereal,congee
    🥗||Green salad||food
    🍿||Popcorn||
    🧈||Butter||dairy
    🧂||Salt||condiment,shaker
    🥫||Canned food||can
    🍱||Bento box||
    🍘||Rice cracker||
    🍙||Rice ball||japanese
    🍚||Cooked rice||
    🍛||Curry rice||
    🍜||Steaming bowl|ramen,noodles|noodle
    🍝||Spaghetti||pasta
    🍠||Roasted sweet potato||
    🍢||Oden||kebab,seafood,skewer,stick
    🍣||Sushi||
    🍤||Fried shrimp||prawn,tempura
    🍥||Fish cake with swirl||pastry
    🥮||Moon cake||autumn,festival,yuebing
    🍡||Dango||dessert,japanese,skewer,stick,sweet
    🥟||Dumpling||empanada,gyoza,jiaozi,pierogi,potsticker
    🥠||Fortune cookie||prophecy
    🥡||Takeout box||oyster pail
    🦀||Crab||cancer,zodiac
    🦞||Lobster||bisque,claws,seafood
    🦐||Shrimp||food,shellfish,small
    🦑||Squid||food,molusc
    🦪||Oyster||diving,pearl
    🍦||Soft ice cream||dessert,icecream,sweet
    🍧||Shaved ice||dessert,sweet
    🍨||Ice cream||dessert,sweet
    🍩||Doughnut||breakfast,dessert,donut,sweet
    🍪||Cookie||dessert,sweet
    🎂||Birthday cake|cake,birthday,bday,happy birthday,hbd|celebration,dessert,pastry,sweet
    🍰||Shortcake||cake,dessert,pastry,slice,sweet
    🧁||Cupcake||bakery,sweet
    🥧||Pie||filling,pastry
    🍫||Chocolate bar||dessert,sweet
    🍬||Candy||dessert,sweet
    🍭||Lollipop||candy,dessert,sweet
    🍮||Custard||dessert,pudding,sweet
    🍯||Honey pot||honeypot,sweet
    🍼||Baby bottle||drink,milk
    🥛||Glass of milk||drink
    ☕||Hot beverage|coffee,tea,cafe,coffee break,latte,espresso,good morning|drink,steaming
    🫖||Teapot||drink,pot,tea
    🍵||Teacup without handle||beverage,cup,drink,tea
    🍶||Sake||bar,beverage,bottle,cup,drink
    🍾||Bottle with popping cork|celebrate,cheers,congrats|bar,drink
    🍷||Wine glass|wine|bar,beverage,drink
    🍸||Cocktail glass||bar,drink
    🍹||Tropical drink||bar
    🍺||Beer mug|beer,drink|bar
    🍻||Clinking beer mugs|cheers|bar,clink,drink,mug
    🥂||Clinking glasses|cheers,celebrate,toast,congrats|clink,drink,glass
    🥃||Tumbler glass||liquor,shot,whisky
    🫗||Pouring liquid||drink,empty,glass,spill
    🥤||Cup with straw||juice,soda
    🧋||Bubble tea||milk,pearl
    🧃||Beverage box||juice,straw,sweet
    🧉||Mate||drink
    🧊||Ice||cold,ice cube,iceberg
    🥢||Chopsticks||hashi
    🍽️||Fork and knife with plate||cooking
    🍴||Fork and knife||cooking,cutlery
    🥄||Spoon||tableware
    🔪||Kitchen knife||cooking,hocho,tool,weapon
    🫙||Jar||condiment,container,empty,sauce,store
    🏺||Amphora||aquarius,cooking,drink,jug,zodiac
    """

    static let activities = """
    🎃||Jack-o-lantern|halloween,pumpkin|celebration
    🎄||Christmas tree|xmas,christmas|celebration
    🎆||Fireworks||celebration
    🎇||Sparkler||celebration,fireworks,sparkle
    🧨||Firecracker||dynamite,explosive,fireworks
    ✨||Sparkles|sparkle,magic,shiny,new,vibe,vibes,slay,aesthetic|*,star
    🎈||Balloon|birthday,party,bday|celebration
    🎉||Party popper|party,tada,celebrate,congrats,congratulations,bday,happy birthday,woohoo,lets go,lfg|celebration
    🎊||Confetti ball|party,celebrate,congrats|celebration
    🎋||Tanabata tree||banner,celebration,japanese
    🎍||Pine decoration||bamboo,celebration,japanese
    🎎||Japanese dolls||celebration,doll,festival
    🎏||Carp streamer||celebration
    🎐||Wind chime||bell,celebration
    🎑||Moon viewing ceremony||celebration
    🧧||Red envelope||gift,good luck,hongbao,lai see,money
    🎀||Ribbon||celebration
    🎁||Wrapped gift|gift,present,birthday,bday|box,celebration
    🎗️||Reminder ribbon||celebration
    🎟️||Admission tickets||ticket
    🎫||Ticket||admission
    🎖️||Military medal||celebration
    🏆||Trophy|winner,win,champion,the goat|prize
    🏅||Sports medal||
    🥇||1st place medal|first,winner,gold|
    🥈||2nd place medal||second,silver
    🥉||3rd place medal||bronze,third
    ⚽||Soccer ball|football,soccer|
    ⚾||Baseball||ball
    🥎||Softball||ball,glove,underarm
    🏀||Basketball||ball,hoop
    🏐||Volleyball||ball,game
    🏈||American football|football|ball
    🏉||Rugby football||ball
    🎾||Tennis||ball,racquet
    🥏||Flying disc||ultimate
    🎳||Bowling||ball,game
    🏏||Cricket game||ball,bat
    🏑||Field hockey||ball,game,stick
    🏒||Ice hockey||game,puck,stick
    🥍||Lacrosse||ball,goal,stick
    🏓||Ping pong||ball,bat,game,paddle,table tennis
    🏸||Badminton||birdie,game,racquet,shuttlecock
    🥊||Boxing glove||
    🥋||Martial arts uniform||judo,karate,taekwondo
    🥅||Goal net||
    ⛳||Flag in hole||golf
    ⛸️||Ice skate||
    🎣||Fishing pole||fish
    🤿||Diving mask||scuba,snorkeling
    🎽||Running shirt||athletics,sash
    🎿||Skis||ski,snow
    🛷||Sled||sledge,sleigh
    🥌||Curling stone||game,rock
    🎯||Bullseye||dart,direct hit,game,hit,target
    🪀||Yo-yo||fluctuate,toy
    🪁||Kite||fly,soar
    🔫||Water pistol||gun,handgun,revolver,tool,weapon
    🎱||Pool 8 ball||billiard,eight,game
    🔮||Crystal ball||fairy tale,fantasy,fortune,tool
    🪄||Magic wand||witch,wizard
    🎮||Video game|gaming,gg|controller
    🕹️||Joystick||game,video game
    🎰||Slot machine||game
    🎲||Game die||dice
    🧩||Puzzle piece||clue,interlocking,jigsaw
    🧸||Teddy bear||plaything,plush,stuffed,toy
    🪅||Piñata||celebration,party
    🪩||Mirror ball||dance,disco,glitter,party
    🪆||Nesting dolls||doll,russia
    ♠️||Spade suit||card,game
    ♥️||Heart suit||card,game
    ♦️||Diamond suit||card,game
    ♣️||Club suit||card,game
    ♟️||Chess pawn||dupe,expendable
    🃏||Joker||card,game,wildcard
    🀄||Mahjong red dragon||game
    🎴||Flower playing cards||card,game,japanese
    🎭||Performing arts||art,mask,theater,theatre
    🖼️||Framed picture||art,frame,museum,painting
    🎨||Artist palette||art,museum,painting
    🧵||Thread||needle,sewing,spool,string
    🪡||Sewing needle||embroidery,stitches,sutures,tailoring
    🧶||Yarn||ball,crochet,knit
    🪢||Knot||rope,tangled,tie,twine,twist
    """

    static let travel = """
    🌍||Globe showing Europe-Africa|world,globe|earth
    🌎||Globe showing Americas|world,globe|earth
    🌏||Globe showing Asia-Australia|world,globe|earth
    🌐||Globe with meridians||earth,world
    🗺️||World map||
    🗾||Map of Japan||
    🧭||Compass||magnetic,navigation,orienteering
    🏔️||Snow-capped mountain||cold
    ⛰️||Mountain||
    🌋||Volcano||eruption,mountain
    🗻||Mount fuji||mountain
    🏕️||Camping||
    🏖️||Beach with umbrella|vacation,holiday,summer,beach day|
    🏜️||Desert||
    🏝️||Desert island||
    🏞️||National park||
    🏟️||Stadium||
    🏛️||Classical building||
    🏗️||Building construction||
    🧱||Brick||bricks,clay,mortar,wall
    🪨||Rock||boulder,heavy,solid,stone
    🪵||Wood||log,lumber,timber
    🛖||Hut||house,roundhouse,yurt
    🏘️||Houses||
    🏚️||Derelict house||
    🏠||House|home|
    🏡||House with garden||home
    🏢||Office building||
    🏣||Japanese post office||
    🏤||Post office||european
    🏥||Hospital||doctor,medicine
    🏦||Bank||building
    🏨||Hotel||building
    🏩||Love hotel||
    🏪||Convenience store||
    🏫||School||building
    🏬||Department store||
    🏭||Factory||building
    🏯||Japanese castle||
    🏰||Castle||european
    💒||Wedding||chapel,romance
    🗼||Tokyo tower||
    🗽||Statue of Liberty||
    ⛪||Church||christian,cross,religion
    🕌||Mosque||islam,muslim,religion
    🛕||Hindu temple||
    🕍||Synagogue||jew,jewish,religion,temple
    ⛩️||Shinto shrine||religion
    🕋||Kaaba||islam,muslim,religion
    ⛲||Fountain||
    ⛺||Tent||camping
    🌁||Foggy||fog
    🌃||Night with stars||star
    🏙️||Cityscape||city
    🌄||Sunrise over mountains||morning,mountain,sun
    🌅||Sunrise|good morning|morning,sun
    🌆||Cityscape at dusk||city,evening,landscape,sunset
    🌇||Sunset||dusk,sun
    🌉||Bridge at night||
    ♨️||Hot springs||hotsprings,steaming
    🎠||Carousel horse||
    🛝||Playground slide||amusement park,play,theme park
    🎡||Ferris wheel||amusement park,theme park
    🎢||Roller coaster||amusement park,theme park
    💈||Barber pole||haircut
    🎪||Circus tent||
    🚂||Locomotive||engine,railway,steam,train
    🚃||Railway car||electric,train,tram,trolleybus
    🚄||High-speed train||railway,shinkansen
    🚅||Bullet train||railway,shinkansen,speed
    🚆||Train||railway
    🚇||Metro||subway
    🚈||Light rail||railway
    🚉||Station||railway,train
    🚊||Tram||trolleybus
    🚝||Monorail||vehicle
    🚞||Mountain railway||car
    🚋||Tram car||trolleybus
    🚌||Bus||vehicle
    🚍||Oncoming bus||
    🚎||Trolleybus||bus,tram,trolley
    🚐||Minibus||bus
    🚑||Ambulance||vehicle
    🚒||Fire engine||truck
    🚓||Police car||patrol
    🚔||Oncoming police car||
    🚕||Taxi||vehicle
    🚖||Oncoming taxi||
    🚗||Automobile|car,drive|
    🚘||Oncoming automobile||car
    🚙||Sport utility vehicle||recreational
    🛻||Pickup truck||pick-up
    🚚||Delivery truck||
    🚛||Articulated lorry||semi,truck
    🚜||Tractor||vehicle
    🏎️||Racing car||
    🏍️||Motorcycle||racing
    🛵||Motor scooter||
    🦽||Manual wheelchair||accessibility
    🦼||Motorized wheelchair||accessibility
    🛺||Auto rickshaw||tuk tuk
    🚲||Bicycle||bike
    🛴||Kick scooter||
    🛹||Skateboard||board
    🛼||Roller skate||
    🚏||Bus stop||
    🛣️||Motorway||highway,road
    🛤️||Railway track||train
    🛢️||Oil drum||
    ⛽||Fuel pump||diesel,fuelpump,gas,station
    🛞||Wheel||circle,tire,turn
    🚨||Police car light||beacon,revolving
    🚥||Horizontal traffic light||signal
    🚦||Vertical traffic light||signal
    🛑||Stop sign|stop|octagonal
    🚧||Construction||barrier
    ⚓||Anchor||ship,tool
    🛟||Ring buoy||float,life preserver,life saver,rescue,safety
    ⛵||Sailboat||boat,resort,sea,yacht
    🛶||Canoe||boat
    🚤||Speedboat||boat
    🛳️||Passenger ship||
    ⛴️||Ferry||boat,passenger
    🛥️||Motor boat||motorboat
    🚢||Ship||boat,passenger
    ✈️||Airplane|plane,travel,flight|aeroplane
    🛩️||Small airplane||aeroplane
    🛫||Airplane departure||aeroplane,check-in,departures
    🛬||Airplane arrival||aeroplane,arrivals,arriving,landing
    🪂||Parachute||hang-glide,parasail,skydive
    💺||Seat||chair
    🚁||Helicopter||vehicle
    🚟||Suspension railway||
    🚠||Mountain cableway||cable,gondola
    🚡||Aerial tramway||cable,car,gondola
    🛰️||Satellite||space
    🚀||Rocket|launch,ship,ship it,to the moon,lets go,lfg|space
    🛸||Flying saucer||ufo
    🛎️||Bellhop bell||hotel
    🧳||Luggage||packing,travel
    ⌛||Hourglass done||sand,timer
    ⏳||Hourglass not done|waiting,time|sand,timer
    ⌚||Watch||clock
    ⏰||Alarm clock|alarm,time,snooze,wake up|
    ⏱️||Stopwatch||clock
    ⏲️||Timer clock||
    🕰️||Mantelpiece clock||
    🕛||Twelve o’clock||00,12,1200,clock
    🕧||Twelve-thirty||12,1230,clock
    🕐||One o’clock||00,1,100,clock
    🕜||One-thirty||1,130,clock
    🕑||Two o’clock||00,2,200,clock
    🕝||Two-thirty||2,230,clock
    🕒||Three o’clock||00,3,300,clock
    🕞||Three-thirty||3,330,clock
    🕓||Four o’clock||00,4,400,clock
    🕟||Four-thirty||4,430,clock
    🕔||Five o’clock||00,5,500,clock
    🕠||Five-thirty||5,530,clock
    🕕||Six o’clock||00,6,600,clock
    🕡||Six-thirty||6,630,clock
    🕖||Seven o’clock||00,7,700,clock
    🕢||Seven-thirty||7,730,clock
    🕗||Eight o’clock||00,8,800,clock
    🕣||Eight-thirty||8,830,clock
    🕘||Nine o’clock||00,9,900,clock
    🕤||Nine-thirty||9,930,clock
    🕙||Ten o’clock||00,10,1000,clock
    🕥||Ten-thirty||10,1030,clock
    🕚||Eleven o’clock||00,11,1100,clock
    🕦||Eleven-thirty||11,1130,clock
    🌑||New moon||dark
    🌒||Waxing crescent moon||
    🌓||First quarter moon||
    🌔||Waxing gibbous moon||
    🌕||Full moon||
    🌖||Waning gibbous moon||
    🌗||Last quarter moon||
    🌘||Waning crescent moon||
    🌙||Crescent moon|moon,good night,gn|
    🌚||New moon face||
    🌛||First quarter moon face|good night|
    🌜||Last quarter moon face||
    🌡️||Thermometer||weather
    ☀️||Sun|sunny,summer,good morning|bright,rays
    🌝||Full moon face||bright
    🌞||Sun with face|sun,good morning,gm,morning|bright
    🪐||Ringed planet||saturn,saturnine
    ⭐||Star|favorite|
    🌟||Glowing star|star|glittery,glow,shining,sparkle
    🌠||Shooting star||falling
    🌌||Milky way||space
    ☁️||Cloud||weather
    ⛅||Sun behind cloud||
    ⛈️||Cloud with lightning and rain||thunder
    🌤️||Sun behind small cloud||
    🌥️||Sun behind large cloud||
    🌦️||Sun behind rain cloud||
    🌧️||Cloud with rain|rainy|
    🌨️||Cloud with snow||cold
    🌩️||Cloud with lightning||
    🌪️||Tornado||cloud,whirlwind
    🌫️||Fog||cloud
    🌬️||Wind face||blow,cloud
    🌀||Cyclone||dizzy,hurricane,twister,typhoon
    🌈||Rainbow|pride|rain
    🌂||Closed umbrella||clothing,rain
    ☂️||Umbrella||clothing,rain
    ☔||Umbrella with rain drops||clothing,drop
    ⛱️||Umbrella on ground||rain,sun
    ⚡||High voltage||danger,electric,lightning,zap
    ❄️||Snowflake|snow,cold,winter|
    ☃️||Snowman||cold,snow
    ⛄||Snowman without snow|winter|cold
    ☄️||Comet||space
    🔥||Fire|lit,hot,flame,on fire,straight fire,spicy,heat|tool
    💧||Droplet|drip|cold,comic,drop,sweat
    🌊||Water wave||ocean
    """

    static let objects = """
    👓||Glasses||clothing,eye,eyeglasses,eyewear
    🕶️||Sunglasses|drip,cool|dark,eye,eyewear,glasses
    🥽||Goggles||eye protection,swimming,welding
    🥼||Lab coat||doctor,experiment,scientist
    🦺||Safety vest||emergency
    👔||Necktie||clothing,tie
    👕||T-shirt||clothing,tshirt
    👖||Jeans||clothing,pants,trousers
    🧣||Scarf||neck
    🧤||Gloves||hand
    🧥||Coat||jacket
    🧦||Socks||stocking
    👗||Dress||clothing
    👘||Kimono||clothing
    🥻||Sari||clothing,dress
    🩱||One-piece swimsuit||bathing suit
    🩲||Briefs||bathing suit,one-piece,swimsuit,underwear
    🩳||Shorts||bathing suit,pants,underwear
    👙||Bikini||clothing,swim
    👚||Woman’s clothes||clothing,woman
    🪭||Folding hand fan||cooling,dance,flutter,hot,shy
    👛||Purse||clothing,coin
    👜||Handbag||bag,clothing,purse
    👝||Clutch bag||clothing,pouch
    🛍️||Shopping bags||bag,hotel
    🎒||Backpack||bag,rucksack,satchel,school
    🩴||Thong sandal||beach sandals,sandals,thong sandals,thongs,zori
    👞||Man’s shoe||clothing,man
    👟||Running shoe||athletic,clothing,sneaker
    🥾||Hiking boot||backpacking,camping
    🥿||Flat shoe||ballet flat,slip-on,slipper
    👠||High-heeled shoe||clothing,heel,woman
    👡||Woman’s sandal||clothing,shoe,woman
    🩰||Ballet shoes||dance
    👢||Woman’s boot||clothing,shoe,woman
    🪮||Hair pick||afro,comb
    👑||Crown|king,queen,slay|clothing
    👒||Woman’s hat||clothing,woman
    🎩||Top hat||clothing,tophat
    🎓||Graduation cap|grad,graduation,congrats|celebration,clothing,hat
    🧢||Billed cap|cap,no cap,capping,lying|baseball cap
    🪖||Military helmet||army,soldier,warrior
    ⛑️||Rescue worker’s helmet||aid,cross,face,hat
    📿||Prayer beads||clothing,necklace,religion
    💄||Lipstick||cosmetics,makeup
    💍||Ring|engaged,marry,proposal,wedding|diamond
    💎||Gem stone||diamond,jewel
    🔇||Muted speaker||mute,quiet,silent
    🔈||Speaker low volume||soft
    🔉||Speaker medium volume||
    🔊||Speaker high volume||loud
    📢||Loudspeaker||loud,public address
    📣||Megaphone||cheering
    📯||Postal horn||post
    🔔||Bell||
    🔕||Bell with slash||forbidden,mute,quiet,silent
    🎼||Musical score||music
    🎵||Musical note|music,song|
    🎶||Musical notes|music|note
    🎙️||Studio microphone||mic,music
    🎚️||Level slider||music
    🎛️||Control knobs||music
    🎤||Microphone|mic,karaoke|
    🎧||Headphone|music,listening|earbud
    📻||Radio||video
    🎷||Saxophone||instrument,music,sax
    🪗||Accordion||concertina,squeeze box
    🎸||Guitar||instrument,music
    🎹||Musical keyboard||instrument,music,piano
    🎺||Trumpet||instrument,music
    🎻||Violin||instrument,music
    🪕||Banjo||music,stringed
    🥁||Drum||drumsticks,music
    🪘||Long drum||beat,conga,rhythm
    🪇||Maracas||instrument,music,percussion,rattle,shake
    🪈||Flute||fife,music,pipe,recorder,woodwind
    📱||Mobile phone|phone,iphone,cell|telephone
    📲||Mobile phone with arrow||cell,receive
    ☎️||Telephone||phone
    📞||Telephone receiver|phone,call|
    📟||Pager||
    📠||Fax machine||
    🔋||Battery||
    🪫||Low battery||electronic,low energy
    🔌||Electric plug||electricity
    💻||Laptop|computer,work,coding,mac|pc,personal
    🖥️||Desktop computer||
    🖨️||Printer||computer
    ⌨️||Keyboard|typing|computer
    🖱️||Computer mouse||
    🖲️||Trackball||computer
    💽||Computer disk||minidisk,optical
    💾||Floppy disk||computer
    💿||Optical disk||cd,computer
    📀||Dvd||blu-ray,computer,disk,optical
    🧮||Abacus||calculation
    🎥||Movie camera||cinema
    🎞️||Film frames||cinema,movie
    📽️||Film projector||cinema,movie,video
    🎬||Clapper board|movie,action|
    📺||Television||tv,video
    📷||Camera|photo|video
    📸||Camera with flash|photo|video
    📹||Video camera||
    📼||Videocassette||tape,vhs,video
    🔍||Magnifying glass tilted left|search,find|tool
    🔎||Magnifying glass tilted right||search,tool
    🕯️||Candle||light
    💡||Light bulb|idea|comic,electric
    🔦||Flashlight||electric,light,tool,torch
    🏮||Red paper lantern||bar,light
    🪔||Diya lamp||oil
    📔||Notebook with decorative cover||book,decorated
    📕||Closed book||
    📖||Open book||
    📗||Green book||
    📘||Blue book||
    📙||Orange book||
    📚||Books||book
    📓||Notebook||
    📒||Ledger||notebook
    📃||Page with curl||document
    📜||Scroll||paper
    📄||Page facing up||document
    📰||Newspaper||news,paper
    🗞️||Rolled-up newspaper||news,paper
    📑||Bookmark tabs||mark,marker
    🔖||Bookmark||mark
    🏷️||Label||
    💰||Money bag|money,rich,cash,payday|dollar,moneybag
    🪙||Coin|crypto,bitcoin|gold,metal,money,silver,treasure
    💴||Yen banknote||bill,currency,money,note
    💵||Dollar banknote|cash,money,payday,cash money|bill,currency,note
    💶||Euro banknote||bill,currency,money,note
    💷||Pound banknote||bill,currency,money,note
    💸||Money with wings|money,spend,spending,broke,expensive|banknote,bill,fly
    💳||Credit card||money
    🧾||Receipt||accounting,bookkeeping,evidence,proof
    💹||Chart increasing with yen||graph,growth,money
    ✉️||Envelope|email,mail,letter|
    📧||E-mail|email,mail|letter
    📨||Incoming envelope||e-mail,email,letter,receive
    📩||Envelope with arrow||e-mail,email,outgoing
    📤||Outbox tray||box,letter,mail,sent
    📥||Inbox tray||box,letter,mail,receive
    📦||Package||box,parcel
    📫||Closed mailbox with raised flag||mail,postbox
    📪||Closed mailbox with lowered flag||mail,postbox
    📬||Open mailbox with raised flag||mail,postbox
    📭||Open mailbox with lowered flag||mail,postbox
    📮||Postbox||mail,mailbox
    🗳️||Ballot box with ballot||
    ✏️||Pencil|edit,write|
    ✒️||Black nib||pen
    🖋️||Fountain pen||
    🖊️||Pen||ballpoint
    🖌️||Paintbrush||painting
    🖍️||Crayon||
    📝||Memo|note,notes,write|pencil
    💼||Briefcase||
    📁||File folder||
    📂||Open file folder||
    🗂️||Card index dividers||
    📅||Calendar|date,schedule|
    📆||Tear-off calendar||
    🗒️||Spiral notepad||note,pad
    🗓️||Spiral calendar||pad
    📇||Card index||rolodex
    📈||Chart increasing|growth,up,stonks,gains|graph,trend,upward
    📉||Chart decreasing|down,not stonks,losses|graph,trend
    📊||Bar chart|data,stats|graph
    📋||Clipboard||
    📌||Pushpin|pin,pinned|
    📍||Round pushpin|pin,location,map,here|
    📎||Paperclip|attachment|
    🖇️||Linked paperclips||link,paperclip
    📏||Straight ruler||straight edge
    📐||Triangular ruler||set,triangle
    ✂️||Scissors||cutting,tool
    🗃️||Card file box||
    🗄️||File cabinet||filing
    🗑️||Wastebasket|trash,delete,garbage|
    🔒||Locked|lock,private,secure,locked in|closed
    🔓||Unlocked||lock,open,unlock
    🔏||Locked with pen||ink,lock,nib,privacy
    🔐||Locked with key||closed,lock,secure
    🔑||Key|password,major key|lock
    🗝️||Old key||clue,lock
    🔨||Hammer||tool
    🪓||Axe||chop,hatchet,split,wood
    ⛏️||Pick||mining,tool
    ⚒️||Hammer and pick||tool
    🛠️||Hammer and wrench||spanner,tool
    🗡️||Dagger||knife,weapon
    ⚔️||Crossed swords||weapon
    💣||Bomb||comic
    🪃||Boomerang||rebound,repercussion
    🏹||Bow and arrow||archer,sagittarius,zodiac
    🛡️||Shield||weapon
    🪚||Carpentry saw||carpenter,lumber,tool
    🔧||Wrench||spanner,tool
    🪛||Screwdriver||screw,tool
    🔩||Nut and bolt||tool
    ⚙️||Gear||cog,cogwheel,tool
    🗜️||Clamp||compress,tool,vice
    ⚖️||Balance scale||justice,libra,zodiac
    🦯||White cane||accessibility,blind
    🔗||Link|url|
    ⛓️||Chains||chain
    🪝||Hook||catch,crook,curve,ensnare,selling point
    🧰||Toolbox||chest,mechanic,tool
    🧲||Magnet||attraction,horseshoe,magnetic
    🪜||Ladder||climb,rung,step
    ⚗️||Alembic||chemistry,tool
    🧪||Test tube||chemist,chemistry,experiment,lab,science
    🧫||Petri dish||bacteria,biologist,biology,culture,lab
    🧬||Dna||biologist,evolution,gene,genetics,life
    🔬||Microscope||science,tool
    🔭||Telescope||science,tool
    📡||Satellite antenna||dish
    💉||Syringe|vaccine|medicine,needle,shot,sick
    🩸||Drop of blood||bleed,blood donation,injury,medicine,menstruation
    💊||Pill||doctor,medicine,sick
    🩹||Adhesive bandage||
    🩼||Crutch||cane,disability,hurt,mobility aid,stick
    🩺||Stethoscope||doctor,heart,medicine
    🩻||X-ray||bones,doctor,medical,skeleton
    🚪||Door||
    🛗||Elevator||accessibility,hoist,lift
    🪞||Mirror||reflection,reflector,speculum
    🪟||Window||frame,fresh air,opening,transparent,view
    🛏️||Bed||hotel,sleep
    🛋️||Couch and lamp||hotel
    🪑||Chair||seat,sit
    🚽||Toilet||
    🪠||Plunger||force cup,plumber,suction,toilet
    🚿||Shower||water
    🛁||Bathtub||bath
    🪤||Mouse trap||bait,mousetrap,snare
    🪒||Razor||sharp,shave
    🧴||Lotion bottle||moisturizer,shampoo,sunscreen
    🧷||Safety pin||diaper,punk rock
    🧹||Broom||cleaning,sweeping,witch
    🧺||Basket||farming,laundry,picnic
    🧻||Roll of paper||paper towels,toilet paper
    🪣||Bucket||cask,pail,vat
    🧼||Soap||bar,bathing,cleaning,lather,soapdish
    🫧||Bubbles||burp,clean,soap,underwater
    🪥||Toothbrush||bathroom,brush,clean,dental,hygiene,teeth
    🧽||Sponge||absorbing,cleaning,porous
    🧯||Fire extinguisher||extinguish,quench
    🛒||Shopping cart||trolley
    🚬||Cigarette||smoking
    ⚰️||Coffin|rip|death
    🪦||Headstone|rip,dead|cemetery,grave,graveyard,tombstone
    ⚱️||Funeral urn||ashes,death
    🧿||Nazar amulet|evil eye|bead,charm,evil-eye,talisman
    🪬||Hamsa||amulet,fatima,hand,mary,miriam,protection
    🗿||Moai|bruh,stone face|face,moyai,statue
    🪧||Placard||demonstration,picket,protest,sign
    🪪||Identification card||credentials,id,license,security
    """

    static let symbols = """
    🏧||ATM sign||automated,bank,teller
    🚮||Litter in bin sign||
    🚰||Potable water||drinking
    ♿||Wheelchair symbol||access
    🚹||Men’s room||bathroom,lavatory,man,restroom,toilet,wc
    🚺||Women’s room||bathroom,lavatory,restroom,toilet,wc,woman
    🚻||Restroom||bathroom,lavatory,toilet,wc
    🚼||Baby symbol||changing
    🚾||Water closet||bathroom,lavatory,restroom,toilet,wc
    🛂||Passport control||
    🛃||Customs||
    🛄||Baggage claim||
    🛅||Left luggage||baggage,locker
    ⚠️||Warning|caution,alert,careful,heads up|
    🚸||Children crossing||child,pedestrian,traffic
    ⛔||No entry||forbidden,not,prohibited,traffic
    🚫||Prohibited|no,forbidden|entry,not
    🚳||No bicycles||bicycle,bike,forbidden,prohibited
    🚭||No smoking||forbidden,not,prohibited
    🚯||No littering||forbidden,litter,not,prohibited
    🚱||Non-potable water||non-drinking
    🚷||No pedestrians||forbidden,not,pedestrian,prohibited
    📵||No mobile phones||cell,forbidden,phone
    🔞||No one under eighteen||18,age restriction,prohibited,underage
    ☢️||Radioactive||sign
    ☣️||Biohazard||sign
    ⬆️||Up arrow||cardinal,direction,north
    ↗️||Up-right arrow||direction,intercardinal,northeast
    ➡️||Right arrow|next|cardinal,direction,east
    ↘️||Down-right arrow||direction,intercardinal,southeast
    ⬇️||Down arrow||cardinal,direction,south
    ↙️||Down-left arrow||direction,intercardinal,southwest
    ⬅️||Left arrow||cardinal,direction,west
    ↖️||Up-left arrow||direction,intercardinal,northwest
    ↕️||Up-down arrow||
    ↔️||Left-right arrow||
    ↩️||Right arrow curving left||
    ↪️||Left arrow curving right||
    ⤴️||Right arrow curving up||
    ⤵️||Right arrow curving down||
    🔃||Clockwise vertical arrows||arrow,reload
    🔄||Counterclockwise arrows button|refresh,sync|anticlockwise,arrow,withershins
    🔙||BACK arrow||
    🔚||END arrow||
    🔛||ON! arrow||mark,on!
    🔜||SOON arrow||
    🔝||TOP arrow||up
    🛐||Place of worship||religion
    ⚛️||Atom symbol||atheist
    🕉️||Om||hindu,religion
    ✡️||Star of David||jew,jewish,religion
    ☸️||Wheel of dharma||buddhist,religion
    ☯️||Yin yang||religion,tao,taoist
    ✝️||Latin cross||christian,religion
    ☦️||Orthodox cross||christian,religion
    ☪️||Star and crescent||islam,muslim,religion
    ☮️||Peace symbol||
    🕎||Menorah||candelabrum,candlestick,religion
    🔯||Dotted six-pointed star||fortune
    🪯||Khanda||religion,sikh
    ♈||Aries||ram,zodiac
    ♉||Taurus||bull,ox,zodiac
    ♊||Gemini||twins,zodiac
    ♋||Cancer||crab,zodiac
    ♌||Leo||lion,zodiac
    ♍||Virgo||zodiac
    ♎||Libra||balance,justice,scales,zodiac
    ♏||Scorpio||scorpion,scorpius,zodiac
    ♐||Sagittarius||archer,zodiac
    ♑||Capricorn||goat,zodiac
    ♒||Aquarius||bearer,water,zodiac
    ♓||Pisces||fish,zodiac
    ⛎||Ophiuchus||bearer,serpent,snake,zodiac
    🔀||Shuffle tracks button||arrow,crossed
    🔁||Repeat button||arrow,clockwise
    🔂||Repeat single button||arrow,clockwise,once
    ▶️||Play button||arrow,right,triangle
    ⏩||Fast-forward button||arrow,double
    ⏭️||Next track button||arrow,next scene,triangle
    ⏯️||Play or pause button||arrow,right,triangle
    ◀️||Reverse button||arrow,left,triangle
    ⏪||Fast reverse button||arrow,double,rewind
    ⏮️||Last track button||arrow,previous scene,previous track,triangle
    🔼||Upwards button||arrow
    ⏫||Fast up button||arrow,double
    🔽||Downwards button||arrow,down
    ⏬||Fast down button||arrow,double
    ⏸️||Pause button||bar,double,vertical
    ⏹️||Stop button||square
    ⏺️||Record button||circle
    ⏏️||Eject button||
    🎦||Cinema||camera,film,movie
    🔅||Dim button||brightness,low
    🔆||Bright button||brightness
    📶||Antenna bars||bar,cell,mobile,phone
    🛜||Wireless||computer,internet,network,wi-fi,wifi
    📳||Vibration mode||cell,mobile,phone,telephone
    📴||Mobile phone off||cell,telephone
    ♀️||Female sign||woman
    ♂️||Male sign||man
    ⚧️||Transgender symbol||
    ✖️||Multiply||cancel,multiplication,sign,x
    ➕||Plus|add|+,math,sign
    ➖||Minus||-,math,sign
    ➗||Divide||division,math,sign
    🟰||Heavy equals sign||equality,math
    ♾️||Infinity||forever,unbounded,universal
    ‼️||Double exclamation mark||!,!!,bangbang
    ⁉️||Exclamation question mark||!,!?,?,interrobang,punctuation
    ❓||Red question mark|question|?,punctuation
    ❔||White question mark||?,outlined,punctuation
    ❕||White exclamation mark||!,outlined,punctuation
    ❗||Red exclamation mark|important,exclamation|!,punctuation
    〰️||Wavy dash||punctuation
    💱||Currency exchange||bank,money
    💲||Heavy dollar sign||currency,money
    ⚕️||Medical symbol||aesculapius,medicine,staff
    ♻️||Recycling symbol|recycle|
    ⚜️||Fleur-de-lis||
    🔱||Trident emblem||anchor,ship,tool
    📛||Name badge||
    🔰||Japanese symbol for beginner||chevron,leaf
    ⭕||Hollow red circle||large,o
    ✅||Check mark button|done,check,yes,complete,yep,correct,approved|
    ☑️||Check box with check||
    ✔️||Check mark|done,yes|
    ❌||Cross mark|no,wrong,x,cancel,nope|multiplication,multiply
    ❎||Cross mark button||square,x
    ➰||Curly loop||curl
    ➿||Double curly loop||curl
    〽️||Part alternation mark||
    ✳️||Eight-spoked asterisk||*
    ✴️||Eight-pointed star||*
    ❇️||Sparkle||*
    ©️||Copyright||c
    ®️||Registered||r
    ™️||Trade mark||tm,trademark
    #️⃣||Keycap: #||
    *️⃣||Keycap: *||
    0️⃣||Keycap: 0||
    1️⃣||Keycap: 1||
    2️⃣||Keycap: 2||
    3️⃣||Keycap: 3||
    4️⃣||Keycap: 4||
    5️⃣||Keycap: 5||
    6️⃣||Keycap: 6||
    7️⃣||Keycap: 7||
    8️⃣||Keycap: 8||
    9️⃣||Keycap: 9||
    🔟||Keycap: 10||
    🔠||Input latin uppercase||abcd,letters
    🔡||Input latin lowercase||abcd,letters
    🔢||Input numbers||1234
    🔣||Input symbols||
    🔤||Input latin letters||abc,alphabet
    🅰️||A button (blood type)||
    🆎||AB button (blood type)||
    🅱️||B button (blood type)||
    🆑||CL button||
    🆒||COOL button||
    🆓||FREE button||
    ℹ️||Information||i
    🆔||ID button||identity
    Ⓜ️||Circled M||circle
    🆕||NEW button||
    🆖||NG button||
    🅾️||O button (blood type)||
    🆗||OK button|okay,okie|
    🅿️||P button||parking
    🆘||SOS button||help
    🆙||UP! button||mark,up!
    🆚||VS button||versus
    🈁||Japanese “here” button||katakana
    🈂️||Japanese “service charge” button||katakana
    🈷️||Japanese “monthly amount” button||ideograph
    🈶||Japanese “not free of charge” button||ideograph
    🈯||Japanese “reserved” button||ideograph
    🉐||Japanese “bargain” button||ideograph
    🈹||Japanese “discount” button||ideograph
    🈚||Japanese “free of charge” button||ideograph
    🈲||Japanese “prohibited” button||ideograph
    🉑||Japanese “acceptable” button||ideograph
    🈸||Japanese “application” button||ideograph
    🈴||Japanese “passing grade” button||ideograph
    🈳||Japanese “vacancy” button||ideograph
    ㊗️||Japanese “congratulations” button||ideograph
    ㊙️||Japanese “secret” button||ideograph
    🈺||Japanese “open for business” button||ideograph
    🈵||Japanese “no vacancy” button||ideograph
    🔴||Red circle||geometric
    🟠||Orange circle||
    🟡||Yellow circle||
    🟢||Green circle||
    🔵||Blue circle||geometric
    🟣||Purple circle||
    🟤||Brown circle||
    ⚫||Black circle||geometric
    ⚪||White circle||geometric
    🟥||Red square||
    🟧||Orange square||
    🟨||Yellow square||
    🟩||Green square||
    🟦||Blue square||
    🟪||Purple square||
    🟫||Brown square||
    ⬛||Black large square||geometric
    ⬜||White large square||geometric
    ◼️||Black medium square||geometric
    ◻️||White medium square||geometric
    ◾||Black medium-small square||geometric
    ◽||White medium-small square||geometric
    ▪️||Black small square||geometric
    ▫️||White small square||geometric
    🔶||Large orange diamond||geometric
    🔷||Large blue diamond||geometric
    🔸||Small orange diamond||geometric
    🔹||Small blue diamond||geometric
    🔺||Red triangle pointed up||geometric
    🔻||Red triangle pointed down||geometric
    💠||Diamond with a dot||comic,geometric,inside
    🔘||Radio button||geometric
    🔳||White square button||geometric,outlined
    🔲||Black square button||geometric
    """

    static let flags = """
    🏁||Chequered flag|finish,race|checkered,racing
    🚩||Triangular flag||post
    🎌||Crossed flags||celebration,cross,japanese
    🏴||Black flag||waving
    🏳️||White flag||waving
    🏳️‍🌈||Rainbow flag|pride,lgbt,gay,lgbtq|
    🏳️‍⚧️||Transgender flag|trans,pride|light blue,pink,white
    🏴‍☠️||Pirate flag|pirate|jolly roger,plunder,treasure
    🇦🇨||Flag: Ascension Island|ac|
    🇦🇩||Flag: Andorra|ad|
    🇦🇪||Flag: United Arab Emirates|ae|
    🇦🇫||Flag: Afghanistan|af|
    🇦🇬||Flag: Antigua & Barbuda|ag|
    🇦🇮||Flag: Anguilla|ai|
    🇦🇱||Flag: Albania|al|
    🇦🇲||Flag: Armenia|am|
    🇦🇴||Flag: Angola|ao|
    🇦🇶||Flag: Antarctica|aq|
    🇦🇷||Flag: Argentina|ar|
    🇦🇸||Flag: American Samoa|as|
    🇦🇹||Flag: Austria|at|
    🇦🇺||Flag: Australia|au|
    🇦🇼||Flag: Aruba|aw|
    🇦🇽||Flag: Åland Islands|ax|
    🇦🇿||Flag: Azerbaijan|az|
    🇧🇦||Flag: Bosnia & Herzegovina|ba|
    🇧🇧||Flag: Barbados|bb|
    🇧🇩||Flag: Bangladesh|bd|
    🇧🇪||Flag: Belgium|be|
    🇧🇫||Flag: Burkina Faso|bf|
    🇧🇬||Flag: Bulgaria|bg|
    🇧🇭||Flag: Bahrain|bh|
    🇧🇮||Flag: Burundi|bi|
    🇧🇯||Flag: Benin|bj|
    🇧🇱||Flag: St. Barthélemy|bl|
    🇧🇲||Flag: Bermuda|bm|
    🇧🇳||Flag: Brunei|bn|
    🇧🇴||Flag: Bolivia|bo|
    🇧🇶||Flag: Caribbean Netherlands|bq|
    🇧🇷||Flag: Brazil|br|
    🇧🇸||Flag: Bahamas|bs|
    🇧🇹||Flag: Bhutan|bt|
    🇧🇻||Flag: Bouvet Island|bv|
    🇧🇼||Flag: Botswana|bw|
    🇧🇾||Flag: Belarus|by|
    🇧🇿||Flag: Belize|bz|
    🇨🇦||Flag: Canada|ca|
    🇨🇨||Flag: Cocos (Keeling) Islands|cc|
    🇨🇩||Flag: Congo - Kinshasa|cd|
    🇨🇫||Flag: Central African Republic|cf|
    🇨🇬||Flag: Congo - Brazzaville|cg|
    🇨🇭||Flag: Switzerland|ch|
    🇨🇮||Flag: Côte d’Ivoire|ci|
    🇨🇰||Flag: Cook Islands|ck|
    🇨🇱||Flag: Chile|cl|
    🇨🇲||Flag: Cameroon|cm|
    🇨🇳||Flag: China|cn|
    🇨🇴||Flag: Colombia|co|
    🇨🇵||Flag: Clipperton Island|cp|
    🇨🇷||Flag: Costa Rica|cr|
    🇨🇺||Flag: Cuba|cu|
    🇨🇻||Flag: Cape Verde|cv|
    🇨🇼||Flag: Curaçao|cw|
    🇨🇽||Flag: Christmas Island|cx|
    🇨🇾||Flag: Cyprus|cy|
    🇨🇿||Flag: Czechia|cz|
    🇩🇪||Flag: Germany|de|
    🇩🇬||Flag: Diego Garcia|dg|
    🇩🇯||Flag: Djibouti|dj|
    🇩🇰||Flag: Denmark|dk|
    🇩🇲||Flag: Dominica|dm|
    🇩🇴||Flag: Dominican Republic|do|
    🇩🇿||Flag: Algeria|dz|
    🇪🇦||Flag: Ceuta & Melilla|ea|
    🇪🇨||Flag: Ecuador|ec|
    🇪🇪||Flag: Estonia|ee|
    🇪🇬||Flag: Egypt|eg|
    🇪🇭||Flag: Western Sahara|eh|
    🇪🇷||Flag: Eritrea|er|
    🇪🇸||Flag: Spain|es|
    🇪🇹||Flag: Ethiopia|et|
    🇪🇺||Flag: European Union|eu|
    🇫🇮||Flag: Finland|fi|
    🇫🇯||Flag: Fiji|fj|
    🇫🇰||Flag: Falkland Islands|fk|
    🇫🇲||Flag: Micronesia|fm|
    🇫🇴||Flag: Faroe Islands|fo|
    🇫🇷||Flag: France|fr|
    🇬🇦||Flag: Gabon|ga|
    🇬🇧||Flag: United Kingdom|gb,uk,britain,england|
    🇬🇩||Flag: Grenada|gd|
    🇬🇪||Flag: Georgia|ge|
    🇬🇫||Flag: French Guiana|gf|
    🇬🇬||Flag: Guernsey|gg|
    🇬🇭||Flag: Ghana|gh|
    🇬🇮||Flag: Gibraltar|gi|
    🇬🇱||Flag: Greenland|gl|
    🇬🇲||Flag: Gambia|gm|
    🇬🇳||Flag: Guinea|gn|
    🇬🇵||Flag: Guadeloupe|gp|
    🇬🇶||Flag: Equatorial Guinea|gq|
    🇬🇷||Flag: Greece|gr|
    🇬🇸||Flag: South Georgia & South Sandwich Islands|gs|
    🇬🇹||Flag: Guatemala|gt|
    🇬🇺||Flag: Guam|gu|
    🇬🇼||Flag: Guinea-Bissau|gw|
    🇬🇾||Flag: Guyana|gy|
    🇭🇰||Flag: Hong Kong SAR China|hk|
    🇭🇲||Flag: Heard & McDonald Islands|hm|
    🇭🇳||Flag: Honduras|hn|
    🇭🇷||Flag: Croatia|hr|
    🇭🇹||Flag: Haiti|ht|
    🇭🇺||Flag: Hungary|hu|
    🇮🇨||Flag: Canary Islands|ic|
    🇮🇩||Flag: Indonesia|id|
    🇮🇪||Flag: Ireland|ie|
    🇮🇱||Flag: Israel|il|
    🇮🇲||Flag: Isle of Man|im|
    🇮🇳||Flag: India|in|
    🇮🇴||Flag: British Indian Ocean Territory|io|
    🇮🇶||Flag: Iraq|iq|
    🇮🇷||Flag: Iran|ir|
    🇮🇸||Flag: Iceland|is|
    🇮🇹||Flag: Italy|it|
    🇯🇪||Flag: Jersey|je|
    🇯🇲||Flag: Jamaica|jm|
    🇯🇴||Flag: Jordan|jo|
    🇯🇵||Flag: Japan|jp|
    🇰🇪||Flag: Kenya|ke|
    🇰🇬||Flag: Kyrgyzstan|kg|
    🇰🇭||Flag: Cambodia|kh|
    🇰🇮||Flag: Kiribati|ki|
    🇰🇲||Flag: Comoros|km|
    🇰🇳||Flag: St. Kitts & Nevis|kn|
    🇰🇵||Flag: North Korea|kp|
    🇰🇷||Flag: South Korea|kr|
    🇰🇼||Flag: Kuwait|kw|
    🇰🇾||Flag: Cayman Islands|ky|
    🇰🇿||Flag: Kazakhstan|kz|
    🇱🇦||Flag: Laos|la|
    🇱🇧||Flag: Lebanon|lb|
    🇱🇨||Flag: St. Lucia|lc|
    🇱🇮||Flag: Liechtenstein|li|
    🇱🇰||Flag: Sri Lanka|lk|
    🇱🇷||Flag: Liberia|lr|
    🇱🇸||Flag: Lesotho|ls|
    🇱🇹||Flag: Lithuania|lt|
    🇱🇺||Flag: Luxembourg|lu|
    🇱🇻||Flag: Latvia|lv|
    🇱🇾||Flag: Libya|ly|
    🇲🇦||Flag: Morocco|ma|
    🇲🇨||Flag: Monaco|mc|
    🇲🇩||Flag: Moldova|md|
    🇲🇪||Flag: Montenegro|me|
    🇲🇫||Flag: St. Martin|mf|
    🇲🇬||Flag: Madagascar|mg|
    🇲🇭||Flag: Marshall Islands|mh|
    🇲🇰||Flag: North Macedonia|mk|
    🇲🇱||Flag: Mali|ml|
    🇲🇲||Flag: Myanmar (Burma)|mm|
    🇲🇳||Flag: Mongolia|mn|
    🇲🇴||Flag: Macao SAR China|mo|
    🇲🇵||Flag: Northern Mariana Islands|mp|
    🇲🇶||Flag: Martinique|mq|
    🇲🇷||Flag: Mauritania|mr|
    🇲🇸||Flag: Montserrat|ms|
    🇲🇹||Flag: Malta|mt|
    🇲🇺||Flag: Mauritius|mu|
    🇲🇻||Flag: Maldives|mv|
    🇲🇼||Flag: Malawi|mw|
    🇲🇽||Flag: Mexico|mx|
    🇲🇾||Flag: Malaysia|my|
    🇲🇿||Flag: Mozambique|mz|
    🇳🇦||Flag: Namibia|na|
    🇳🇨||Flag: New Caledonia|nc|
    🇳🇪||Flag: Niger|ne|
    🇳🇫||Flag: Norfolk Island|nf|
    🇳🇬||Flag: Nigeria|ng|
    🇳🇮||Flag: Nicaragua|ni|
    🇳🇱||Flag: Netherlands|nl|
    🇳🇴||Flag: Norway|no|
    🇳🇵||Flag: Nepal|np|
    🇳🇷||Flag: Nauru|nr|
    🇳🇺||Flag: Niue|nu|
    🇳🇿||Flag: New Zealand|nz|
    🇴🇲||Flag: Oman|om|
    🇵🇦||Flag: Panama|pa|
    🇵🇪||Flag: Peru|pe|
    🇵🇫||Flag: French Polynesia|pf|
    🇵🇬||Flag: Papua New Guinea|pg|
    🇵🇭||Flag: Philippines|ph|
    🇵🇰||Flag: Pakistan|pk|
    🇵🇱||Flag: Poland|pl|
    🇵🇲||Flag: St. Pierre & Miquelon|pm|
    🇵🇳||Flag: Pitcairn Islands|pn|
    🇵🇷||Flag: Puerto Rico|pr|
    🇵🇸||Flag: Palestinian Territories|ps|
    🇵🇹||Flag: Portugal|pt|
    🇵🇼||Flag: Palau|pw|
    🇵🇾||Flag: Paraguay|py|
    🇶🇦||Flag: Qatar|qa|
    🇷🇪||Flag: Réunion|re|
    🇷🇴||Flag: Romania|ro|
    🇷🇸||Flag: Serbia|rs|
    🇷🇺||Flag: Russia|ru|
    🇷🇼||Flag: Rwanda|rw|
    🇸🇦||Flag: Saudi Arabia|sa|
    🇸🇧||Flag: Solomon Islands|sb|
    🇸🇨||Flag: Seychelles|sc|
    🇸🇩||Flag: Sudan|sd|
    🇸🇪||Flag: Sweden|se|
    🇸🇬||Flag: Singapore|sg|
    🇸🇭||Flag: St. Helena|sh|
    🇸🇮||Flag: Slovenia|si|
    🇸🇯||Flag: Svalbard & Jan Mayen|sj|
    🇸🇰||Flag: Slovakia|sk|
    🇸🇱||Flag: Sierra Leone|sl|
    🇸🇲||Flag: San Marino|sm|
    🇸🇳||Flag: Senegal|sn|
    🇸🇴||Flag: Somalia|so|
    🇸🇷||Flag: Suriname|sr|
    🇸🇸||Flag: South Sudan|ss|
    🇸🇹||Flag: São Tomé & Príncipe|st|
    🇸🇻||Flag: El Salvador|sv|
    🇸🇽||Flag: Sint Maarten|sx|
    🇸🇾||Flag: Syria|sy|
    🇸🇿||Flag: Eswatini|sz|
    🇹🇦||Flag: Tristan da Cunha|ta|
    🇹🇨||Flag: Turks & Caicos Islands|tc|
    🇹🇩||Flag: Chad|td|
    🇹🇫||Flag: French Southern Territories|tf|
    🇹🇬||Flag: Togo|tg|
    🇹🇭||Flag: Thailand|th|
    🇹🇯||Flag: Tajikistan|tj|
    🇹🇰||Flag: Tokelau|tk|
    🇹🇱||Flag: Timor-Leste|tl|
    🇹🇲||Flag: Turkmenistan|tm|
    🇹🇳||Flag: Tunisia|tn|
    🇹🇴||Flag: Tonga|to|
    🇹🇷||Flag: Turkey|tr|flag turkiye
    🇹🇹||Flag: Trinidad & Tobago|tt|
    🇹🇻||Flag: Tuvalu|tv|
    🇹🇼||Flag: Taiwan|tw|
    🇹🇿||Flag: Tanzania|tz|
    🇺🇦||Flag: Ukraine|ua|
    🇺🇬||Flag: Uganda|ug|
    🇺🇲||Flag: U.S. Outlying Islands|um|
    🇺🇳||Flag: United Nations|un|
    🇺🇸||Flag: United States|us,usa,america|
    🇺🇾||Flag: Uruguay|uy|
    🇺🇿||Flag: Uzbekistan|uz|
    🇻🇦||Flag: Vatican City|va|
    🇻🇨||Flag: St. Vincent & Grenadines|vc|
    🇻🇪||Flag: Venezuela|ve|
    🇻🇬||Flag: British Virgin Islands|vg|
    🇻🇮||Flag: U.S. Virgin Islands|vi|
    🇻🇳||Flag: Vietnam|vn|
    🇻🇺||Flag: Vanuatu|vu|
    🇼🇫||Flag: Wallis & Futuna|wf|
    🇼🇸||Flag: Samoa|ws|
    🇽🇰||Flag: Kosovo|xk|
    🇾🇪||Flag: Yemen|ye|
    🇾🇹||Flag: Mayotte|yt|
    🇿🇦||Flag: South Africa|za|
    🇿🇲||Flag: Zambia|zm|
    🇿🇼||Flag: Zimbabwe|zw|
    🏴󠁧󠁢󠁥󠁮󠁧󠁿||Flag: England||
    🏴󠁧󠁢󠁳󠁣󠁴󠁿||Flag: Scotland||
    🏴󠁧󠁢󠁷󠁬󠁳󠁿||Flag: Wales||
    """
}
