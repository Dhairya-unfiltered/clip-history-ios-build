import Foundation

enum VoiceLanguage: String, CaseIterable, Identifiable {
    case automatic = "auto", english = "en", hinglish = "hi", gujlish = "gu"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Auto"
        case .english: return "English"
        case .hinglish: return "Hinglish"
        case .gujlish: return "Gujlish"
        }
    }
}


/// Local text-only rendering. Does not load an ASR engine or retain audio.
enum VoiceText {
    /// Preserve words already written in Roman/Latin script, including accents,
    /// spelling, names and English. Only transliterate Hindi/Gujarati runs.
    /// A small exact native-word lexicon improves familiar chat spellings, and
    /// ICU provides a non-generative fallback for unknown words.
    static func romanize(_ text: String, language: VoiceLanguage) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"[\u0900-\u0963\u0971-\u097F]+|[\u0A80-\u0AE5\u0AF0-\u0AFF]+"#) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: range).reversed() {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let word = String(text[swiftRange])
            result.replaceCharacters(in: match.range, with: romanWord(word))
        }
        // Indic sentence marks are not part of the word matches.
        return (result as String).replacingOccurrences(of: "।", with: ".")
            .replacingOccurrences(of: "॥", with: ".")
    }

    private static func romanWord(_ word: String) -> String {
        if let known = casualRomanWords[word] { return known }
        guard var roman = word.applyingTransform(.toLatin, reverse: false) else { return word }
        // ICU scholarly long a is often typed aa in ordinary Hindi/Gujarati
        // chats; retain it, and preserve the other Latin spelling choices.
        roman = roman.replacingOccurrences(of: "ā", with: "aa")
        roman = roman.applyingTransform(.stripDiacritics, reverse: false) ?? roman
        // A bare final consonant usually has no spoken schwa in these languages.
        if let scalar = word.unicodeScalars.last,
           ((0x0915...0x0939).contains(scalar.value) || (0x0A95...0x0AB9).contains(scalar.value)),
           roman.hasSuffix("a"), !roman.hasSuffix("aa") {
            roman.removeLast()
        }
        return roman.isEmpty ? word : roman
    }

    // Exact spelling mappings, not arbitrary text substitution or translation.
    private static let casualRomanWords: [String: String] = [
        "कल":"kal", "आज":"aaj", "अभी":"abhi", "मैं":"main", "में":"mein", "आप":"aap", "तुम":"tum", "हम":"hum",
        "है":"hai", "हैं":"hain", "हूँ":"hoon", "हूं":"hoon", "हां":"haan", "हाँ":"haan", "नहीं":"nahi", "ना":"na",
        "यह":"yeh", "वह":"woh", "ये":"ye", "वो":"wo", "क्या":"kya", "क्यों":"kyun", "कैसे":"kaise", "कब":"kab",
        "कहाँ":"kahan", "कहां":"kahan", "कौन":"kaun", "करना":"karna", "करता":"karta", "करती":"karti", "करो":"karo",
        "कर":"kar", "जाना":"jaana", "जाते":"jaate", "जा":"ja", "आया":"aaya", "आ":"aa", "चलो":"chalo",
        "सकता":"sakta", "सकती":"sakti", "होगा":"hoga", "होगी":"hogi", "ठीक":"theek", "अच्छा":"achha",
        "बहुत":"bahut", "थोड़ा":"thoda", "चाहिए":"chahiye", "रहेगा":"rahega", "रहे":"rahe", "रहा":"raha",
        "रही":"rahi", "वाला":"wala", "वाली":"wali", "मुझे":"mujhe", "मेरा":"mera", "तेरा":"tera", "तुम्हारा":"tumhara",
        "अपना":"apna", "अपने":"apne", "उसको":"usko", "उसने":"usne", "किया":"kiya", "बात":"baat", "बताना":"batana",
        "समझ":"samajh", "पता":"pata", "अगला":"agla", "ऑफिस":"office", "ऑफ़िस":"office", "मीटिंग":"meeting",
        "प्रोजेक्ट":"project", "रिपोर्ट":"report", "टीम":"team", "फोन":"phone", "फ़ोन":"phone", "कॉल":"call",
        "कंपनी":"company", "कम्पनी":"company", "मैसेज":"message", "मेसेज":"message", "प्लान":"plan", "अपडेट":"update",
        "કાલે":"kale", "આજે":"aaje", "અત્યારે":"atyare", "હું":"hu", "તમે":"tame", "તું":"tu", "અમે":"ame", "આપણે":"aapne",
        "છે":"chhe", "છો":"chho", "છું":"chhu", "હા":"ha", "ના":"na", "નહીં":"nahi", "નથી":"nathi",
        "શું":"shu", "કેમ":"kem", "ક્યારે":"kyare", "ક્યાં":"kya", "કોણ":"kon", "કરવું":"karvu", "કરવાનું":"karvanu",
        "કરો":"karo", "કરું":"karu", "કર્યો":"karyo", "કરી":"kari", "કરે":"kare", "જવું":"javu", "જવાનું":"javanu",
        "જવાનો":"javano", "જઈએ":"jaie", "જાઓ":"jao", "ગયો":"gayo", "ગઈ":"gai", "ગયા":"gaya", "આવો":"aavo",
        "સારું":"saru", "સરસ":"saras", "બહુ":"bahu", "ઘણું":"ghanu", "થોડું":"thodu", "જોઈએ":"joie", "મને":"mane",
        "મારી":"mari", "મારું":"maru", "મારો":"maro", "તારી":"tari", "તારું":"taru", "તારો":"taro",
        "બોલો":"bolo", "બોલું":"bolu", "પછી":"pachhi", "પહેલા":"pehla", "હવે":"have", "માટે":"mate", "અને":"ane",
        "પણ":"pan", "તો":"to", "કહે":"kahe", "કહ્યું":"kahyu", "વાત":"vaat", "બસ":"bas", "જેમ":"jem", "એવું":"evu",
        "તમને":"tamne", "તમારું":"tamaru", "આપનો":"aapno", "ઓફિસ":"office", "મીટિંગ":"meeting", "પ્રોજેક્ટ":"project",
        "રિપોર્ટ":"report", "ટીમ":"team", "ફોન":"phone", "કૉલ":"call", "કોલ":"call", "કંપની":"company",
        "મેસેજ":"message", "પ્લાન":"plan", "અપડેટ":"update"
    ]
}
