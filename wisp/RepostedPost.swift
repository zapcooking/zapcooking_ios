import Foundation

/// The post a repost (NIP-18) is about. A repost can hold a copy of it, and always names it in
/// its `e` tag. The copy is used only when its author signed it and it's the post that is named.
/// Without one, the original is fetched by the tag.
nonisolated enum RepostedPost {
    private final class Copy {
        let post: NostrEvent?
        init(_ post: NostrEvent?) { self.post = post }
    }

    /// Lists ask for every repost on each update, and a signature takes time to check.
    /// NSCache is thread-safe.
    nonisolated(unsafe) private static let checked: NSCache<NSString, Copy> = {
        let cache = NSCache<NSString, Copy>()
        cache.countLimit = 2_000
        return cache
    }()

    /// The signed copy inside `repost`. Nil when there is none, and for other kinds.
    static func copy(in repost: NostrEvent) -> NostrEvent? {
        guard repost.kind == 6 || repost.kind == 16, !repost.content.isEmpty else { return nil }
        // By id and text: this is asked before the id is checked.
        let key = "\(repost.id) \(repost.content.hashValue)" as NSString
        if let known = checked.object(forKey: key) { return known.post }
        let post = signedCopy(in: repost)
        checked.setObject(Copy(post), forKey: key)
        return post
    }

    private static func signedCopy(in repost: NostrEvent) -> NostrEvent? {
        guard let post = NostrEvent.fromJSON(repost.content), post.id == post.id.lowercased() else { return nil }
        let named = repost.tags.filter { $0.count >= 2 && $0[0] == "e" }.map { $0[1] }
        guard named.isEmpty || named.contains(post.id), post.hasValidSignature() else { return nil }
        return post
    }

    /// The id and author of the post: from the copy, or else from the first `e` and `p` tags.
    static func reference(in repost: NostrEvent) -> (id: String, pubkey: String?)? {
        if let post = copy(in: repost) { return (post.id, post.pubkey) }
        guard let id = repost.tags.first(where: { $0.count >= 2 && $0[0] == "e" })?[1] else { return nil }
        return (id, repost.tags.first(where: { $0.count >= 2 && $0[0] == "p" })?[1])
    }

    /// A fetched original, checked like a copy.
    static func original(_ answer: NostrEvent?, id: String) -> NostrEvent? {
        guard let answer, answer.id == id, answer.hasValidSignature() else { return nil }
        return answer
    }
}
