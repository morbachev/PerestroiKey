import Core
import Foundation

protocol StringConfigItem: ConfigItem<String> {}

extension StringConfigItem {
    var value: String {
        get {
            UserDefaults.standard.string(forKey: Self.key) ?? ""
        }
        nonmutating set {
            UserDefaults.standard.set(newValue, forKey: Self.key)
        }
    }
}

extension Config {
    struct OpenAiApiKey: StringConfigItem {
        // 公式版や他の独自ビルドの Keychain 項目を共有しない。
        static let key = "\(Bundle.main.bundleIdentifier ?? "dev.perestroikey.inputmethod.PerestroiKey").preference.OpenAiApiKey"

        private static var cachedValue: String = ""
        private static var isLoaded: Bool = false

        // keychainで保存
        var value: String {
            get {
                if !Self.isLoaded {
                    Task {
                        Self.cachedValue = await KeychainHelper.read(key: Self.key) ?? ""
                        Self.isLoaded = true
                    }
                }
                return Self.cachedValue
            }
            nonmutating set {
                Self.cachedValue = newValue
                Task {
                    await KeychainHelper.save(key: Self.key, value: newValue)
                }
            }
        }

        // 初期化時にKeychainから値を読み込む
        static func loadFromKeychain() async {
            cachedValue = await KeychainHelper.read(key: key) ?? ""
            isLoaded = true
        }
    }
}
