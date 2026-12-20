import Foundation
import LidAwakeCore

/// Whether the settings show the LidAwake Pro row, and where it leads. Pro is released for
/// Apple silicon only.
enum ProOffer {
    static let isShown = false

    static var page: URL {
        ProOfferLink.page(language: Bundle.main.preferredLocalizations.first)
    }
}
