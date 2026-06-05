import Testing
import PanoCore

/// App-target smoke tests. The deep engine coverage lives in PanoKitTests; this
/// just confirms the app links PanoKit and the engine reports a coherent state.
struct PanoOwlTests {
    @Test("App links PanoKit and the engine answers")
    func engineReachable() {
        let engine = PanoEngine()
        #expect(!engine.backendDescription.isEmpty)
    }
}
