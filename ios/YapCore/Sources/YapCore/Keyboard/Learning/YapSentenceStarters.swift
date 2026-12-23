import Foundation

/// The sentences Sentence Mode knows before it knows its user, and the word lists it tells a
/// useful match from a chance one with. String literals, parsed once on first use. Nothing
/// here is learned from anyone.
enum YapSentenceStarters {
    /// Every sentence, best openers first.
    static let phrases: [YapSentencePhrase] = lines(source).compactMap { YapSentencePhrase($0) }

    /// How many of the first `phrases` are offered at the start of a sentence, where nothing
    /// typed says which one is wanted.
    static let openerCount = 12

    /// Words that say nothing about what comes next when they stand alone.
    static let functionWords = words("""
    a an the and or but so if then than that this these those it its it's is are was were be been am i i'm you he
    she we they me him her us them my your his our their of to in on at by for from with as up out not no do does
    did have has had will would can could should may might just very too also there here what who when where how why
    all some any one get got go going about into over
    """)

    /// What nobody ends a sentence on.
    static let danglingWords = words("a an the and or but so if my your our their his of to in at for from with by i i'm")

    /// A sentence begins again after one of these: "and let me know".
    static let connectors = words("and but so then or because also ok okay yes yeah no well plus")

    /// What a user is about to do something follows: "let's", "we should".
    static let actionCues = words("""
    let's lets should must i'll we'll i’ll gonna please will can could shall
    """)
    /// Only with the word before "to": "need to", and not "thanks to".
    static let actionCuesBeforeTo = words("""
    need needs want wants wanted going have has had trying try plan plans planning time ready remember about able got
    like supposed forget glad happy
    """)
    /// Between a cue and what is to be done: "can you", "should we".
    static let subjects = words("i you we they he she")
    static let topicCues = words("about regarding re discuss discussing")

    /// Said before the thing itself in what was heard, and not part of it.
    static let leads: [String] = lines("""
    we still need to
    we need to
    i need to
    you need to
    we have to
    i have to
    we should
    i should
    we want to
    i want to
    we're going to
    i'm going to
    we are going to
    i am going to
    remember to
    remind me to
    don't forget to
    do not forget to
    we decided to
    decided to
    agreed to
    we will
    i will
    we'll
    i'll
    let's
    let us
    let me
    please
    can you
    could you
    """)

    /// What a thing to do begins with. Without one, what was heard is a topic and not a plan:
    /// "let's" is not followed by "the roadmap".
    static let actionVerbs = words("""
    add approve arrange ask book bring build buy call cancel change check clean clear close confirm contact cook
    create cut decide deliver deploy discuss do draft drop email explain fill finalize find finish fix follow get give
    go grab hand help hire install invite join keep launch learn leave look make measure meet merge migrate move open
    order organize pack pay pick plan practice prepare present print publish pull push put read record reduce release
    remove rename renew reply rerun reschedule research reserve reset return review revisit rewrite run save schedule
    send set share ship show sign sort start stop submit switch sync take talk test text try turn update upgrade
    upload visit wait walk watch work wrap write
    """)

    private static func words(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static let source = """
    On my way in a few minutes
    Sounds good, see you then
    Thanks for letting me know
    Let me know what you think
    I'll get back to you soon
    Just checking in on this
    Are you free to talk later
    Can we push this to tomorrow
    Hope you're having a good day
    Running a few minutes late
    That works for me
    Let me check and get back to you

    On my way home now
    On my way over now
    I'm on my way, be there soon
    I'm running a few minutes late
    I'm almost there, just parking
    I'm heading out now
    I'm about to leave the house
    I'm stuck in traffic, sorry
    I'm just finishing up here
    I'm in a meeting, can I call you later
    I'm free after five today
    I'm not sure yet, I'll let you know
    I'm looking forward to it
    I'm so sorry about that
    I'm really excited about this
    I'm down for whatever works
    I'm good with either one
    I'm happy to help with that
    I'm going to grab some food
    I'm going to be a little late
    I'm working from home today
    I'm not feeling great today
    I'll be there in ten minutes
    I'll be there in a few minutes
    I'll be home around six
    I'll be out of the office tomorrow
    I'll let you know when I'm there
    I'll let you know as soon as I can
    I'll let you know how it goes
    I'll take a look at it today
    I'll take care of it
    I'll send it over in a bit
    I'll send you the details shortly
    I'll send you the link in a minute
    I'll call you when I get home
    I'll call you back in a few minutes
    I'll text you when I'm outside
    I'll pick it up on my way home
    I'll have it ready by the end of the day
    I'll try to make it work
    I'll see you tomorrow morning
    I'll follow up with them tomorrow
    I'll double check and confirm
    I will let you know by tomorrow
    I just got home from work
    I just got your message
    I just wanted to check in
    I just wanted to say thank you
    I just sent it over to you
    I just saw this, sorry for the delay
    I think that makes sense
    I think we should go with that
    I think that would be great
    I think I left it at home
    I think it looks really good
    I don't think that's going to work
    I don't know what happened
    I don't mind either way
    I can do it this afternoon
    I can be there by six
    I can pick you up on the way
    I can't make it tonight, sorry
    I can't wait to see you
    I can't find it anywhere
    I need to check my calendar first
    I need to finish this first
    I need a few more minutes
    I need your help with something
    I want to make sure we're on the same page
    I was thinking the same thing
    I was just about to text you
    I have a quick question for you
    I have a meeting in a few minutes
    I haven't had a chance to look yet
    I hope you feel better soon
    I hope it goes well today
    I hope to see you soon
    I appreciate your help with this
    I really appreciate it
    I completely forgot about that
    I agree with you on that
    I love that idea
    I love you so much
    I miss you too
    I got it, thank you
    I would love to join
    I'd love to see it
    I'd love to catch up soon
    I'd be happy to help
    I've been meaning to ask you
    I've been thinking about it
    I've attached the latest version
    I've got a few things to finish first
    Let me know if that works for you
    Let me know if you need anything
    Let me know if you have any questions
    Let me know when you're free
    Let me know when you get home
    Let me know when you're on your way
    Let me know how it goes
    Let me think about it
    Let me take a look at it
    Let me see what I can do
    Let me try it and see how it looks
    Let me look into it
    Let me finish this and I'll call you
    Let me double check the numbers
    Let's catch up later this week
    Let's meet at the usual place
    Let's talk about it tomorrow
    Let's do it this weekend
    Let's do dinner this week
    Let's go with the first option
    Let's go somewhere nearby
    Let's try it and see how it looks
    Let's grab coffee this week
    Let's plan on that for now
    Let's keep it simple for now
    Let's wait and see what happens
    Let's sync up in the morning
    Test it and see how it looks
    Try it and let me know what you think
    See you in a few minutes
    See you tomorrow morning
    See you there at seven
    See you soon, drive safe
    See you next week
    Talk to you later today
    Talk to you soon
    Thank you so much for your help
    Thank you for the quick reply
    Thank you for your time today
    Thank you for being so patient
    Thank you for sharing this
    Thanks so much for doing this
    Thanks for the heads up
    Thanks for the update
    Thanks for the invite
    Thanks for getting back to me
    Thanks for your help today
    Thanks in advance for your help
    Thanks again for everything
    Sorry for the late reply
    Sorry for the delay on this
    Sorry I missed your call
    Sorry to hear that, hope you feel better
    Sorry about the confusion
    Sounds like a great plan
    Sounds good to me
    That sounds like a great idea
    That sounds good to me
    That makes a lot of sense
    That would be really helpful
    That would be great, thank you
    That was so much fun
    That's a really good point
    That's exactly what I was thinking
    That's great to hear
    That's so nice of you
    That's fine with me
    No worries, take your time
    No worries at all
    No problem at all, happy to help
    Not a problem, see you then
    Happy birthday, hope you have a great day
    Happy to help anytime
    Hope you have a great weekend
    Hope your day is going well
    Hope everything is going well
    Have a great rest of your day
    Have a safe trip home
    Have a good night, talk tomorrow
    Good morning, how did you sleep
    Good luck today, you've got this
    Good to hear from you
    Great to see you today
    Great job on this one
    Looking forward to seeing you
    Looking forward to hearing from you
    Looking forward to working with you
    Just wanted to follow up on this
    Just let me know what works for you
    Just a quick reminder about tomorrow
    Just got out of a meeting
    Just give me a few minutes
    Can you send me the link
    Can you send me the address
    Can you send it over when you get a chance
    Can you take a look at this
    Can you call me when you get a chance
    Can you pick up some milk on the way home
    Can you help me with something
    Can you make it a little earlier
    Can we talk about it later
    Can we reschedule for next week
    Can we meet a little later
    Could you please send me the file
    Could you take a look when you have time
    Could you let me know by tomorrow
    Would you be able to join
    Would you like to grab lunch
    Would you mind taking a look
    Do you want to come over later
    Do you want to grab dinner tonight
    Do you want me to pick anything up
    Do you need anything from the store
    Do you have time for a quick call
    Do you have any plans this weekend
    Do you know what time it starts
    Do you know if they're open today
    Did you get my message
    Did you get a chance to look at it
    Did you get home okay
    Are you free this weekend
    Are you free for a quick call
    Are you still coming tonight
    Are you still up for dinner tonight
    Are we still on for tomorrow
    How was your day today
    How are you feeling today
    How are you doing today
    How did it go today
    How does tomorrow afternoon work
    How about we meet at noon
    What time works best for you
    What time are you getting there
    What time should I be there
    What are you up to tonight
    What are you doing this weekend
    What do you think about this
    What do you want for dinner
    Where do you want to meet
    Where are you right now
    When are you getting home
    When is a good time to talk
    We should catch up soon
    We should do this again soon
    We should be there around seven
    We need to talk about the schedule
    We need to figure out a time
    We're going to be a little late
    We're all set for tomorrow
    We can talk about it tomorrow
    We can figure it out later
    You can call me anytime
    You can leave it by the door
    You're welcome, anytime
    You're right about that
    It was great meeting you
    It was so good to see you
    It looks like it's going to rain
    It should be ready by tomorrow
    It might be easier to call
    It's been a long day
    It's been a while, how are you
    It's okay, don't worry about it
    It's up to you, I'm fine with either
    It doesn't matter to me
    Please let me know if anything changes
    Please let me know what works best
    Please find the attached file
    Please keep me posted on this
    Please take your time with it
    Don't worry about it
    Don't forget to bring your charger
    Give me a call when you can
    Give me a few minutes
    Got it, thanks for letting me know
    Keep me posted on how it goes
    Take care and talk soon
    Drive safe and text me when you're home
    """
}
