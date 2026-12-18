/// The application name comes from the reviewed MacApp, never from screen text.
public enum WrittenGuide {
    public static func caption(app: String, hindi: Bool) -> String {
        hindi ? "कैनोपी \(app) की विंडो दिखा रहा है।" : "Canopy is pointing to the \(app) window."
    }
}
