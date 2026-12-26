import Testing

struct ThrowawayBrokenTests {
    @Test func deliberatelyBroken() { #expect(1 == 2) }
}
