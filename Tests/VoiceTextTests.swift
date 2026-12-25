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
        print("PASS: automatic language default, casual Hindi/Gujarati Romanization and exact existing Latin text")
    }
}
