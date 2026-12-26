import Foundation

@main struct VoiceTextTests {
    static func main() {
        precondition(VoiceLanguage.allCases.first == .automatic)
        precondition(VoiceText.romanize("कल office जाना है",language:.automatic) == "kal office jaana hai")
        precondition(VoiceText.romanize("કાલે office જવું છે",language:.automatic) == "kale office javu chhe")
        let english = "Please send the blue report tomorrow. café 🚀"
        precondition(VoiceText.romanize(english,language:.automatic) == english)
        let mixed = "હવે office meeting છે, कल report देना है।"
        let result=VoiceText.romanize(mixed,language:.automatic)
        precondition(result.contains("office meeting") && result.contains("report"))
        precondition(!result.unicodeScalars.contains{ (0x0900...0x097F).contains($0.value) || (0x0A80...0x0AFF).contains($0.value) })
        let exact = ["હું આજે office માં છું": "hu aaje office maan chhu",
                     "ગુજરાતી અને Hindi": "Gujarati ane Hindi",
                     "कल report देना है।": "kal report dena hai.",
                     "સમય ૨૩ અને १२": "samay 23 ane 12",
                     "મોકલો‍please": "mokloplease",
                     "é café 👩🏽‍💻": "é café 👩🏽‍💻"]
        for (native, expected) in exact {
            let actual = VoiceText.romanize(native, language: .automatic)
            precondition(actual == expected, "\(native) -> \(actual), expected \(expected)")
        }
        // Exhaustively ensure every native-script code point is removed from
        // output, including digits, combining marks and rarely seen letters.
        for bounds in [0x0900...0x097F, 0x0A80...0x0AFF] {
            for scalar in bounds.compactMap(Unicode.Scalar.init) {
                let output = VoiceText.romanize("test " + String(scalar) + " hello", language: .automatic)
                precondition(!VoiceText.hasNativeScript(output))
            }
        }
        precondition(VoiceText.romanize("ક્‍ષેત્ર અને प्रोजेक्ट",language:.automatic) == "kshetr ane project")
        print("PASS: automatic language default, casual Hindi/Gujarati Romanization and exact existing Latin text")
    }
}
