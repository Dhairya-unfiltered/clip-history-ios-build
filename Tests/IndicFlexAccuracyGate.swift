import Foundation

/// Release gate for the real local model, not a mock. Expected failures must block release.
@main
struct IndicFlexAccuracyGate {
    static func samples(_ url: URL) throws -> [Float] {
        let bytes = [UInt8](try Data(contentsOf: url))
        guard bytes.count.isMultiple(of: 2) else { throw NSError(domain:"PCM",code:1) }
        var result: [Float] = []
        result.reserveCapacity(bytes.count / 2)
        for i in stride(from:0,to:bytes.count,by:2) {
            let low = UInt16(bytes[i])
            let high = UInt16(bytes[i+1]) << 8
            result.append(Float(Int16(bitPattern:low | high)) / 32768)
        }
        return result
    }
    static func words(_ text: String) -> [String] {
        let aliases = ["chotho":"chautho","char":"chaar","che":"chhe","aapna":"aapne","rebok":"reebok"]
        return text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.map { aliases[$0] ?? $0 }
    }
    static func edits(_ ref: [String], _ hyp: [String]) -> Int {
        var d=Array(0...hyp.count)
        for (i,a) in ref.enumerated() {
            var n=[i+1]
            for (j,b) in hyp.enumerated() {
                n.append(min(d[j+1]+1,n[j]+1,d[j]+(a==b ? 0 : 1)))
            }
            d=n
        }
        return d[hyp.count]
    }
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { fatalError("Supply model directory, fixtures directory") }
        let folder=URL(fileURLWithPath:CommandLine.arguments[1])
        let fixtures=URL(fileURLWithPath:CommandLine.arguments[2])
        let service=IndicFlexService()
        let cases:[(String,String,String)] = [
            ("english","please send the blue report tomorrow","tomorrow"),
            ("mixed-hi","kal main office meeting ke liye aaunga","aaunga"),
            ("mixed-gu","kale hu office meeting mate aavish","aavish"),
            ("real-gu2","have aapne chotho round chalu kari laie desi dil se","dil se"),
            ("real-gu3","to aapna ahiya char round pura thaya chhe aa chotho round hato desi dil se","dil se"),
            ("real-hi1","hari mohan jha yeh ek tarah se follower maane ja sakte hain premchand ke","premchand ke"),
            ("real-hi3","us pe likhi gayi thi themes pe likhi gayi thi woh alag hi ekdam level pe jata hai","jata hai"),
            ("real-en0","no experience","experience"),
            ("real-en2","i feel more positive and refreshed","refreshed"),
            ("real-en3","they have a multiple product of the same catalogue","catalogue"),
            ("real-en4","so yes definitely food trucks are always ahh more better option than restaurants","restaurants")
        ]
        var failures: [String] = [], total = 0, denominator = 0
        for (name,ref,tail) in cases {
            let pcm=try samples(fixtures.appendingPathComponent(name+".pcm"))
            let start=Date()
            let result=try await service.transcribe(samples:pcm,directory:folder) { _ in }
            let normalized=words(result.text), expected=words(ref)
            let error=edits(expected,normalized)
            total += error; denominator += expected.count
            print("QUALITY",name,"errors",error,"words",expected.count,"seconds",Date().timeIntervalSince(start),"transcript",result.text)
            if !normalized.joined(separator:" ").hasSuffix(tail) { failures.append(name+" lost end") }
            if result.completedWindows != result.totalWindows { failures.append(name+" incomplete window") }
            if result.text.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) || (0x0A80...0x0AFF).contains($0.value) }) { failures.append(name+" native-script leak") }
        }
        var paragraph:[Float]=[]
        for name in ["real-hi1","real-gu2","real-hi3","real-gu3"] {
            paragraph += try samples(fixtures.appendingPathComponent(name+".pcm"))
            paragraph += Array(repeating:0,count:16000)
        }
        let long=try await service.transcribe(samples:paragraph,directory:folder) { _ in }
        print("QUALITY LONG",Double(paragraph.count)/16000.0,long.text,long.languages)
        let normalizedLong=words(long.text).joined(separator:" ")
        for phrase in ["premchand","chalu","level","round hato"] where !normalizedLong.contains(phrase) {
            failures.append("long mixed recording lost "+phrase)
        }
        if long.completedWindows != long.totalWindows { failures.append("long mixed incomplete window") }
        do {
            _ = try await service.transcribe(samples:Array(repeating:0,count:32000),directory:folder) { _ in }
            failures.append("silence produced transcript")
        } catch {}
        let wer=Double(total)/Double(denominator)
        print("QUALITY WER",total,denominator,wer,"failures",failures)
        await service.release()
        if wer > 0.20 || !failures.isEmpty { throw NSError(domain:"IndicFlexAccuracyGate",code:1,userInfo:[NSLocalizedDescriptionKey:"Native ASR quality gate failed: "+failures.joined(separator:", ")]) }
    }
}
