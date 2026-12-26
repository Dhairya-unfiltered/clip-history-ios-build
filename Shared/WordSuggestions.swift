import Foundation

/// A tap-to-complete suggestion. The title exactly describes what inserting the suffix
/// would produce, preserving the characters already typed. Never perform backspaces.
struct WordSuggestion: Equatable {
    let title: String
    let prefix: String
    let suffix: String
    fileprivate let beforeSnapshot: String
    fileprivate let afterSnapshot: String

    /// Recheck both cursor contexts when a previously displayed suggestion is tapped.
    /// The keyboard must additionally compare the originating documentIdentifier.
    func insertion(before: String?, after: String?, selection: String?) -> String? {
        guard let before = before,
              (selection ?? "").isEmpty,
              String(before.suffix(64)) == beforeSnapshot,
              String((after ?? "").prefix(32)) == afterSnapshot,
              !suffix.isEmpty else { return nil }
        if prefix.isEmpty {
            // A prediction inserts a whole word only into the still-matching
            // word-boundary context. Never replace existing host text.
            guard WordSuggestionEngine.nextWordKey(before: before, after: after) != nil else { return nil }
        } else {
            guard WordSuggestionEngine.activePrefix(before: before, after: after) == prefix else { return nil }
        }
        return suffix + ((after ?? "").isEmpty ? " " : "")
    }
}

/// Pure Swift on-device autocomplete and tap-to-insert next-word defaults. No network, no context persistence,
/// no auto-replacement. The dictionary is an original curated vocabulary:
/// frequently used English, Roman Hindi, Roman Gujarati and everyday tech terms.
final class WordSuggestionEngine {
    static let shared = WordSuggestionEngine()
    private struct Entry {
        let word: String
        let key: String
        let rank: Int
    }
    private let entries: [Entry]

    /// Additional user-provided words, if enabled by the app, appear ahead of the
    /// built-in vocabulary. The engine itself never learns or persists typed text.
    init(additionalWords: [String] = []) {
        var seen = Set<String>()
        var all: [Entry] = []
        for (rank, raw) in (additionalWords + Self.builtInWords).enumerated() {
            let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...48).contains(word.count),
                  word.first.map(Self.isRomanLetter) == true,
                  word.last.map(Self.isRomanLetter) == true,
                  word.allSatisfy({ Self.isRomanLetter($0) || $0 == "'" || $0 == " " || $0 == "-" })
            else { continue }
            let key = word.lowercased()
            guard seen.insert(key).inserted else { continue }
            all.append(Entry(word: word, key: key, rank: rank))
        }
        entries = all.sorted { $0.key < $1.key }
    }

    var vocabularyCount: Int { entries.count }

    fileprivate static func isRomanLetter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let c = character.unicodeScalars.first else { return false }
        return (65...90).contains(c.value) || (97...122).contains(c.value)
    }

    // No user text is persisted or sent anywhere by this engine. The following
    // table is a small, hand-curated deterministic list of everyday continuations.
    private static let nextWords: [String: [String]] = [
        "": ["I", "The", "You"],
        "hello": ["there", "how", "everyone"], "hi": ["there", "how", "everyone"],
        "hey": ["there", "how", "what"], "i": ["am", "think", "have"],
        "you": ["are", "can", "know"], "we": ["can", "are", "have"],
        "they": ["are", "have", "can"], "he": ["is", "has", "was"],
        "she": ["is", "has", "was"], "it": ["is", "was", "would"],
        "this": ["is", "was", "will"], "that": ["is", "was", "would"],
        "the": ["same", "best", "next"], "a": ["good", "new", "little"],
        "how": ["are", "is", "much"], "what": ["is", "are", "do"],
        "when": ["will", "can", "are"], "where": ["are", "is", "can"],
        "why": ["is", "are", "not"], "can": ["you", "I", "we"],
        "could": ["you", "I", "we"], "please": ["send", "let", "check"],
        "thank": ["you", "everyone", "God"], "thanks": ["for", "again", "bro"],
        "good": ["morning", "night", "luck"], "see": ["you", "the", "if"],
        "let": ["me", "us", "you"], "want": ["to", "the", "a"],
        "need": ["to", "a", "the"], "have": ["a", "you", "to"],
        "am": ["going", "not", "looking"], "is": ["the", "a", "not"],
        "are": ["you", "we", "they"], "will": ["be", "get", "do"],
        "going": ["to", "for", "out"], "to": ["the", "be", "get"],
        "for": ["the", "a", "you"], "and": ["I", "the", "you"],
        "in": ["the", "a", "my"], "on": ["the", "my", "a"],
        "my": ["phone", "work", "friend"], "your": ["time", "help", "phone"],
        "send": ["me", "the", "it"], "about": ["the", "it", "this"],
        "looking": ["for", "at", "forward"], "just": ["want", "need", "got"],
        "right": ["now", "here", "there"], "see you": ["soon", "tomorrow", "later"],
        "thank you": ["for", "so", "again"], "how are": ["you", "things", "they"],
        "i am": ["going", "not", "looking"], "i want": ["to", "the", "a"],
        // Roman Hindi and Gujarati defaults without any manual language switch.
        "mai": ["hoon", "kar", "to"], "main": ["hoon", "kar", "to"],
        "mujhe": ["ye", "bhi", "bas"], "aap": ["kaise", "kya", "bhi"],
        "tum": ["kaise", "kya", "bhi"], "kaise": ["ho", "hai", "hain"],
        "kya": ["hai", "kar", "hua"], "hai": ["na", "to", "kya"],
        "nahi": ["hai", "to", "kar"], "kar": ["raha", "do", "lo"],
        "kal": ["milte", "ko", "se"], "acha": ["hai", "theek", "to"],
        "kem": ["cho", "chho", "nahi"], "tame": ["kem", "shu", "kya"],
        "hu": ["chhu", "pan", "aaje"], "mane": ["khabar", "pan", "gamyu"],
        "shu": ["thayu", "karvu", "chhe"], "chhe": ["ne", "pan", "ke"],
        "chho": ["ne", "tame", "pan"], "majama": ["tame", "chhu", "pan"],
        "aaje": ["shu", "hu", "tame"], "kale": ["maliye", "aavjo", "tame"],
        "pachi": ["shu", "maliye", "kahish"], "saru": ["chhe", "to", "ne"],
        "kem cho": ["majama", "tame", "saru"], "tame kem": ["cho", "chho", "nahi"]
    ]
    private static let sensitiveWords: Set<String> = [
        "password", "passcode", "passwd", "otp", "pin", "secret", "credential",
        "credentials", "token", "apikey", "api-key", "api_token", "bearer", "authorization",
        "recovery", "seed", "private-key"
    ]

    private static func containsSensitiveCue(_ tokens: [String]) -> Bool {
        let last = tokens.suffix(3).map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        return last.contains(where: { sensitiveWords.contains($0) }) ||
            zip(last, last.dropFirst()).contains { $0.0 == "api" && $0.1 == "key" }
    }

    /// Only show whole-word suggestions at a genuine end-of-document word boundary.
    /// Unavailable, selected, email/URL, numeric, credential and interior contexts
    /// are deliberately excluded. No automatic insertion or context recording.
    fileprivate static func nextWordKey(before: String, after: String?) -> String? {
        guard (after ?? "").isEmpty else { return nil }
        if before.isEmpty { return "" }
        guard before.last?.isWhitespace == true else { return nil }
        let tokens = String(before.suffix(64)).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !containsSensitiveCue(tokens) else { return nil }
        guard let last = tokens.last else { return "" }
        // Dot/!/question mark after a Roman word begins another sentence.
        // Do not treat a dotted host, email, URL or numeric string as prose.
        let terminalPunctuation: Set<Character> = [".", "!", "?"]
        let bare = String(last.dropLast(last.last.map { terminalPunctuation.contains($0) } == true ? 1 : 0))
        guard (1...24).contains(bare.count), bare.first.map(isRomanLetter) == true,
              bare.last.map(isRomanLetter) == true,
              bare.allSatisfy({ isRomanLetter($0) || $0 == "'" }) else { return nil }
        if last.last.map({ terminalPunctuation.contains($0) }) == true || before.last?.isNewline == true {
            return ""
        }
        let pair = tokens.suffix(2).joined(separator: " ").lowercased()
        if nextWords[pair] != nil { return pair }
        return bare.lowercased()
    }

    private static func defaultNextWords(key: String) -> [String] {
        return nextWords[key] ?? ["and", "to", "the"]
    }

    /// Only ordinary Roman word suffixes, never email addresses, URLs, digits or
    /// words with a cursor inside them. Unavailable before-context means no suggestion.
    fileprivate static func activePrefix(before: String, after: String?) -> String? {
        if containsSensitiveCue(String(before.suffix(64)).split(whereSeparator: { $0.isWhitespace }).map(String.init)) { return nil }
        if let next = after?.first, next.isLetter || next.isNumber ||
            ["'", "’", "_", "-", "@", "/", "\\"].contains(next) { return nil }
        let token = String(before.suffix(64).reversed().prefix(while: { !$0.isWhitespace }).reversed())
        let leadingPunctuation: Set<Character> = ["(", "[", "{", "\"", "“", "‘"]
        let prefix = String(token.drop(while: { leadingPunctuation.contains($0) }))
        guard (1...32).contains(prefix.count),
              prefix.first.map(Self.isRomanLetter) == true,
              prefix.allSatisfy({ Self.isRomanLetter($0) || $0 == "'" || $0 == "-" })
        else { return nil }
        return prefix
    }

    func suggestions(before: String?, after: String?, selection: String?, limit: Int = 3) -> [WordSuggestion] {
        guard let before = before, (selection ?? "").isEmpty, limit > 0 else { return [] }
        guard let prefix = Self.activePrefix(before: before, after: after) else {
            guard let key = Self.nextWordKey(before: before, after: after) else { return [] }
            return Self.defaultNextWords(key: key).prefix(min(limit, 3)).map { word in
                WordSuggestion(title: word, prefix: "", suffix: word,
                               beforeSnapshot: String(before.suffix(64)),
                               afterSnapshot: String((after ?? "").prefix(32)))
            }
        }
        let query = prefix.lowercased()
        // All matching words form a contiguous interval of this sorted ASCII index.
        // Binary search avoids scanning the dictionary after every keystroke.
        var lo = 0
        var hi = entries.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if entries[mid].key < query { lo = mid + 1 } else { hi = mid }
        }
        let size = min(limit, 12)
        var best: [Entry] = []
        for entry in entries[lo...] {
            if !entry.key.hasPrefix(query) { break }
            // Exclude the unchanged prefix: every suggestion completes something.
            guard entry.key.count > query.count else { continue }
            let index = best.firstIndex(where: { $0.rank > entry.rank }) ?? best.endIndex
            if index < size {
                best.insert(entry, at: index)
                if best.count > size { best.removeLast() }
            }
        }
        let uppercase = prefix.count > 1 && prefix == prefix.uppercased()
        let beforeSnapshot = String(before.suffix(64))
        let afterSnapshot = String((after ?? "").prefix(32))
        return best.map { entry in
            let rawSuffix = String(entry.word.dropFirst(prefix.count))
            let suffix = uppercase ? rawSuffix.uppercased() : rawSuffix
            return WordSuggestion(title: prefix + suffix, prefix: prefix, suffix: suffix,
                                  beforeSnapshot: beforeSnapshot, afterSnapshot: afterSnapshot)
        }
    }

    /// Higher rows are deliberately ranked ahead of specialized vocabulary. This
    /// compact original list is shipped in the binary, not fetched from any service.
    private static let builtInWords: [String] = {
        let common = """
        the thanks this that there their then they them thank you your yours you're yourself yes yesterday yeah
        hello help helpful hey hi how however have has had happy happen happened happening here him his her
        what when where which who why will would with without within while whether want wanted wanting was were
        well went work working worked works worker world word words wonderful would willingly way ways wait waiting
        can can't cannot could couldn't come coming came complete completed completing completion computer
        please plan planned planning plans place places play playing player played point points possible probably
        good great going go gone gotta get gets getting got give given giving gave glad group groups
        morning tomorrow today tonight time times something some someone somewhere sometimes somehow soon
        sorry sure so see seeing seen saw say saying said send sent sending save saved saving same
        just join joined joining job jobs junior judge journey know knowing known knew keep keeping kept
        look looking looked looks like likely liked life live living love lovely loved let let's leave leaving
        left less least later late latest last long longer lost lose losing lot lots local location
        make making made maybe many much more most must might may mine me message messages messaging mess
        need needs needed needing never next new news nice night nights now nothing nobody not note notes
        okay ok okie only one once open opening opened options option own other others our ours
        really real right ready read reading reason reasons remember remembered remind reminder reply replied replying
        even every everyone everything everyday ever enough end ended ending enjoy enjoying enjoyed easy easier
        email emails enter entered exactly excited exciting experience experienced explain explained expected expecting
        think thinking thought thoughts thing things thank thankful thankyou try trying tried true trust
        take takes taking taken took talk talking talked tell telling told type typing typed text texts
        update updated updating useful use used uses using user users usual usually understands understand understood
        under until up upon usual useful useable urgent unable unavailable unless unknown
        first friend friends friendly feel feeling felt fine final finally finish finished finishing find found finding
        family father friday free fresh full fun funny forget forgot forgotten follow following followed
        better best because before begin beginning began believe believe it both bring brought back bad beautiful
        busy business build building built button buttons buy buying bought book books booking
        different difference difficult done doing does don't didn't day days daily date dates details detail decide
        decided deciding definitely definitely didn't do down during decision discuss discussion discussed
        question questions quite quick quickly quality Qualcomm qualification qualified quarter quit quiet
        of off often offer offered office official online offline old older okay opening original
        test tested testing tests tester team teams teammate teammates teamwork task tasks technical technology
        testflight github Google Microsoft Amazon Apple NVIDIA AMD Arm Bangalore Bengaluru Gujarat Ahmedabad Hindi Gujarati Hinglish Gujlish
        mobile phone app apps application applications keyboard keyboards clip clipboard cliphistory history history
        voice typing dictation dictate microphone audio model models suggestion suggestions suggest suggested
        lot little large language languages learning learned learn learner list lists link links linked
        meeting meetings meet met meeting minutes minute month months monday money moment morning miss missed mistake
        weekend weekends week weeks weekday wednesday wonderful workday working
        saturday sunday tuesday thursday friday january february march april june july august september october november december
        """
        let conversational = """
        hai hain hu hoon hone hona haiya kaise kaisa kaisi kaafi kaam kar karo kare karna karne karta karti karte
        karoge karunga karungi karke karlo karle karli karlen kar raha rahi rahe karna chahiye
        kal aaj ab abhi abhi tak par pe phir fir nahi nahin na no nahi yaar yar bhai bro dost dostana dosti
        kya kyu kyun kyon kaun kis kisko kisme kidhar kahan kahaan kab kabhi jab tab jo jaisa jaise jaisi
        main mein mai mujhe mujhko mujhse mera meri mere hum ham humne hamne hamara hamari tum tumhe tumhara tumhari
        aap aapko aapka aapki apna apni apne iska iski iske uska uski uske inka unka
        acha achha accha achi achhi acchi achhe acche thik theek theekhai sahi badhiya badiya mast
        bahut bohot bahot boht bilkul zaroor jarur shayad lagta lagti lagte laga lagi lage
        agar magar lekin toh to bas waise wese aise aisa aisi matlab actually basically
        bolo bol bolna bolne bata batao batana bataya bataye sun suno sunna suna samjha samjho samajh samajhna
        dekh dekho dekhna dekha dekhne dikha dikhao dikhana bhej bhejo bhejna bhejdo bheja
        gaya gayi gaye jana jaana jaane jaa jao jaaye aaya aayi aaye aana aane aa aao aane
        mil mila mili mile milna milte milenge milo milkar milke milne milti
        ghar gharpe gharwale bahar andar upar neeche niche yaha yahan waha wahan idhar udhar
        jaldi jald abhi aram aaram araam thoda thodi thode jyada zyada zara kam zindagi
        sab sabko sabse sabhi kuchh kuch kuchbhi koi koyi har hamesha hamesha kabhi
        raat subah shaam sham din dopahar waqt samay ghanta ghante mahina mahine saal hafte hafta
        khana khaana khane pani paani peena kha piye piya chai coffee nashta roti chawal
        shukriya dhanyavad dhanyavaad maaf maafi khush khushi pyar pyaar pasand achanak
        paise paisa kharcha ghum ghoom ghumna ghoomna chalo chal chalte chalna chalenge
        ruk ruko rukna aage peeche piche saath sath bina alag alagse pakka sach sachi
        kaamwali naukri naukari padhai padhna padha padho kitaab kitna kitni kitne itna itni itne utna utni
        hoga hogi honge hona hua hui hue hota hoti hote ho gaya ho gayi ho gaye ho jayega
        rakho rakhna rakha lena le lo lijiye laya layi laaye dena de do dediya diya diye
        poora pura puri poori puraane naya nayi naye naya member dikh raha ruk jao
        kem kemcho chho chhe che cho chu chhu chhun maja majama majamaa majani majanu saras saru sari
        kevu kevi kevo keva kevay shu su shu thayu su thayu shun kyare kyathi kya kyaare kyak kyank
        kale kaale aaje atyare atyar atu haju hajuy thodi thodu thoduk thoda ghanu ghani ghana
        mane tane tamne amne emne aapne apne ene ane pan hu hun tu tame te aa ae e aapde apde apdi apdu
        maru mari maro mara taru tari taro tara tamaru tamari tamaro tamara aapdu aapdi
        jau javanu javu java jase jashe jai jaie jaiye jaish jaishu aav aavo aavu aavanu aavse aavshe
        aavish aavishu avyu aavyu aavi aavya aavjo avjo gayu gayo gayi gaya gya
        karvu karva karvanu karvano karvani karsu karshu karish karis karo kari karine karyo karya karyu
        kariye kariye karjeje karje karjo karso karyo khabar khabarchhe khabarche kharekhar kharu
        nathi nath nathhi naathi nahi nai naa ha haa haan haji haji haave have hoy hovu hoye hase hashe hato hati hata hatu
        thavu thay thase thashe thayo thai thayu thayelu thayeli thayi thayela thaine
        bol bolvu bolo boljo bolse bolish keh kevu kehtu kahi kahyu kahe kehje kehjo
        jovu jojo jova joyu joye joi joie joisu jova jovanu jovano joiye
        gamyu game gamechhe gamse gamtu gamti gamta gamvanu gamto
        mali malse malshe malyu malva malvu malvanu maljo malishu maliye
        jamvanu jamvu jami jamyu jamva jamjo jamish jamya jamvani
        pachi pacchi pachhi pela pehla pehlu pahela pehli paheli pahelu aagal pachal
        ghar ghare gharna gharnu gharma gharwala bahar andar upar niche side
        vadhare vadhu ochhu ochha ochhi ghano ghana badha badhu badhi badhne badhane
        badle biju bija biji bijane bijo ek ekdam be tran char chaar panch chha saat aath nav das
        bov bahu bau bohu bahuj saras maja mast jordar zabardast jabarjast
        aatlu atlu aatla aatli ketlu ketla ketli etlu etla etli jetlu jetla jetli
        em kemtem tem aem aam aamaj aamto jya tya tyan tyaar tyare jyare jyan
        jo joi lo lai lesho levu leva levanu lidhu lidhel lidhela lidheli
        apo aapo aap aapi apyu aapyu aapish apish mokal moklo mokaljo mokalish mokalvu moklyu
        lakh lakhi lakho lakhjo lakhvu lakhvanu lakhyu vach vacho vachvu vachyu vachvanu
        samaj samj samjayu samjavyu samjavu samjho samjo samji samajvu
        sambhal sambhlo sambhalvu sambhlyu sambhaljo vaat vato vaatkar vaatkari vaatkarie
        puch pucho puchvu puchyu puchjo jaan janvu janyu jano jaanvu janjo
        vichar vicharu vicharvu vicharyu vicharo samay vakhat vakhte darroj roj roja
        savar sanj saanj raat divas diwas mahino mahina varas varsh athvadiyu athvadiya
        paisa rupiya rupiyo nokri naukri dhandho dhandha gharno college nokari bhai ben bhen dikra dikri mummy papa mumma didi
        dost mitra mitro family vhala vhalu ladku khushi dukhi hasi hasavu hasyo hassu
        vandho vandha vandhoche vaandho chinta tension taklif madad jankari vaat jawab prasna prashna
        aabhar abhar dhanyavaad sorry maaf maafkar maafkaro khotu khoto khoti sachu sachi sacho
        barabar barober barabarchhe ok chalse chal se chalshe chalvu chalyo chalti chalta
        """
        let broad = """
        able ability about above abroad absence absent absolute absolutely accept acceptable accepted access accessible
        accident accidental accompany accomplish according account accounts accurate accurately achieve achievement
        acknowledge across action actions active actively activity actual actually adapt add added adding addition
        address adjusted administration admit adopt advance advanced advantage advice advise advised affect affordable
        afraid after afternoon again against age agent agents ago agree agreed agreement ahead air airplane airport
        all almost alone along already also alternative although always amazing amount analysis analyze ancient angle
        angry animal announcement another answer answers anyone anything anyway anywhere apart apartment apology appear
        appears appearance apply applied applying appointment appreciate approach approval approve april area argue
        argument arise around arrive arrived arrival art article articles ask asked asking asleep aspect attend
        attendance attention attitude audience august author automatic automatically automation available avoid awake aware
        awesome awful background backup balance balanced bank banking base basic basically battery beach bear beat
        become becoming bedroom belong benefit besides beyond bigger bill billion birthday bit bits black blue board
        body bonus border born bother bottom box branch break breaking breakfast breathe brief briefly bright
        brilliant broad broken brother brown browser bug bugs burn bus button calculator call called calling camera
        cancel canceled cancelled cancellation candidate candidates capacity capital car care career careful carefully
        carry case cash catch caught cause caused certain certainly challenge change changed changes character
        charge charged cheap cheaper check checked checking chat choose choosing chose chosen city class classes
        clean clear cleared clearly client clients climb close closed closing clothes cloud code coding coder codec
        collect collected collection college color combination combine comfort comfortable common communicate communication
        community company compare comparison compete competition complaint complex complicated compose conclusion
        confirm confirmed conflict connect connected connecting connection consider considered constant contact contacts
        content context continue continued control conversation convert convinced convenient conversation cook cooking cool
        copy copied copying correct corrected correction cost costs count country couple course cover coverage
        crash crashed create created creating creative creator credit current currently cursor customer customers custom
        cut data database deadline dead deal debate december declare deep degree delay delayed delete deleted deleting
        deliver delivered delivery demand demo demonstrate department depend depends depth describe description design
        designed designing desire desktop despite determine device devices diet digital direct directly direction
        director dirty disable disabled discuss discussion dismiss display distance display document documentation
        download downloaded downloading draft draw drawing dream drive driving drop dropped due duplicate duration
        early earn earned earning earth edge edit edited editor education educational effect effective effort
        eight either element employee employees employer employment empty enable enabled encourage energy engine
        engineer engineering english entire environment equal especially essential establish event events exact example
        exchange excuse execute exercise exit expand expense expensive experiment expert express expression external
        extra extreme extremely face facility fact factor failure fair fairly fall falling familiar fantastic far
        fastest fast feature features feedback field file files filter filtered filtering finance financial firm
        fit fix fixed fixing flag floor flow focus focused folk font food force format formation former forward
        four frame fresh frontend function future gain game games gap general generally generation genuine gift
        global goal grade grateful green ground grow growing growth guard guide guided guidance guy guys habit
        half hand handle handling hardware head heading health healthy hear heard hearing heart heavy height held
        herself hidden hide high higher highest highlight highly him himself hire hired hiring hit hobby hold
        holding holiday home honest honestly hope hoped hopefully hospital host hotel hour human huge hundred
        idea ideal ideas identity image images immediate immediately impact implement implementation important
        improve improved improving improvement include included including increase increased independent indicate
        individual industry information input inside install installed installing instance instant instantly
        instead instruction instructions integrated integration intended interest interested interesting internal
        international internet interview interviewed interviews introduce introduction invest investment invite invited
        involving issue issued issues item items itself key keys kind kinds king knowledge lack land laptop
        larger leadership leading lead leads lean length level library light limit limited line linear linux
        listen listening load loaded loading logic longer lower machine maintain maintenance major majority
        manage managed management manager manual manually map market marketing material matter matters maximum
        meaning meaningful measure measured measurement media memory mention mentioned merge merged method middle
        minimum minor missing mixed mixture mode modern monitor monitoring mostly motive move moved moving multiple
        music must mutual name named nature nearly neat necessary negative net network networking normal normally
        number numbers objective observe obvious obviously occasion official operate operating operation opportunity
        optimization optimize optimized order ordered organize organized origin outside output overall page pages
        pain paper paragraph parent parents part parts partial particular particularly partner party pass passed
        passage password past path paths pause pay payment people percent percentage perfect perfectly perform
        performance period permission permissions personal perspective photo photos picture pictures piece platform
        political poor popular position positive possibility power practice practical prefer preference prepare
        prepared presenting presence present presentation press pressed pressure previous print privacy private
        process processed processing product production productivity profile program programming progress project
        projects proper properly provide provided provider public pull push pushed purpose put putting range rank
        rapid rate rather react reaction reach reached receive received recent recently recognize recommend
        recommended recommendation record recorded recording recover red reduce reference regular regularly
        related release released relevant remain remaining remote remove removed repeat repeated report reported
        request requested requests required requirement research researcher resolve resolved resource response
        responsibilities responsible result results resume retention return returned review reviewed revise risk
        role roles room rule rules run running salary sale sample schedule scheduled school screen scroll
        search searched searching second seconds section security secure select selected selection selecting
        sensitive sequence service services session set setting settings setup share shared sharing short shorter
        shortcut shortcuts should shouldn't show showed shown showing side sign signing similar simple simply
        single situation size skill skills slide slow slower small smaller smile smooth software solution solve
        solved solving sound source space speech speed split stable stage standard start started starting startup
        state statement status stay staying step steps still stock stop stopped stopping storage store stored
        strategy stream street strong structure student students study studied studying success successful
        successfully support supported switch switched switching system table tag tags target targeted taste teacher
        teaching technology temperature term terms terrible theme therefore third thorough though thread through
        thus tiny title tool tools top total touch touched training transfer transferred translate translation
        transport travel traveled treat treated tree trend trigger triggered trip trouble truly truth tune turn
        turned turning twice typical ultimately unavailable unique unit united universal university unlock upload
        uploaded uploading upper usage username value variation various version vertical video videos view viewed
        visible visit visited visits visual volume wait waited wake walk walking wall warm watch watching water
        wealth web website websites weekly weight welcome western whatever whenever wherever width window windows
        wireless wise wish wished within woman women wonder wondered writer writing written wrong wrote yellow young
        younger zero zoom
        """
        let tech = """
        architecture arm64 benchmark benchmarking benchmarks branch branches cache caches caching cpu cpus cpuperformance
        compiler compiling compiled flags firmware hardware software kernel performance profiling profiler pipeline
        pipelines pipeline latency throughput ipc cpi memory bandwidth instruction instructions execution execute
        outoforder prediction predictor predictors prefetch prefetcher register registers virtual virtualization
        vector vectors scalar simd cores multicore thread threads threading scheduling scheduler synchronization
        concurrency concurrent parallel parallelism parallelized power consumption frequency frequencies thermal
        throttling throttle topology numa process processes processor processors softwareengineer developer developers
        development deployment deploying backend frontend fullstack javascript typescript python swift swiftui
        objectivec ui uikit react nodejs node express codex chatgpt openai foundationmodel foundation models
        inference quantization quantized tokenizer tokens contextwindow transformer transformers embeddings embedding
        semantic search retrieval multimodal audioengine ondevice offlineonline asr whisper whisperkit
        transliteration transliterate language speechrecognition voiceover sideload sideloadly xcode
        workflow workflows githubactions artifact artifacts actions build buildfailed unsigned certificate signing
        profile provisioning entitlement entitlements extension extensions ipa simulator simulation tests unittest
        regression regressions reproducible reproducibility debug debugging debugger diagnostics logs logging
        trace tracing telemetry granularity metrics microarchitecture soc silicon chip chips validation verification
        zepto paytm qualcomm flipkart ericsson microsoft microsoftteams slack notion vercel railway
        mongodb supabase postgresql database queries querying sql schema migrations migration indexing
        """
        let phrases = """
        good morning|good night|good evening|thank you|thank you so much|thanks a lot|see you|see you tomorrow|take care|all good|sounds good|let me know|please let me know|by the way|of course|happy birthday|happy holidays|have a nice day|how are you|how is it going|no problem|no worries|on my way|talk to you later|can't wait|don't worry|looking forward|well done|great work|nice work|kem cho|kem chho|kem chhe|kem che|maja ma|maja maa|saru chhe|saras chhe|shu thayu|su thayu|shu kare chhe|shu kare che|mane khabar nathi|mane khabar chhe|mane game chhe|mane game che|tane khabar chhe|tane khabar che|barabar chhe|barabar che|vandho nathi|koi vandho nathi|aaje savare|kale maliye|pachhi maliye|pachi maliye|aavjo|aavu chhe|khub saras|ghanu saru|badhu saru|hu avu chhu|hu aavu chu|aapde maliye|aapde jaiye|thai gayu|thai jase|thayi jashe|thay chhe|thay che|karvu chhe|karvu che|javanu chhe|javanu che|jamyu ke nahi|khali vaat|kai vando nathi|kaise ho|kaise hain|kya haal hai|kya hua|kya kar rahe ho|kya karna hai|kya bataun|achha hai|accha hai|theek hai|thik hai|sahi hai|bilkul sahi|bahut achha|bohot achha|koi baat nahi|koi problem nahi|kal milte hain|phir milte hain|abhi aa raha|abhi aata hu|abhi aati hu|ho gaya|ho jayega|kar raha hu|kar rahi hu|kar rahe hain|karna hai|karna chahiye|lagta hai|lag raha hai|mujhe lagta hai|mujhe pata nahi|mujhe pata hai|maaf karna|chalo theek hai|ghar pe hu|ghar pe hoon|kaam ho gaya|kaam kar raha|jaa raha hu|jaa rahi hu
        """
        // Put conversational phrase completion ahead of rarer technical terms.
        func words(_ text: String) -> [String] {
            text.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
        }
        var result: [String] = words(common)
        let phraseWords: [String] = phrases.split(separator: "|").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        result.append(contentsOf: phraseWords)
        result.append(contentsOf: words(conversational))
        result.append(contentsOf: words(broad))
        result.append(contentsOf: words(tech))
        return result
    }()
}
