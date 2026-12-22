/// Which words follow which, for `YapGlideContext`: a word, then the words it makes likelier,
/// each with the natural logarithm of how many times likelier, rounded. Written by
/// `scripts/ios-glide-word-list.py` from Tatoeba's English sentences; see `NOTICE`.
enum YapGlideContextPairs {
    static let wordCount = 1328

    static let source = """
    a lot4 good3 little3 few4 new3 very2 bit3 long3 big3 great3 small3 bad2 man2 couple3 while2 large3 week2 book2 child3 nice3 chance3 doctor3 friend2 huge3 car2 beautiful2 job2 woman2 mistake3 single3 picture3 problem2 minute3 letter3 moment3 walk2 dog2 second3 cup3 real3 kid3 day1 word2 taxi3 cat2 year2 teacher2 thing2 piece3 month2 secret3 pretty2 glass3 girl2 gift3 terrible3 better1 hurry3 gun3 lawyer3 member3 wonderful3 cold2 different2 strange2 message3 bath3 strong2 shower3 pair3 tree2 knife3 fool3 short2 bunch4 house1 baby2 person2 drink2 movie2 student2 black2 hundred3 canadian3 lie2 native3 ride3 break2 joke3 question2 serious2 place2 horse2 major3 bottle3 date2 high2 group2 party1 teenager4 hard1 boy2 nap3 headache3 famous2 special2 fight2 dream2 ticket3 trip2 solution3 thousand3 foreign2 bicycle2 professional3 hole3 red2 favor3 white2 computer2 sandwich3 deep2 crush3 ghost3 complete3 quick3 whole2 list2 young2 present2 sudden3 stranger3 fire2 girlfriend2 bird2 liar3 lovely3 waste2 blue2 hotel2 surprise2 pity3 picnic3 certain2 private3 local2 copy3 simple2 song2 language1 difficult2 restaurant2 truck2 mess3 rock3 hat2 smile2 note3 map3 total3 sentence2 number2 possibility3 seat2 key2 perfect2 matter2 coward4 million2 pen2 way1 sense2 traffic2 cigarette3 full2 tough2 human2 choice2 crime2 genius3 bus1 beer2 cab3 decision2 meeting1 divorce3 video2 game2 half2 vegetarian3 box2 story1 look1 dozen3 family1 slight4 nurse3 policeman3 pet3 pencil3 popular2 diet3 result2 common2 fan3 heavy2 bank2 speech2 variety3 bike2
    ability to3
    able to3
    about it2 that1 what2 this2 the1 his2 her2 him2 your2 three3 thirty3 how1 me1 them2 something2 their2 my1 anything2
    above all4 the2
    absent from5
    absolutely nothing5 no4
    academic writing6
    access to3
    accident happened6
    accompanied by5
    according to3
    account of3
    accused of4
    accustomed to3
    acquainted with5
    across the3
    act like4
    acted like4
    acting like4
    addicted to3
    admit that3
    admitted that3 he3 she3
    advantage of4
    advised him4
    affair with5
    affected by5
    afford to3
    afraid of3 to2 that2
    after the1 school4 all3 dinner4 dark5 lunch4 tomorrow3 midnight6 his2 work3
    again tomorrow5
    against the2
    age of3 as4
    agree with4 to2
    agreed to3
    agrees with5
    ahead of4 and3
    air conditioner6 conditioning6
    alarm clock6
    alberto was3
    all the2 day4 of2 over3 night3 right3 these3 afternoon4 this1 his1 my1 morning3 those3 kinds5 sorts6 week3 about1 alone3
    allergic to3
    allow me3
    allowed to3
    almost every5 never4 always4 all3
    alone in3
    along with4 the2 well4
    already told3 knows4 been3 done4 left4 know2 decided4 gone4 knew3 eaten5
    always been3 wanted3 wore5 be1 wears5
    am not3 going3 very2
    among the2
    amount of4
    amused by6
    amusement park6
    an hour6 old4 accident4 important4 idiot6 apple5 excellent5 eye4 interesting4 appointment5 expert5 umbrella5 adult5 affair5 american4 amazing5 end3 apartment4 answer3 argument5 artist5 easy3 example5 expensive4 egg5 emergency5 ambulance5 email5 opportunity4 animal4 extra5 orange5 explanation5 extremely4 angel5 honest4 international4 actor5 empty4 ancient4 art4 open3 ordinary5 effort4 awful5 engineer5 island4 apology5 independent5
    and then3 started2 left1 see1 mira4 went1 other1 put1
    angry with4 at4
    another chance5 way3 one3
    any more4 longer5 other4 idea4 of2 chance4 money3 help3 time2 problems4 questions4 further5 fun4 sense4 better3 trouble4 friends3 way2 reason4
    anybody else6 who3
    anyone else6 who4 can2
    anything about4 else5 to1 wrong4 like2 for2
    anytime soon6
    anywhere else6
    apart from5
    apartment building6
    apologize to3 for4
    apologized for4 to3
    appears to3
    apple pie6
    applied for4
    apply for4
    appreciate your4
    approve of4
    are you2 not2 going2 still2 very2 both3 many2 there1 we1 all1 no1 so1 these2 getting2 too2 planning2 always2 they1 some1 more1 looking2 those2 coming2
    area of3
    aren't you3 they3 going3 as2
    argue with4
    argued with4
    arguing with4
    around the2 here4
    arrested for3
    arrive at4
    arrived at4 in2
    artificial intelligence6
    as well4 soon4 much3 possible4 he1 long3 if2 far4 fast4 you1 they1 an2 many2 she1 tall4 it1 usual4 though3 often2 good2 we1 busy3 quickly3 old2 rich3
    ashamed of4
    ask him3 you2 me2 for2 her3 them3
    asked me3 him3 for2 her2 them3 if2 us2
    asking for3 questions6 me3
    associated with5
    assume that3
    assumed that3
    at the2 home4 least5 all3 night4 school3 once4 work3 first3 me1 this1 his1 her1 six4 him1 last2 doing2 each2 noon4 my1 seven4 today's4 eight4 nine4 any2 your1 midnight4
    ate lunch5
    atlantic ocean6
    attacked by5
    attempt to3
    attempted to3
    attend the2
    attention to3
    attracted to3
    aware of4 that3
    away from5 with3
    back to2 home4 in2 from3 on2 into3 then4 soon4 here2 door3 at2
    bad mood6 idea5 news5 weather5 luck6 for2 habits6
    bank account6
    based on5
    basketball team6 player6
    bathing suit6
    be able4 here3 late3 careful4 done3 doing2 there2 happy3 allowed4 back2 very2 permitted5 willing4 in1 so2 ready3 required4 more2 afraid3 interested3 easy3 ok3 punished4 better2 busy3 difficult3 quiet3 seen2 safe3 fired3 alone2 surprised3 home2 at1 honest4 as1 coming2 angry3 hard2 dangerous3 nice2 fine3 true2 aware3 glad2 arrested3 too1 finished2 mad3 held3 possible2 an1 staying3 trusted4 taken3 proud3 patient3 leaving3 forgiven4 tempted4 nervous3 upset3 sure1 fun2
    beautiful woman5 girl5
    became an3
    because of3 he2 they2 it2 she2 it's2
    become an3
    bed early6
    been waiting4 able3 working4 doing3 here2 living4 trying3 told2 arrested4 very2 looking3 there2 in1 studying4 married3 sick3 drinking4 asked2 busy3 raining4 having3 thinking3
    before he2 you1 the1 yesterday4 we2 breakfast5
    began to3
    beginning to3 of3
    behind the2 him3 bars6
    being sarcastic6 followed5 so3 late4
    believe that2 in2 it2 what2
    believed that2
    believes in3 that3
    belly button6
    belong to3
    belongs to3
    best friend6 way4 friends4 to1 thing4
    better than5 at2 if3 not2 today3
    between the2 us3 them3
    big deal6 mistake5
    bigger than6
    billions of4
    billy goat6
    birthday party6 present6
    bit of3 more4 longer5
    bitten by6
    blood pressure6
    blue eyes6
    body was3
    book is2 about3
    books are3 in2
    born in4
    borrow your4 her4
    both of2 sides6
    bottle of4
    bottom of4
    bought some4 this2
    box of3
    break up4
    bring me3
    broke up4 into4 down5 out3 the2 his3
    brother is2
    brought up3
    bumped into6
    bunch of4
    burned down5
    burst into6 out5
    bus stop6 driver6
    busier than6
    busy today4 as3 right4
    but he2 she2 it2 not2 they2 also4 it's2 i'm2 he's2
    button piercing6
    buy some4 everything4 that1 it2 anything3 what2 this2 something3
    by himself5 herself5 the1 themselves5 myself4 yourself4 ourselves5 bus4 now2 yourselves5 his1 train3 car2
    call me3 him3 you2 from3
    called the1 me2
    calm down6
    came to2 back4 out3 here3 home4 up3 into3 from3 in1 over3 across5
    camping trip6
    can you2 do2 be2 speak3 help3 see3 we2 take3 get2 swim4 make2 trust4 go2 understand3 find2 win3 hear3 tell2 play3 handle4 only2 use3 come2 count4 hardly4 read2 stay2 afford4 talk2 barely4 fix3
    can't believe5 afford6 do2 stand5 remember4 be2 speak3 wait4 find3 go2 help3 get2 see3 tell3 imagine5 understand3 let3 stop3 make3 swim4 come2 even3 keep3 leave3 eat3 hear3 stay3 trust4 read3
    cannot be3
    capable of4
    capital of4
    car is2 accident5 keys5 and1 was2
    carbon dioxide6
    care of4 about4 what3 if3 whether4
    careful not4
    cares about5
    carried out4 away5
    carry out4
    case of3
    cash register6
    cat is2
    catch up4 the2
    catholic church6
    cats are4
    cause of3
    caused by4
    cell phone6
    center of4
    certain that2
    chance to2 that2 of2
    change your3 his3 the1 my2
    changed his3
    charge of3
    charged with5
    cheated on5
    cheating on5
    check on3
    cherry blossoms6
    chess player6
    chewing gum6
    children are3 were3 to1
    chinese food6
    choice but5
    christmas tree6 eve6 presents6 present6
    christopher columbus6
    chuck norris6
    city of2 centre6 is2
    civil war6
    classical music6
    clean up4 the2
    clear that2
    climate change6
    close to2 the2 friends4
    closed the2
    closely related6
    closer to3
    coffee shop6
    cold water5 weather6
    collection of4
    come back4 to2 here3 from3 over4 home3 with2 on2 up2 out2 true4 tomorrow3 in1
    comes from4 to2
    comic book6 books6
    coming back5 from4 to2 home4 over4
    common sense6
    communicate with4
    compared to3
    complain about5
    complained about5
    complaining about5
    completely different5
    concerned about5
    confidence in4
    consists of4
    contact with4
    continue to2
    continued to3
    continues to3
    convenience store6
    conversation with4
    converted to3
    convinced that3
    cook dinner6
    cope with5
    copy of4
    corner of4
    cost of3
    could do2 you2 be2 have2 not2 borrow5 help3 hear4 see3 get2 win4 speak3 use3 hardly4 go2 probably3 tell2 barely4
    could've done6 been4
    couldn't do2 find4 help3 get3 understand4 believe4 see3 speak4 remember4 stop4 wait4 have2 afford5 sleep4 make3
    count on4
    counting on5
    country is2
    couple of4
    courage to3
    covered with4 in3
    crashed into6
    crazy about4
    credit card6 cards6
    crime scene6
    cross the2
    crossed the3
    crossing the3
    crush on5
    cup of4
    curious about5
    cut down5 off5 the1
    dan didn't3
    dance with4
    dare you3
    date with3
    day after4 before4 off4 of2 long4
    days ago6 later5
    dead body6
    deal with5
    dealing with5
    dealt with5
    death penalty6 of2
    decided to3 not3
    deep breath6
    denied that3
    department store6
    depend on5
    dependent on5
    depending on5
    depends on5
    desire to3
    desperate to3
    determined to3
    development of3
    diagnosed with5
    diamond ring6
    did you3 that2 not2 it2 she1 what1 everything2 they1
    didn't know4 want3 think3 have2 seem4 do1 tell3 even3 need3 realize5 like2 you1 expect4 see2 say2 get2 really2 mean4 understand3 feel3 believe3 notice4 go1 come2 hear3 look2 eat2 take2 plan3 recognize4 care2 give2 win2 ask2
    died in3 of2
    diego was3
    difference between6
    different from4
    difficult to3 for3
    dining room6
    dinner tonight6 with3
    disagree with5
    divided into6
    do that3 you2 it2 anything3 what1 this1 not1 something2 whatever4 everything2
    doctor advised6 told4
    does not3 that2 it2 this2 anyone4 he1 she2 your2 anybody4
    doesn't know3 want3 have3 like3 seem5 think3 need3 matter4 look3 really2 mean4 care3 even3 understand3 plan3 believe3 remember3 work2 make2 exist4 speak3 eat2 happen3 feel3
    dog is2 was2
    doing that3 this2 it1 something3 what2 anything3 well2
    don't think4 know3 want3 have2 like3 you1 need3 understand3 forget4 care3 worry4 believe3 let3 remember3 we1 feel3 really2 seem3 get2 eat2 even2 tell2 make2 see2 speak2 mind3 trust3 look2 leave2 give2 plan2 talk2 touch3 go1 expect3 blame3 usually2 drink2
    donald trump6
    done that3 it2 anything3 this2 what2 everything3 something3
    door open6 and2 shut6 was2
    doubt that3 very4 if3
    down the2 on3 and2 to1
    dozens of4
    dream is3 of3
    dreamed of4
    dressed up4 in3
    drink coffee5 beer6 wine5
    drinking water5
    driving licence6
    dropped out4
    drove away5
    due to3
    dung beetles6 beetle6
    during the3
    each other6
    eager to3
    earlier than5
    early today5 tomorrow5 in2
    earth is2
    easier to2 than5
    easy to3 for3
    eat lunch5 meat6 anything4 breakfast5 dinner4 pork6 something3
    eaten anything4
    eating lunch5
    economic growth6 crisis6
    edge of4
    effects of4
    effort to3
    eiffel tower6
    eight o'clock6 hours6
    elementary school6
    else to1
    email address6
    end of4 up4
    ended up6
    ends meet6
    english is2 teacher5
    enjoy doing5
    enjoyed the2 doing4
    enjoying himself5 herself6 themselves6
    enjoys doing5
    enough money5 to2 time4 for2 food4
    enter the3
    entered the3
    entire life5
    escape from5
    escaped from5
    european union6
    even though6 if4 know3 more3
    ever seen5 been3 since4 heard4 done3 met4 eaten5 do1 had2
    every day6 morning5 year4 time3 night4 single5 week4 monday4 evening4 month4
    everybody else5 knows4
    everyone else5 knows4 has2 is1 was2
    everything he2 is1 that1 she2 we2 about2
    exactly what4 where4
    example sentences6 of3
    except for3
    excited about5
    excuse me5
    existence of4
    expect to2
    expected to2
    explain it3 everything4
    eye on4 contact6
    eyes and2 closed6 were3 are3
    fact that3
    failed to2
    fairly certain6 well5
    fairy tales6 tale6
    faith in4
    fall asleep6
    falling asleep6
    familiar with5
    family is2
    famous for3
    fan of4
    far from4 away5 as4
    fascinated by6
    fast as5
    faster than6
    father is2 was2 died5
    favor of4
    fear of3
    fed up5
    feel like4 better4 free4 safe5 sorry4 very2 bad4 comfortable5
    feeling well4
    feelings for4
    feels like4
    fell asleep6 into4 off4 in2 down4
    felt like3 very3
    few days6 minutes6 years4 months6 weeks6 hours5 people4 more3 questions5 things4
    fifteen minutes6
    fig jam6
    fight with3
    figure out5
    figured out5
    fill out5
    filled with4
    finally found4
    find out4 it2 him2 someone4 her2 the1 them3 another4
    finds out5
    finish this3 doing4 the1
    finished doing5 reading6 eating5 his3
    first time4 one3 met5 thing4 prize6 person4 place4
    five years5 minutes6 o'clock6 days5
    fix it3 this3 the2
    flat tire6
    flirting with5
    fluent in4
    focus on5
    focused on5
    fond of4
    food for2 is2 and2
    for the1 me2 us2 you1 him2 her2 three3 his1 dinner3 your2 them2 lunch3 help2 my1 breakfast3 christmas3 this1 their2 another2 two2 some1 an1 sale4 years2 example4 free3 hours2 its2 being2 doing1 granted4 several3 all1 four2 five2 someone2 six3 many1 everyone2 ten2 school1 permission3 more1
    forced to3
    foreign language6 languages6
    forget to2 about3
    forgive me4
    forgot to3
    form of4
    forty years6
    forward to3
    fossil fuels6
    found out4 it2 the1 something3 in1
    four years5 days5 months6 times5 hours5
    freaked out6
    free time4
    fresh air6
    friend of3
    friends with3 are2 in2
    from the2 his2 here2 her2 school3 him2 doing2 my1 their2 college3 behind3 now2
    front of4 door5
    full of4
    fun of3
    gas station6
    gave me3 him3 her3 up3 birth6 us3
    get married4 along5 out3 rid6 back3 up2 home3 there2 some3 here2 into3 away3 hurt3 off2 ready3 fired4 used3 paid4 involved4 it1 angry3 better2 your1 lost3 injured4 this1
    gets here4 home4 up3
    getting married5 ready5 worse6 better4
    gift for4
    give me3 up4 you2 it2 him3 us3 them3 her2
    given up4
    giving up4
    glad that2 to2 you2 you're3
    glass of4
    global warming6
    go to2 home4 back3 out3 there3 with2 swimming5 shopping5 fishing5 on1 ahead5 anywhere4 camping5 outside3 away3 skiing5 into2 somewhere4 by1 hiking5 abroad4 through3
    god is2
    goes to2
    going to3 on2 out2 back2 through3 anywhere4
    gone to2 by3
    gonna be3
    good at3 idea5 time3 job4 chance4 enough3 thing3 luck5 friends3 for1 news4 mood5 cook4 reason4 care3 friend3 health4 singer5 morning3
    goodbye to3
    got married4 to1 home3 up2 into3 out2 back3 here2 off3 fired4 lost3 caught4 some2 rid5 there2 divorced5 angry3 stuck4
    graduated from5
    grateful for4
    great deal6
    grew up6
    grocery store6
    group of4
    grow up5
    growing up4
    grown up5
    guy who4
    guys are3
    habit of4
    had to1 no3 been3 an2 happened3 enough3 done3 never2 already3 nothing3 some2 gone3 better2 trouble3
    hadn't been4 done5 told3 seen5
    hair cut6 is2
    half an4 of3 past6
    halloween costume6
    hand in2
    handle it3 this3
    hang out5
    hanging out5
    happen again5 to2 if3
    happened to2
    happy to2 here4 with3 about3
    hard to2 time3 work4 for2
    harder than5
    hardly ever6
    has been4 already3 no3 never3 become4 gone4 done3 an2 just2 changed4 always2 decided3 ever2 two2 gotten4 made2 many2 got2 lost2 three2 come2 finally3 fallen4 lived3 nothing2 happened2 its2 given3 taken3 begun4
    hasn't been4 yet5 done4 seen4
    have to2 been3 you1 any3 done3 no2 enough3 an2 gone3 some2 time2 anything2 nothing2 seen2 never1 fun3 known3 already2 something2 much1 gotten3 two2 three1 told1 taken3 another2 left1
    haven't seen5 been4 yet5 done4 eaten5 heard4 got3 had3 told3 spoken5
    having fun6 trouble5 an3 any3
    he was2 thought3 didn't2 had2 has2 doesn't2 is1 said2 wants3 could2 wanted2 wasn't2 says2 did1 went2 might2 couldn't2 told2 knew2 got2 needed3 needs2 wouldn't2 would1 knows2 likes3 took2 felt3 can1 saw2 isn't1 came2 should1 wished3 thinks3 made2 can't1 hadn't3 left2 gave2 looked2 tried2 lives2 hopes3 won't2 used2 will1 hoped3 never1 does1 loves3 looks2 asked2 speaks3 gets3 hasn't2 found2 shouldn't2 became2 died2 always1 put2 loved2 heard2 bought2 started2 wrote2 fell2 works2 liked2 comes2 kept2 ran2 lost2 walked2 promised2 goes2 seems2 turned2 sat2 worked2 lived2 decided2 spoke2 feels3 moved2 ate2 stood2 hates3 spent2 plans2 may1 admitted2
    he'd be3 never4 been3 do2 done4 rather5 help3
    he'll be3 do2
    he's not3 going3 very2 been2 always3 still2 an2 glad4 doing2 got2 never2 supposed3 just2
    head of2
    health organization6
    hear that2 the1 anything4 what2 about3
    heard that2 the1 about3 from3 someone4 footsteps6
    heart attack6
    heavier than6
    heavy rain6
    help us4 me3 you2 him3 her3 them3
    helped me3 him3 us3 her3
    helping us4 me3
    her husband5 own3 mother4 hair4 eyes4 father3 room3 face3 parents3 car3 son3 head3 name3 boyfriend4 hand3 sister3 job3 house2 homework4 life2 mind3 children2 friends3 hands3 family3 daughter3 birthday3 phone3 dog2 office3 purse5 heart3
    here for2 today4 tomorrow4 in2 until4 who3 by2 yesterday4 to1 with2 on2 before3 anymore3 tonight4 again3 all2 is1
    herself in2
    hesitant to3
    hid behind6
    hiding something5
    high school6
    higher than5
    highly unlikely6
    him to2 for1 in1 up2 at1
    himself in2
    his own4 wife4 father4 parents4 life3 car3 friends3 mother3 family3 room3 house3 head4 eyes3 dog3 son4 hand3 face3 phone3 name3 hands4 mind3 job3 children3 way2 brother3 daughter4 homework4 girlfriend4 office3 hair3 pocket4 best2 mom3 new2 sister3 arms4 birthday3 desk4 mouth4 arm4 tent4 heart3 work2 dad3 bedroom4 nose4 teeth3 clothes3 feet3 speech3 truck3 friend2 gun3 apartment3 shoes3 kids3 wallet4 money2 bed2 hat3 boss3 leg3 bicycle3 glasses3 voice3 coat3 umbrella3 keys3 age3 windshield4 grandfather3 computer3 bike3 story2 death2 favorite3 anger4 first2 words2 shirt3 shoulder4 chest4 old2
    history of3
    hit by4 the1 me3
    hold on3
    hole in4
    home by3 early5 from3 on2 today3 before3 now3 alone4 with2 at2
    honest with4
    hong kong6
    hope that2 you2 you'll4 you're3
    hoped that3
    hopes that2
    hoping to2 that2
    horror movies6
    hot water5
    hotel room5
    hour ago6
    hours ago5
    house is2 was2 in2
    how many5 much4 to2 long4 did3 do2 can2 often3 old3 could2 far3 are1 does2 dare5 about1
    human beings6 rights6 being5
    humans are4
    hundred dollars6 years5
    hundreds of4
    hung up5
    hungry when4
    hurry up5
    hurt anyone5
    husband is2
    i don't3 think3 know2 didn't2 am3 have2 thought3 can't3 want2 was1 wonder4 hope3 wish3 need2 had2 can2 knew2 saw3 haven't3 could2 feel3 love2 just2 should2 won't2 told1 got2 like1 couldn't2 will1 heard2 suspect3 wanted2 would1 wasn't2 doubt3 hate3 guess3 went2 bought2 wouldn't2 really1 found2 asked2 never1 used2 should've2 met2 forgot3 cannot2 felt2 still1 tried2 did1 prefer3 might1 shouldn't2 suppose3 believe2 would've3 gave2 ate2 promise3 live1 must1 came1 see1 suggest3 assume3 bet3 took1 remember2 always1 expected2 needed1 made1 hear2 usually2 looked1 read1 spent2 hadn't2 learned2 intend3 often1 could've2 speak1 owe3 wrote2 almost1 miss2 appreciate3 find1 swear3 stayed2 left1 understand1 liked2 woke2 figured3 ran1 lost1 missed2 admire3 put1 spoke2 enjoy2 plan1 talked1 fell1 may1 promised1 borrow2 helped1
    i'd like5 rather6 be2 never3 better3 love3 prefer5 known4
    i'll be3 go3 never3 give4 take3 try4 tell3 get3 call4 do2 see3 have2 make3 let3 come3 buy3 ask3 stay3 help2 show3 meet3 wait3
    i'm not4 going3 sure4 sorry5 glad5 afraid4 pretty4 still3 looking3 trying3 just2 very2 tired3 getting3 really2 feeling3 surprised3 happy2 gonna4 here1 taking3 so2 thinking3 supposed3 waiting3 ready3 sick3 learning3 too2 having2 doing1 starting4 worried3
    i've been4 never4 got4 ever4 already4 always4 seen4 decided4 heard4 done3 just2 had2 lost3 known4 made3 forgotten4
    ice cream6
    idea what4 how3 where4 of2 that1 why3
    if you3 he2 she2 we2 you're3 they2 it1 you'd4 i'd3 it's2 he'd3 only2 there's2
    importance of4
    important to2 thing5 than3
    impossible to3 for3
    impressed by5
    in the2 his2 front4 my1 this1 love3 order3 your1 japan3 prison4 our2 her1 their2 bed3 trouble3 jail4 an1 october3 english2 high2 charge4 germany3 fact3 touch3 paris3 london3 danger3 town2 france3 vain4 public3 cairo4 advance4 europe3 common3 case3 which2 tokyo3 spite4 college3 life1 america3 egypt3 africa3 china3 line3 class2 its1 silence3 england3 winter2 north3 addition4 brazil3 canada3 pain2 italy3 any1 india3 spain3 chicago3 such1
    information about4
    injured in3
    inside the2
    insisted on4
    instead of4
    intend to3
    intended to3
    intends to3
    intention of4
    interest in4
    interested in4
    into the2 his2 trouble4 tears5 my1
    invited to2 me3
    involved in4
    is not2 going2 very2 an2 still2 no2 too2 there1 probably2 always2 one1 my1 likely2 really1 quite2 getting2 coming2 just1 so1 full3 your1 wearing2 afraid2 also2 being2 trying2 pretty2 good1 more1 better1 planning2 looking2 now1 doing1 called2 waiting2 worth3 important2 almost2 true2 gonna3 located3 making2 extremely3 difficult2 already1 known2 taking2 nothing1 necessary2 easy2 having2 currently3 broken2 ready2 eating2 often1 sitting2 essential3 wrong1 completely2 beautiful1 working1 dead2 only1 impossible2 hard1 playing2 much1 supposed1 obviously3 growing2
    isn't she3 he2 going3 as2 likely4 very2 sure3 it1 easy3 really2 here2 supposed3 planning3
    it was3 is2 would3 looks4 seems4 isn't2 wasn't3 doesn't2 takes4 will2 took3 rains5 true3 sounds4 might2 won't2 all1 rained5 happened2 makes3 out1 take2 has1 may2 again2 gets3 comes3 means3 up1 seemed3 cost3 feels3 must2 anyway4 back1 could1 snowed5 easy2 wouldn't2 difficult2 ok3 works3
    it'd be5
    it'll be4 take5 rain6
    it's not3 been3 hard4 time2 too3 important4 going2 very2 just2 raining5 possible4 obvious5 easy3 impossible4 ok4 an2 difficult3 really2 true3 all2 better2 unlikely4 cold3 already2 worth4 dangerous3 quite3 nice3 so2 good2
    its own5 economy5 independence6
    jackson is3
    japan is3
    jealous of4
    jesus christ6
    job is2
    join us5 the2
    joined the2
    jumped out4 into5
    junior high6
    junk food6
    just want2 like2 wanted3 got2 as2 trying3 because3 finished3 tell2 don't1 fine4 about2 can't2
    karl was3
    keep your3 up3 it2 his2
    key to2
    kicked out5
    kids are3
    kill me3 him3
    killed by4 himself4 in2
    kind of4
    kinds of4
    kiss her3 him4 me3
    kissed her4
    knew that3 what2 how3 he1 why2 who2 you'd4 she1 where2
    knocked on4
    know that2 what3 how3 why3 where3 who3 whether4 if2 about2 anything2 when2 exactly3 what's2 you're2 anyone2 each2
    knowledge of3
    known as4 for3 each4
    knows how4 that2 what3 why3 where3 who3 exactly4
    lack of4
    laid off5
    land of3
    landed on4
    language is2
    languages are3
    larger than6
    largest city6
    last night6 week5 year5 time4 month5 weekend5 summer5 monday4 one2 name4 minute4 person3
    late for4 at3 again4
    laugh at5
    laughed at5
    laughing at4
    lay down5
    lead to2
    leads to3
    learn how4 to1 english4
    learned how4
    learning english5
    least three5 once6 one3
    leave early5 the1 me2 now3
    left the1 early5 his2 alone4 for2 my2
    lend me4
    less than5
    let me4 us3 him3 them3 you1 her2 anyone4
    let's go4 not3 get3 hope4 see3 talk4 try4 take3 find3 wait4 eat3 just2 meet4 make3
    letter from4 to2
    level of3
    lie to2 down5
    lied to3 about4
    life is2 in2
    light switch6 bulb6 bulbs6
    like to1 this2 that1 it1 doing2 him2 her1 an1 me1 being2 they're2 your1 you're2 he's2 she's2
    likely to3 be3
    likes to2
    list of4
    listen to3
    listened to3
    listening to3
    listens to3
    little bit6 more3 girl5 longer5 boy4 brother4 sister4
    live in3 with2 on2 here3 without4 near5
    lived in4 here3
    lives in4 near5
    living in3 room5 here3 with2
    located in4
    lock the2
    long time5 as3 ago4 have2 does3 way3 before3 did2 will2 hair4
    longer than5
    look at4 like4 after4 for2 forward5 into3 so2 very2
    looked like4 at4 around4 up3 down3
    looking for4 at4 forward6
    looks like5
    lorenzo was3
    los angeles6
    lose weight6 your3
    loss of3
    lost his3 my3 her3 their3
    lot of4 more3 about2 better3
    lots of4
    love with3 you1 him2 me2 her2
    loved her3 him3 me2
    lulu island6
    lunch with4 at3
    lung cancer6
    lying on4 to2
    mad at5
    made me2 up3 it2 of1 him2 fun4 some2 her2 an2
    magnetic field6
    main reason6
    majority of4
    make sure5 it2 me2 sense5 any3 up2 mistakes5 some2 fun4 you1 an2
    makes me3 you2 sense5
    making fun5
    man who4 is2 in1
    manage to3
    managed to3
    many people4 times5 years4 things4 books4 friends3 hours4 of1 languages4 countries4 days3 questions4 ways5 different3
    married to2
    marry him4
    martial arts6
    matter what4 how4 of2
    may be3 not3 have3 god4
    maybe we3 you2
    me that2 to1 he1 what1 how2 about2 they1 she1 if2 where2 why2 some2 he'd3 when1 she'd3 up1 for1 anymore2 they'd3 know1 feel2 again2 your1
    mean to2 that2
    meaning of4
    meant to2
    meet you2 him3 her3
    member of4
    members of4
    men are3
    mental health6
    merry christmas6
    messed up6
    met him3 her3
    middle of4 east6 ages6 school5
    might be4 not4 have2 need3 happen4 want2 get2
    miles away6
    milky way6
    million dollars6 people5
    millions of4
    mind if4
    minimum wage6 salary6
    minutes ago6 late5
    missed the2
    mobile phone6
    monday evening6
    money to2 from3 on2 for2 in1 than3 back3
    months ago6
    more than5 time3 money3 careful5 important4 often3 about2 expensive4 difficult4 days3 beautiful3 people2 attention4 fun3
    most of3 important5 beautiful5 people4 popular5 famous5
    mother is2 tongue6
    motivated to3
    mountain climbing6
    mouth shut6
    move to2 on3
    moved to2 into4
    movie theater6
    moving to2
    mr smith6
    much money4 as3 better4 time3 more3 longer5 about2 fun4 does3 of1 older4 younger4
    multiple times6
    must be4 have3 not2
    must've been5
    mutually intelligible6
    my father4 mother4 life3 parents4 brother4 sister4 friend4 wife4 house3 own3 favorite4 friends3 car3 son4 heart4 mind3 family3 name3 daughter4 uncle4 dog3 best3 head3 grandfather4 eyes3 room2 dad4 grandmother4 mom4 homework4 husband4 opinion4 girlfriend4 children2 hair3 computer3 dream3 phone3 way2 job2 office3 favourite4 wallet4 birthday3 hands3 first2 cat3 boss3 hand3 boyfriend4 aunt4 umbrella4 cousin4 fault4 bicycle3 country2 shoes3 face2 stomach4 keys3 dear4 advice3 new2 nerves5 bike3 feet3 glasses3 watch2 desk3 childhood4 younger3 place2 teacher2 clothes3 suitcase4
    name is3 of3 was2
    named after5
    national park6 anthem6
    native speaker6 speakers6 language6
    natural resources6
    near the2 future6 here3
    necessary for4 to2
    need to3 some2 more2 help2
    needed to3
    needs to3
    never seen4 been3 forget4 told2 done3 had2 heard3 met3 be1 thought2 going2 let2 forgive4 do1 leave3 saw2 have1 hurt3
    new york6 car4 zealand6 job4 house3 year3 pair5 computer4 bicycle4
    next week6 year5 month6 monday5 weekend6 to1 time3 summer5 door4 day3 sunday5 spring5
    nice to2 guy6
    night sky6
    nine o'clock6
    no one4 longer5 idea5 matter5 reason5 choice5 way3 more2 one's5 doubt4 intention6 need2 other3 time2 use3 sense4 chance3 point4 problem3
    nobel prize6
    nobody knows4 else5 wants4 can3
    none of4
    north africa6 america6 korea6
    not going3 sure3 to1 be1 allowed4 only2 as1 have1 interested3 supposed3 even2 very1 yet2 easy3 want1 afraid2 so1 really1 too2 ready2 true3 good1 like1 enough2 always2
    nothing to2 but4 else4 more3 wrong4 about3 is1
    notice that2
    noticed that3
    now on2
    nuclear weapons6
    number of4
    oat milk6
    obsessed with5
    obvious that3
    of the2 his2 my1 course4 us2 them2 money2 your1 our2 this1 her1 these2 their2 people2 those2 things2 coffee3 water2 time1 wine3 all1 its2 mine3 life2 being2 fun2 tea2 humor4 town2 music2 god2 paper3 thing2 food2 himself1 beer2 others2 bread2 yours3 books2 cake2 work1 view3 milk2
    off the2 his3 at2 her2 your2 their3 my2
    offered to2
    official language6
    often do2 as2 go2
    ok if5 to2 with3
    old man5 enough5 woman5 friend4 lady6 car3 age5 as2
    older than6 brother6 sister6
    olive oil6
    olympic games6
    on the2 his2 monday4 my2 her2 your2 october4 earth4 doing2 time2 their2 staying4 facebook4 purpose4 this1 mondays5 tv3 vacation4 our2 sunday4 top4 sundays5 park3 saturday4 mars4 weekends5 friday4 its2 board4 fire3 foot4 going1 him1 youtube4 duty4 holiday4 lulu5 television3
    once again4 more4 upon6
    one who4 of3 day3 thing3 who's4 more2 hundred4 another3 knows3 can2 here2 else3
    ones who5 here4
    only one4 person4 ones5 thing4 reason4 three3
    onto the3
    open the2
    opened the3 his3
    opportunity to3
    or not4 later5 two3 something2
    orange juice6
    order to3
    other side6 people4 day4 than3 things3 way3 countries5 languages5
    ought to3
    our team5 house3 own3 company4 lives4 country3 class4 children3 teacher3 school3 family3 help2 best3 solar5
    out of3 with2 for2 what2 on1 there2 how2 loud4
    outer space6
    outside the2
    over there4 the2 thirty5 his2 here2 again3
    own way4 business5 life3
    owner of4
    pacific ocean6
    paid for3
    pain in3
    pair of4
    parents are3 were3
    park street6
    parking lot6
    part of4 in2
    participate in4
    parts of4
    party tonight6 last4 was2
    pass the2
    passed away6 the2 out3
    passionate about5
    past three4
    paul was3
    pay for3 attention6
    paying attention6
    peanut butter6
    people who4 are3 were2 in1 have2 like2 think2 say3 don't2
    per hour6 cent6 day5
    percent of4
    period of3
    permission to3
    permitted to3
    person who4 in2
    phone number6 call5 rang6
    photo album6
    pick up5
    picked up5
    picture of3
    pictures of3
    piece of4
    pieces of4
    place to2 where4 in2 for2
    plan to3 on3
    planned to3 on4
    planning to3 on4
    plans to3 for3 on3
    play tennis6 the2 with3 golf6 chess6 baseball6 basketball6 soccer6 football5 poker6
    played tennis6
    playing tennis6 with3 football6 chess6 cards6 the1 games6
    plays the2
    please tell4 don't3 give4 let4 come3 take3 put3 stop4 turn4 show4 wait4 help3
    pleased with4
    plenty of4
    point of3 in3
    police officer6 station6 officers6
    population of3
    possibility that3
    possible to2
    post office6
    potato chips6
    prefer to2
    prepare for4
    prepared for4 to2
    preparing for4
    presence of4
    present at4
    president of3
    pretended to2 not4
    pretending to3
    pretty sure5 good4 well4 much3
    price of3
    prime minister6
    probably won't4 not3 tell4 be2 doesn't3 going3 still3 isn't3 wouldn't4
    problem with3 is2
    problems with3
    promise me3
    promised me3 to2 he'd5
    proud of4
    pulled out4
    punished for4
    purpose of4
    put on3 his3 the1 it2 your3 up3 her2 their3 my2
    question is2
    questions about4
    quickly as4
    quit smoking6 doing4 his3
    quite well4
    railway station6
    rain tomorrow5
    rainy season6
    ran away5 out4 into5 back4 down4
    rather than5 not3
    reached the2
    read the2 this2 books5 it2
    reading books5 the1
    ready to3 for3
    real name5 estate6 reason5
    realize that3
    realized that3
    really think3 want3 good3 like2 need2 wanted3 nice4 bad3 enjoy4 hard3 wants3 likes3 enjoyed4 liked4 needed3 care3 happy3 know1
    reason why5 for3 to2
    recent years6
    red wine6
    refuse to3
    refused to3
    refuses to3
    regardless of4
    related to3
    relationship with4
    reluctant to3
    rely on5
    remained silent6
    remember what3 where4 how3 the1 when3
    remind me4
    reminds me5
    renewable energy6
    republic of4
    required to3
    respond to3
    responsibility for4
    responsible for5
    rest of4
    result of4
    return to2
    returned to2 home5 from4
    rich as4 man5
    richer than6
    rid of4
    right now5 away5 thing4 to1
    risk of3
    river flows6
    role in4
    roman catholic6 empire6
    room is2 for2 with2 was2
    rude to3
    run away5 out4 into4 over4 faster6
    running out4
    safe here4
    sahara desert6
    said that3 he3 they3 she3 he'd4 she'd4 they'd4 he's2 she's2 they're3
    sake of4
    same thing6 time4 way4 age5 mistake5 as2 height6
    san francisco6
    santa claus6
    sat down5 on3 in2 there3 next4 at3
    satisfied with5
    saudi arabia6
    saw him3 her2 the1 something3 them3
    say that2 they3 anything4 something3 they're4 goodbye6 it2 hello5 no2 they'll5 yes4
    saying that2 goodbye6
    says he3 she3 that2 he's4 she's4 he'll5 she'll5
    scared of3 to2
    school today4 tomorrow4 student5
    science fiction6
    sea level6
    search for4
    searching for5
    seat belt6
    second chance5
    secondary school6
    security guard6 guards6
    see you2 him3 what2 if3 the1 me2 her2 anything3 them3 it1 each3 how2 us2 any2 anyone3
    seem to3 surprised5 very3
    seemed to3 surprised5
    seems to3 like3 that1
    seen him3 her2
    sell his3
    send me3
    sense of4
    sent me3
    sentence is2
    sentenced to3
    serial killer6
    series of4
    set up4 off4
    settle down6
    seven years5 o'clock6
    several times6 years4 hours5
    sex with4
    shall we4 be3
    she was2 said2 didn't2 has2 had2 doesn't3 is1 wants3 wanted3 told2 says3 thought2 wasn't2 could2 felt3 needed3 needs3 did1 likes3 might2 couldn't2 went2 wouldn't2 should2 got2 knows2 knew2 looked2 can1 looks3 took2 gave2 loves3 asked2 won't2 isn't1 thinks3 saw2 tried2 came2 made2 does2 put2 can't1 used2 left2 liked3 lives2 shouldn't2 would1 bought2 speaks3 loved3 never1 hasn't2 admitted3 always1 gets3 will1
    she'd be3 never4 been4 do2
    she'll be3 do3
    she's not2 very3 going2 been2
    sherlock holmes6
    shoes are3
    shopping with4 mall6
    shorter than6
    shortly after6
    should be3 have3 do2 go3 tell3 probably4 ask3 try3 get2 we2 take2 let2 stay3 never2 leave3 buy3 stop3 not1 talk2
    should've done5 been4 told4 stayed6 gone5 known5 asked4 left4
    shouldn't have4 do3 be3
    show me3 you2 up4
    showed up4 me3
    shut up5 the2
    sick of3
    side of4 effects6
    sight of4
    sign of3
    signs of4
    similar to3
    since then5 he2 last4 the1
    sing together5
    single word6
    sister is2
    sit down6 next5 here4 in2 on3
    sitting on4 in3 at3 next4
    situation is2
    six months6 years5 o'clock6
    size of3
    sleep well4 on3 in2
    sleeping bag6 in3
    slept in3 on3
    slice of4
    slow down6
    small town6
    smaller than6
    smarter than6
    smell of3
    smells like4
    smiled at5
    smoking weed6
    so much4 far5 many3 long3 hard3 happy3 fast4 angry4 well2 bad3 cute4 early3 good2 busy3 beautiful3 he1 tired3 late3
    soccer team6
    social media6
    solar system6 panels6
    sold his3
    solve this4 the2
    some people4 money4 of2 time3 things3 more2 help3 food3 water3 milk4 questions4 coffee4 kind3 fresh5 reason4 sleep3 tea4 bread4 sort4
    somebody else6
    someone else6 who4 to1
    something else5 to1 like3 wrong4 about2 that1 bad4 new3 for1
    somewhere else6
    son is2 of2
    soon as5 realized6
    sooner or6
    sorry for4 that2
    sort of4
    sorts of4
    sound of3 like4
    sounded like4
    sounds like5
    source of4
    south africa6 america6 korea6
    soviet union6
    space station6
    speak english5 to1 with2 spanish5
    speaks english6
    special forces6
    species of3
    speed limit6
    spend more4 the2 time3
    spending time4
    spent the2 all4
    spite of4
    spoke to2
    spoken in3 to2
    sports car5
    stand up4
    standing in3
    stared at5
    staring at5
    started to2 talking4 crying5 walking5 working4 dating5 learning4
    starting to3
    state of3
    stay in3 here4 home4 at3 with3 away4 calm5 out2
    stayed in3 at3 home4
    staying in3 at4 with3 here4
    still alive5 haven't4 have2 hasn't4 in1 be1 not2 living3 planning3 don't1 working3 waiting3
    stock market6
    stole my4
    stood up4 there4
    stop doing4 smoking5 talking4 being4
    stopped talking5
    straight away5
    strawberry tree6
    strong enough5
    stronger than6
    struggled to3
    stuck in3
    studied harder6
    study harder6 abroad6 english4
    succeeded in4
    such as4 an3
    suffer from5
    suffered from4
    suffering from5
    suffers from6
    suggest you3 that3
    suggested that3
    summer vacation6
    sun is2
    supposed to3
    sure that2 what2 you1 whether4 that's3 if2
    surprised when5 by3 that2 if3
    surrounded by6
    suspect that3
    swim across6
    swimming pool6 with3 in3
    take care6 it2 your2 off3 advantage5 this1 place3 part4 my1
    taken care5
    taking care5 pictures6
    talk to3 about4 with2
    talked about5 to2
    talking about5 to2 with2
    talks about5
    tall as4
    taller than6
    taught me4
    taxi driver6
    teach me3 you2
    teddy bear6
    telephone number6 rang6
    tell me3 you2 him3 us3 her2 them3 anyone4 anybody4
    telling me3 the2
    tells me4
    tempted to3
    ten years6 minutes6 o'clock6 thousand6
    tend to3
    tends to3
    tennis player6 with3
    terms of3 with4
    text message6 messages6
    than me2 usual6 you1 three3 mine4 he1 yours4
    thank you4 god5
    thanks for4 to2
    that he2 they2 she2 by2 again3 he'd3 today2 anymore3 we1 they'd3 for1 he's2 she'd3 you're1 they're2 without2 tomorrow2 way1 you'd2 isn't1 if1 i'd2 would1 guy2 before1 happened2 girl2 she's1 yesterday2 night1 book1 now1 song2 man1 he'll2 right1 kind2 movie2 sounds2 yet1 alone1 they'll2 you'll2 question2 until1 happens2
    that'll happen6
    that's not3 what3 why3 all2 exactly4 the1 how2 just2 something3 going2 true4
    the same3 world3 door3 first2 only2 truth3 police3 best3 most2 last2 way2 one1 house2 party2 whole3 table3 window3 room2 sun3 bus3 train3 hospital3 end3 car2 united3 meeting3 street3 city2 kitchen3 problem2 road3 park3 beach3 other2 time1 book2 next2 woods3 river3 middle3 station3 floor3 right1 rest3 ground3 bathroom3 sky3 weather3 airport3 future3 morning2 doctor2 dog2 fire2 wall3 situation3 money1 garden3 library3 news3 water2 teacher2 sea3 boy2 children2 country2 moon3 accident2 night2 village3 phone2 earth2 game2 past2 new1 capital3 forest3 light2 top3 day1 man1 wind3 cat2 piano3 main3 exam3 job1 company2 worst3 movie2 store2 air2 mosque3 concert3 entire3 internet3 baby2 moment2 rain2 lake3 girl2 rules3 office2 ball3 box2 kids2 old1 government2 difference3 stairs3 test2 wrong2 ship3 key2 bank2 letter2 price3 universe3 tree2 basement3 second2 lord3 reason2 hotel2 radio3 plane2 king2 cops3 lights3 dishes3 corner3 building2 area2 story2 question2 zoo3 couch3 roof3 garage3 front2 crowd3 windows3 pool3 classroom3 two1 war2 president2 storm3 largest3 snow2 summer2 matter2 list2 mountain2 ocean3 supermarket3 beginning3 students2 fact2 word2 answer2 fridge3 dark2 bar3 results3 market2 west3 sound2 bottom3 post3 case2 third2 town2 gate3 evening2 team2 food1 number2 boss2 truck2 toilet3 attic3 mountains3 newspaper3 greatest3 guitar2 law2 streets3 restaurant2 bridge2 result3 stars2 biggest3 report2 hill3 island2 child2 cave3 ones2 land2 bed1 fence3 cinema3 noise2 field2 museum3 race2 name1 trees2 distance2 point2 woman1 winter2 elevator3 mirror3 sofa3 closet3 bill2 mall3 tv2 audience3 opposite3 school1 project2 university2 grass3 refrigerator3 picture2 highest3 porch3 gym3 nearest3 church2 enemy2 movies2 hall3 film2 subject2 cake2 flowers2 edge3 local2 heat2 soldiers3 video2 original3 courage2 army2 entrance3 manager2 devil3 national2 center2 computer2 boys2 weekend2 final3 doors2 afternoon1 hallway3 boat2 shop2 bible3 principal3 contract3 counter3 poor2 living1 chance1 parking2 current3 theater3 keys2 european2 path2 pain2 tent2 latest3 examination3 ceiling3 engine3 trash3 idea1 head1 horse2 lobby3 club2 balcony3 apple2 oldest3 telephone2 bottle2 girls2 author3 public2 meaning2 scene2 thief3 walls3 majority3 plan1 tallest3 following2 body2 real1 power2 pond3 cabin2 desk2 clock2 birds2 facts3 event2 apartment2 smell2 others1 crime2 philippines3 oven3 hell2 region2 creature2 class1 backyard3 surface2 murder2 state2 garbage3 rope3 stove3 policeman3 laundry3 virus3 age1 person1 bird2 washing2 north2 red1 opportunity2 border3 queen2 dentist3 countryside3 ivy2 exact3 article2 incident3 ice2 wedding2 barn3 gun2 population2 planet2 earthquake3 patient2 cafe3 south2 bell3 line2 international2 present2 dance2 longest3 ability2 clouds2 picnic2 owner2 jungle3 subway3 map2 trunk3 american2 election2 fourth3 alien2 horizon3 cause2 details2 fastest3 year1 netherlands3 cold1 chair2 music1 battle2
    their own5 children4 parents4 jobs5 minds6 rooms5 lives4 heads6 house3 hands4 names5 way2 cars4 houses5 faces5 homework4
    them to2 all2
    there are3 is2 was2 were3 any3 by2 anything3 for1 isn't2 wasn't2 will1
    there'll be5
    there's no5 nothing5 something4 still3 any3
    these days5 are3 books5 things4 shoes5 two4 flowers5 people3 words4
    they were4 said2 are2 didn't2 say3 weren't4 don't2 had2 told2 have1 want2 thought2 aren't3 could2 wanted2 can2 felt3 did1 won't2 wouldn't2 needed3 need2 couldn't2 should2 knew2 went2 might2 will1 can't1 got1 used2 look2 haven't2 made2 looked2 took2 found2 would1 saw2 admitted3
    they'd be3 never4 been3 do2
    they'll be3 do3
    they're not3 going3
    they've been4 done5
    thing that2 to1
    things are2 that1 like2 about2
    think that3 it's2 about2 we2 that's2 you1 you're2 it'll4 i'll2 it1 i'm1 you'd3 you'll3 i'd2 there's2 i've2 this1 we'll2 we're2
    thinking about5 of3
    thinks that3 he's4
    third floor6
    thirteen years6
    thirty minutes6 years6 dollars6
    this is2 morning4 book4 afternoon4 year3 sentence4 week3 evening4 time2 problem3 isn't2 kind3 place3 area4 weekend4 song3 room2 house2 picture3 way2 country3 movie3 game3 summer3 stuff3 letter3 story3 building3 job2 world2 car2 one1 project3 city2 medicine3 restaurant3 word3 town3 box3 before2 video3 mess4 river3 matter2 month3 point3 road3 situation3 report3 towel3
    those who4 people3 days4 things4 shoes5
    thou shalt6 hast6
    though he2
    thought that3 you1 it2 he1 you'd4 i'd3 she1 about2
    thousand dollars6 dinars6 yen6
    thousands of4
    three years5 hours6 days5 times5 months6 weeks6 hundred6 minutes4 children3
    through the2 doing3
    throughout the3
    time to2 for2 in1 with2 ago4 i've3 you1 together3 we1 does2
    tired of4
    to do2 be2 go2 get2 help2 see2 buy3 make2 stay3 talk3 tell2 eat2 take2 leave2 learn3 find2 work2 say2 come2 live2 play2 meet3 keep2 me1 know1 study3 speak2 ask2 give2 visit3 happen2 stop2 school2 pay2 win2 wait2 sleep2 hear2 bed2 kill3 change2 read2 finish3 become2 drive2 write2 call2 start2 spend2 try2 move2 drink2 convince3 lose2 use2 catch3 understand2 protect3 walk2 sell3 swim2 fix3 sing2 marry3 die2 show2 watch2 explain2 wear2 avoid3 look1 pick2 save3 solve3 worry2 join3 sit2 build3 teach2 turn2 put1 hide3 answer2 travel2 kiss2 let1 improve3 run2 admit3 escape3 quit2 bring2 figure2 attend3 listen2 cry2 follow2 clean2 deal2 persuade3 prevent3 cook2 apologize3 return2 believe1 fight2 pass2 discuss3 dance2 translate2 open1 death2 send2 wash2 break2 check2 reach2 carry2 blame2 impress3 each1 defend3 accept2 share2 wake2 create3 hurt1 arrive2 hang2 college2 prove3 hire3 fall2 express3 continue2 rain1 achieve3 survive2 feed2 decide2 support2 grow2 climb3 remove3 develop3 ride2 throw2 enter2 enjoy1 retire3 relax3 shoot3 prepare2 explore3 steal2 forget1 vote2 succeed2 lie2 add2 fly2 raise2 argue3 reduce3 begin2 resign3 handle2 sign2 stand1 church2 act2 replace3 laugh2 remain2 participate3
    today is3
    today's meeting6
    toilet paper6
    told me4 him3 us3 you1 her2 everyone3 everybody4 them2
    tomorrow morning6 afternoon6 night5
    tons of4
    too much5 late5 young5 many4 far5 busy4 tired4 long4 old4 fast5 small4 hard4 expensive5 hot4 short4 big4 early4 difficult4 heavy4 shy5
    took off4 the1 his2 care4 place4 out2 me2 her2
    top of4 shelf6
    touch with4
    toward the2
    towards the2
    towel rack6
    traffic accident6 jam6
    train station6
    translate this4
    translated into6
    travel together5
    tried to3 doing3
    tries to3
    trip to2
    true that3
    trust him3 me3
    truth is3
    try to3 doing4 it2 again3 not2
    trying to3
    turn off5 on3
    turned out4 off5 around5 into4 on3
    twenty years6 minutes6
    twice as5
    two years4 hours5 weeks5 days4 months5 hundred5 countries5
    type of4
    types of4
    unable to3
    under the2 control6 his2
    understand why4 what3 it2 how3
    united states6 nations6 kingdom6
    university of3
    unless you3
    unlikely to2
    until monday5 october6 next4 tomorrow4 the1 he2 after4
    unwilling to3
    up with3 to1 in2 early4 at2 the1 on2 and1 his2 for1 late3 smoking4 from2 all2 your1
    upon the2
    upside down6
    us to1 all2 today3 what2 about2
    use the1 of2 this2 your3 it2
    used to3
    usually eat4
    vacuum cleaner6
    value of3
    variety of4
    vending machine6
    verge of4
    version of4
    very good4 well4 much3 happy4 busy4 hard3 nice4 important4 long3 difficult4 interesting4 beautiful3 tired4 hungry4 seriously4 often3 angry4 likely3 expensive4 proud4 fast4 popular4 quickly3 bad3 cold3 friendly4 hot3 lucky4 strong4 close3 pleased4 interested3 smart4 young3 strict5 easy3 sad4 dangerous3 kind3 talented5 sorry3 useful4 rich3 similar4
    video games6 game6
    view of3
    visit us3
    vote for4
    wait for4 until6 here3 till6 any3
    waited for4 until5
    waiting for5
    wake up5
    walk home4
    walked into5 away4 out3 back4 down4 towards6
    walking around5 down4 towards6
    want to3 me2 you1 us2 him1
    wanted to3 me2
    wanting to3
    wants to3 me2
    was going2 born4 very2 supposed3 in1 so2 wearing3 planning3 sitting3 just2 trying3 looking3 too2 surprised3 afraid3 able2 still2 wrong2 really2 hoping4 walking3 an1 doing1 talking2 standing3 lying3 arrested3 having2 being2 thirteen4 waiting2 sick2 taken3 completely3 killed3 getting2 pretty2 watching3 glad2 happening3 no1 ready2 late2 tired2 driving3 likely2 unable3 happy2 scared2 given3 shocked3 forced3 caught2 young2 worried2 clear2 staring3 thinking2 already1 busy2 playing2 coming2 quite2 covered3 feeling2 sleeping2 holding3 working2 raining3 angry2 stolen3 found1 full2 built3 living2 expecting3 determined3 interested2 involved3 drunk2 extremely3 wondering4 impressed3 almost2 hiding3 taking2 murdered3 raised3 nothing1 right1 kind2 crying2 only1 willing2
    wash your4 the2 my3
    washing machine6
    wasn't able4 going3 sure3 very2 surprised4 supposed4 planning4 aware5 ready4 expecting5 wearing4 interested4 happy3 allowed4 as2
    waste of3
    watch tv6 out3
    watched the2 tv6
    watching tv6 television6
    water is2
    way to2 home4 too3 of2 out3 back3
    ways to2
    we have2 need3 were3 should3 can2 are2 don't2 had2 must3 can't2 could2 all2 will2 haven't3 went2 want2 didn't1 got2 won't2 go1 shouldn't3 weren't3 did1 get1 know1 live2 saw2 just1 asked2 cannot3 aren't2 both2 may2 met2 couldn't2 talked3 hope2 ate3 should've2 still1 spent2 stayed3 might2 used2 needed2
    we'd better6
    we'll be3 have3 see3 get3 never3 go3 meet4
    we're going4 not3 all3 having4 looking3 trying4 still3 doing2
    we've got5 been4 already4 done4
    weather forecast6 is2
    wedding ring6 anniversary6
    week ago6
    weeks ago6
    welcome to3
    well as4 with2 enough4 known5
    went to2 back4 out3 into3 on2 home3 through4 down3 shopping4 fishing4
    were going2 you1 both3 supposed4 very2 planning3 born4 able3 in1 talking3 looking3 all1 doing2 killed3 still2 so1 having3
    weren't supposed5 going3 able4 planning5
    west bank6
    western sahara6
    what happened4 he2 kind4 are2 do1 you1 did2 she2 is1 we2 time2 they2 does3 makes4 you're2 was1 happens4 would2 else3 he's2 exactly3 you've3 should1 color3 they're2 i'm1 needs2
    what'll happen6
    what's your4 the2 going4 happening6 wrong5
    whatever you2 he2
    when he2 you1 she2 did2 they2 we2 you're3 will2 it1 was1
    whenever he3
    where did4 are2 he2 is1 can2 do1 does3 we2 you1 they2 she1
    where's the2 your4 my3
    whether or5
    which is2 one3 way3
    while he2
    who did3 told3 can2 are2 was1 knows3 is1 taught4 stole4 had2 has2 gave3 wants3 doesn't2 helped4 does2 wrote4 would2 else3 speaks4 lives3 will1 broke3 suggested4 cares5
    who's going4 supposed5 your3
    whole life4 world5 thing5 day4 time3
    why don't3 did3 are3 do2 didn't2 does3 would2 is1 aren't3 he1 should2 can't2 she1
    wife is2 and2
    wild animals6
    will be3 probably4 never3 come3 you1 do1 not2 have1 take3 get2 likely3 go2 help2 win3 soon3 happen3 make2 arrive4 find2 always2 give2 eventually4 become3 succeed4
    willing to3
    win the2
    wind blew6
    window open6
    wish that2 i'd4 you2 you'd5
    wished he3 that2
    with him3 us3 his2 her2 me2 the1 you1 my2 them2 your2 their2 each3 this1 an1 all1 joy4
    without saying5 any4 your2
    woke up6
    woman is2
    women are3
    won the3
    won't be4 do2 likely5 let4 tell3 go2 get2 come3 happen3 have1 ever3 allow4 win3
    wonder whether6 if5 why4 what3 how3
    wondered why5 what4 if4 whether6
    wondering if5
    word for3
    work for2 on2 in2 with2 at2 hard4 together4 today3 out2 as2
    worked hard5 at3 as3 for2
    working on3 for2 hard4 here3 in2 with3 at3
    works at3 as3 in2 for3
    world war6 is2 cup6
    worn out5
    worried about5
    worry about6
    worrying about5
    worse than6
    worth it3
    would be4 you2 like3 have2 never3 do1 happen3 come2 help2 rather4 probably3 make2 not1
    would've done5 been4
    wouldn't be3 do2 have3 let4 want3 tell3 enjoy4 win4 cry5 mind4 like2
    written in3 by4
    wrong with4 way4
    year ago5
    years ago6 old6 older6 since5 younger6 of2
    yelled at5
    yelling at5
    yesterday afternoon6 morning5 was2
    yet been4 know3
    york city6
    you want2 have2 think2 know2 should3 can2 don't2 were2 need2 like2 ever3 are1 can't2 really2 must3 guys4 get2 see2 tell2 look2 shouldn't3 could2 still2 going1 say2 should've3 sure2 didn't1 may2 won't2 go1 aren't2 remember2 please2 feel2 will1 might2 find2 come1 weren't2 give2 speak2 buy2 mean2 hear2 did1 mind2 wouldn't2 just1 ask2 read2 ought3 prefer3 seem2 take1 haven't2 eat1 been1 make1 seen2 cannot2 plan2 believe1 enjoy2 understand1 already1 wanted1 recommend3 always1 call1 knew1 usually2 spend2 live1 learn1 doing1 bring2 two1 use1 keep1 leave1 write2 saying2 love1 expect2
    you'd better5 be3 like3
    you'll be3 have3 get3 never4 find4 need3
    you're not3 going3 doing3 looking3 right3 saying4 here2 very2 too2 so2 being3 supposed3
    you've got5 been4 done4 ever4 never3
    young man5 people4 woman5 lady6 men5
    younger than6 brother6 sister6
    your favorite5 own4 name3 parents3 father3 mother3 life3 hands4 mind3 eyes3 help2 car2 house2 opinion4 wife3 brother3 friends3 family3 health4 mouth4 head3 homework4 hair3 friend3 sister3 dog3 room2 favourite4 phone3 face3 shoes3 children2 job2 best2 hand3 son3 teeth4 age3 heart3 new2 advice3 voice3 fault4 work2 boyfriend3
    youtube channel6 videos6
    """
}
