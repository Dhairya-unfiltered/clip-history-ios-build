import UIKit
import UniformTypeIdentifiers

final class PasteReceiverView: UIView {
    var onReceiveText: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.plainText.identifier, UTType.url.identifier])
        alpha = 0.01
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) {
            provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? NSString else { return }
                DispatchQueue.main.async {
                    self?.onReceiveText?(text as String)
                }
            }
            return
        }

        if let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSURL.self) }) {
            provider.loadObject(ofClass: NSURL.self) { [weak self] object, _ in
                guard let url = object as? NSURL else { return }
                DispatchQueue.main.async {
                    self?.onReceiveText?(url.absoluteString ?? "")
                }
            }
        }
    }
}

