import SwiftUI

@main
struct AmapHarvestApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { url in
                    // 「文件」App 里分享 GPX → 用本 App 打开
                    GPXImportBus.receive(url: url)
                }
        }
    }
}
