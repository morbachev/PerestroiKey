import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary

public enum PlaceNameConverter {
    public static func make() -> KanaKanjiConverter {
        guard let directory = Bundle.module.url(forResource: "PlaceDictionary", withExtension: nil),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent("louds/charID.chid").path) else {
            return KanaKanjiConverter.withDefaultDictionary()
        }
        return KanaKanjiConverter(dictionaryURL: directory)
    }
}
