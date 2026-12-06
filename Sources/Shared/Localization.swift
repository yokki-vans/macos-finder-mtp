import Foundation

func localized(_ key: String) -> String {
    let main = Bundle.main
    let bundle: Bundle
    if let language = ProcessInfo.processInfo.environment["MTP_FINDER_LANGUAGE"],
       let path = main.path(forResource: language, ofType: "lproj"),
       let selected = Bundle(path: path) {
        bundle = selected
    } else {
        bundle = main
    }
    return bundle.localizedString(forKey: key, value: nil, table: nil)
}
