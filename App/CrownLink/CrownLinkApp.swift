import SwiftUI

@main
struct CrownLinkApp: App {
    @State private var model = SessionModel()
    @State private var link = LinkModel()

    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView()
                    .tabItem { Label("Files", systemImage: "doc.on.doc") }
                LinkView()
                    .tabItem { Label("Link", systemImage: "link") }
            }
            .environment(model)
            .environment(link)
            .task { link.start() }
        }
    }
}
