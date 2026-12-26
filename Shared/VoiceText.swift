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
    /// Roman output is a contract, including when ICU transliteration or a host
    /// grapheme boundary behaves differently on an iPhone. Preserve every
    /// already-Latin character verbatim; turn Indic runs into ordinary chat
    /// spelling with a deterministic Unicode-scalar mapping.
    static func romanize(_ text: String, language: VoiceLanguage) -> String {
        var output = ""
        var run: [Unicode.Scalar] = []
        var base: UInt32?
        func flush() {
            guard let script = base, !run.isEmpty else { return }
            let word = String(String.UnicodeScalarView(run))
            output += romanWord(word, base: script)
            run.removeAll(keepingCapacity: true)
            base = nil
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x0964 || v == 0x0965 || v == 0x0970 || v == 0x0AF0 { flush(); output += "."; continue }
            if (0x0966...0x096F).contains(v) { flush(); output += String(v - 0x0966); continue }
            if (0x0AE6...0x0AEF).contains(v) { flush(); output += String(v - 0x0AE6); continue }
            let block: UInt32? = (0x0900...0x097F).contains(v) ? 0x0900 :
                                 (0x0A80...0x0AFF).contains(v) ? 0x0A80 : nil
            if let block = block {
                if base != block { flush(); base = block }
                run.append(scalar)
            } else if base != nil && (v == 0x200C || v == 0x200D) {
                // Joiners following Indic letters are shaping controls, not speech.
                continue
            } else {
                flush()
                output.unicodeScalars.append(scalar)
            }
        }
        flush()
        return output
    }

    static func hasNativeScript(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x0900...0x097F).contains($0.value) || (0x0A80...0x0AFF).contains($0.value)
        }
    }

    private static func romanWord(_ word: String, base: UInt32) -> String {
        let normalized = word.precomposedStringWithCanonicalMapping
        if let known = casualRomanWords[normalized] ?? casualRomanWords[word] { return known }
        var out = ""
        var pending: String?
        func finishConsonant(_ vowel: String) {
            if let c = pending { out += c + vowel; pending = nil }
        }
        for scalar in normalized.unicodeScalars {
            let off = scalar.value - base
            if let c = consonants[off] {
                finishConsonant("a")
                pending = c
            } else if let vowel = vowelSigns[off] {
                if pending != nil { finishConsonant(vowel) } else { out += vowel }
            } else if let vowel = independentVowels[off] {
                finishConsonant("a")
                out += vowel
            } else if off == 0x4D {
                finishConsonant("") // virama: no inherent vowel
            } else if off == 0x3C {
                if let c = pending { pending = nuktaVariants[c] ?? c }
            } else if off == 0x01 || off == 0x02 {
                finishConsonant("a")
                out += "n"
            } else if off == 0x03 {
                finishConsonant("a")
                out += "h"
            } else if (0x66...0x6F).contains(off) {
                finishConsonant("")
                out += String(off - 0x66)
            } else if off == 0x3D {
                finishConsonant("a")
                out += "'"
            } else if off == 0x50 {
                finishConsonant("a")
                out += "om"
            } else if off == 0x70 {
                finishConsonant("")
                out += "."
            }
            // Reserved encodings, Vedic accent marks and shaping-only glyphs
            // do not represent a spoken word and must never leak native script.
        }
        // Spoken Hindi/Gujarati usually elide the final inherent schwa.
        finishConsonant("")
        return out
    }

    private static let consonants: [UInt32: String] = [
        0x15:"k",0x16:"kh",0x17:"g",0x18:"gh",0x19:"ng",
        0x1A:"ch",0x1B:"chh",0x1C:"j",0x1D:"jh",0x1E:"ny",
        0x1F:"t",0x20:"th",0x21:"d",0x22:"dh",0x23:"n",
        0x24:"t",0x25:"th",0x26:"d",0x27:"dh",0x28:"n",0x29:"n",
        0x2A:"p",0x2B:"ph",0x2C:"b",0x2D:"bh",0x2E:"m",0x2F:"y",
        0x30:"r",0x31:"r",0x32:"l",0x33:"l",0x34:"l",0x35:"v",
        0x36:"sh",0x37:"sh",0x38:"s",0x39:"h",
        0x58:"q",0x59:"kh",0x5A:"gh",0x5B:"z",0x5C:"r",0x5D:"rh",0x5E:"f",0x5F:"y"
    ]
    private static let vowelSigns: [UInt32: String] = [
        0x3E:"aa",0x3F:"i",0x40:"i",0x41:"u",0x42:"u",0x43:"ri",0x44:"ri",
        0x45:"e",0x46:"e",0x47:"e",0x48:"ai",0x49:"o",0x4A:"o",0x4B:"o",
        0x4C:"au",0x55:"e",0x56:"u",0x57:"u",0x62:"li",0x63:"li"
    ]
    private static let independentVowels: [UInt32: String] = [
        0x04:"a",0x05:"a",0x06:"aa",0x07:"i",0x08:"i",0x09:"u",0x0A:"u",
        0x0B:"ri",0x0C:"li",0x0D:"e",0x0E:"e",0x0F:"e",0x10:"ai",
        0x11:"o",0x12:"o",0x13:"o",0x14:"au",0x60:"ri",0x61:"li"
    ]
    private static let nuktaVariants = ["k":"q","kh":"kh","g":"gh","j":"z","d":"r","dh":"rh","ph":"f","y":"y"]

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
        "મેસેજ":"message", "પ્લાન":"plan", "અપડેટ":"update",
        "ગુજરાતી":"Gujarati", "હિન્દી":"Hindi", "અંગ્રેજી":"English", "બરાબર":"barabar", "કરશે":"karshe", "કરશો":"karsho",
        "તમારી":"tamari", "તમારો":"tamaro", "આપેલું":"aapelu", "જ્યારે":"jyare", "ત્યાર":"tyar", "ત્યારે":"tyare",
        "બધું":"badhu", "બધા":"badha", "બધાને":"badhane", "એક":"ek", "બે":"be", "ત્રણ":"tran", "ચાર":"char",
        "ખબર":"khabar", "નવું":"navu", "નવો":"navo", "સમય":"samay", "વચ્ચે":"vachche", "શકું":"shaku",
        "હમણાં":"hamna", "થઈ":"thai", "થયું":"thayu", "થવાનું":"thavanu", "રહ્યું":"rahyu", "રહેવું":"rahevu",
        "વાંચવું":"vanchvu", "લખવું":"lakhvu", "લખ્યું":"lakhyu", "મોકલવું":"mokalvu", "મોકલો":"moklo", "મોકલી":"mokli",
        "देना":"dena", "दिया":"diya", "दो":"do", "लेना":"lena", "लिया":"liya", "और":"aur", "लेकिन":"lekin", "अगर":"agar",
        "फिर":"phir", "पहले":"pehle", "बाद":"baad", "आजकल":"aajkal", "काफी":"kaafi", "करेंगे":"karenge",
        "हिंदी":"Hindi", "गुजराती":"Gujarati", "अंग्रेजी":"English", "अंग्रेज़ी":"English", "लिखना":"likhna", "भेजना":"bhejna"
    ]
}
