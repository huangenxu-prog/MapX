import SwiftUI

@main
struct CarMapsApp: App {
    @State private var env = AppEnvironment.shared
    @State private var ready = TiandituKey.read() != nil
    @State private var key = ""
    @State private var keyError = false
    var body: some Scene {
        WindowGroup {
            if ready {
                MapScreen()
                    .environment(env)
                    .environment(env.packs)
                    .environment(env.navigation)
                    .environment(env.offline)
                    .environment(env.location)
                    .modelContainer(env.modelContainer)
                    .onAppear { env.location.requestAuthorization() }
            } else {
                Form {
                    Section("CarMaps × 天地图") {
                        SecureField("天地图 Key", text:$key).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("打开地图") {
                            let value = key.trimmingCharacters(in:.whitespacesAndNewlines)
                            keyError = !TiandituKey.save(value)
                            if !keyError { key = ""; ready = true }
                        }
                        if keyError { Text("Key 格式错误或无法保存").foregroundStyle(.red) }
                        Text("Key 仅保存在本机钥匙串。个人 IPA 可预先内置。")
                    }
                }
            }
        }
    }
}
