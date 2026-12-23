import Foundation
import Testing
@testable import DenKit

/// A cached answer is filed under the question, not under the credential that asked it.
///
/// Keying on the whole URL meant rotating the TMDB key silently orphaned every answer already cached — the
/// same questions asked again, because the string they were filed under had changed. den-edge's shared cache
/// drops the key before keying (`cache_key`, tmdb.rs) and so does the web app (`keyOf`, tmdbCache.ts); this
/// was the one place that kept it.
@Test func theCacheKeyDropsTheAPIKey() {
    let mine = URL(string: "https://api.themoviedb.org/3/movie/550?api_key=secret&append_to_response=credits")!
    let rotated = URL(string: "https://api.themoviedb.org/3/movie/550?api_key=rotated&append_to_response=credits")!

    #expect(CachingHTTPClient.cacheKey(for: mine) == CachingHTTPClient.cacheKey(for: rotated),
            "one question asked with two keys is one entry, so rotating a key keeps the cache")
    #expect(!CachingHTTPClient.cacheKey(for: mine).contains("secret"),
            "a credential is never part of what an answer is filed under")
    #expect(CachingHTTPClient.cacheKey(for: mine).contains("append_to_response=credits"),
            "everything that does change the answer is kept")
}

/// Only `api_key` is dropped. Every other URL keys exactly as it did, so this cannot quietly merge two
/// different questions onto one entry — which would serve the wrong body rather than merely re-fetch.
@Test func theCacheKeyKeepsEveryOtherURL() {
    let plain = URL(string: "https://api.themoviedb.org/3/movie/550")!
    #expect(CachingHTTPClient.cacheKey(for: plain) == plain.absoluteString)

    // An addon request carries no api_key at all and must be untouched.
    let addon = URL(string: "http://192.168.1.10:8080/cfg/stream/movie/tt0111161.json")!
    #expect(CachingHTTPClient.cacheKey(for: addon) == addon.absoluteString)

    // Two genuinely different questions stay apart.
    let english = URL(string: "https://api.themoviedb.org/3/movie/550?api_key=k&language=en")!
    let finnish = URL(string: "https://api.themoviedb.org/3/movie/550?api_key=k&language=fi")!
    #expect(CachingHTTPClient.cacheKey(for: english) != CachingHTTPClient.cacheKey(for: finnish))
}
