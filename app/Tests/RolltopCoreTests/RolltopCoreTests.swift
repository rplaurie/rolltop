import RolltopCore
import Testing

@Test func coreVersionComesFromRust() {
    #expect(coreVersion().hasPrefix("rolltop-core "))
}
