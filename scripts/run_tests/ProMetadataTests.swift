import Foundation

func runProMetadataTests() {
    // ─── EP/Single suffix stripping ───────────────────────────────────────────────
    // Replicates strippingEpAndSingleSuffixFromAlbumIfPresent() from Track.swift.

    section("Pro · EP/Single suffix stripping")

    func stripEpSingleSuffix(from album: String) -> String? {
        let trimmed = album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let suffixes = ["- EP", "- Single"]
        for suffix in suffixes {
            if trimmed.hasSuffix(suffix) {
                let stripped = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return stripped.isEmpty ? nil : stripped
            }
        }
        return trimmed
    }

    expect("strips '- EP' suffix",       stripEpSingleSuffix(from: "Folklore - EP") == "Folklore",
           detail: "got '\(stripEpSingleSuffix(from: "Folklore - EP") ?? "nil")'")
    expect("strips '- Single' suffix",   stripEpSingleSuffix(from: "Circles - Single") == "Circles",
           detail: "got '\(stripEpSingleSuffix(from: "Circles - Single") ?? "nil")'")
    expect("leaves plain album name",    stripEpSingleSuffix(from: "Album Name") == "Album Name",
           detail: "got '\(stripEpSingleSuffix(from: "Album Name") ?? "nil")'")
    expect("'EP' as prefix is kept",     stripEpSingleSuffix(from: "EP Recordings") == "EP Recordings",
           detail: "got '\(stripEpSingleSuffix(from: "EP Recordings") ?? "nil")'")
    expect("strips with extra whitespace", stripEpSingleSuffix(from: "  My Album - EP  ") == "My Album",
           detail: "got '\(stripEpSingleSuffix(from: "  My Album - EP  ") ?? "nil")'")
    expect("suffix-only album becomes nil", stripEpSingleSuffix(from: "- EP") == nil && stripEpSingleSuffix(from: "- Single") == nil)

    // ─── Album artist substitution ────────────────────────────────────────────────
    // Replicates usableAlbumArtistForArtistSubstitution(_:isCompilation:) from Track.swift.

    section("Pro · Album artist substitution")

    func usableAlbumArtist(_ albumArtist: String?, isCompilation: Bool?) -> String? {
        guard let trimmed = albumArtist?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        guard trimmed.compare("Various Artists", options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame else {
            return nil
        }
        return trimmed
    }

    expect("uses albumArtist when available",    usableAlbumArtist("The Band", isCompilation: nil) == "The Band")
    expect("returns nil for nil albumArtist",    usableAlbumArtist(nil, isCompilation: nil) == nil)
    expect("returns nil for empty albumArtist",  usableAlbumArtist("   ", isCompilation: nil) == nil)
    expect("compilations use albumArtist",       usableAlbumArtist("The Band", isCompilation: true) == "The Band")
    expect("'Various Artists' is nil",           usableAlbumArtist("Various Artists", isCompilation: nil) == nil)
    expect("'various artists' (lowercase) nil",  usableAlbumArtist("various artists", isCompilation: nil) == nil)
    expect("non-compilation uses albumArtist",   usableAlbumArtist("The Band", isCompilation: false) == "The Band")

    // ─── First-artist-only parsing ───────────────────────────────────────────────

    section("Pro · First artist only parsing")

    func firstArtistOnly(from artist: String) -> String? {
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedArtist.isEmpty else { return nil }

        let separators: [Character] = ["&", ","]
        var earliestSeparatorIndex: String.Index?

        for separator in separators {
            guard let index = trimmedArtist.firstIndex(of: separator) else { continue }
            if let currentEarliest = earliestSeparatorIndex {
                if index < currentEarliest {
                    earliestSeparatorIndex = index
                }
            } else {
                earliestSeparatorIndex = index
            }
        }

        guard let splitIndex = earliestSeparatorIndex else {
            return trimmedArtist == artist ? nil : trimmedArtist
        }

        let firstArtist = trimmedArtist[..<splitIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !firstArtist.isEmpty else { return nil }
        return firstArtist == artist ? nil : firstArtist
    }

    expectEqual("ampersand keeps only first artist", firstArtistOnly(from: "Lady Gaga & Doechii"), "Lady Gaga")
    expectEqual("comma keeps only first artist", firstArtistOnly(from: "Lady Gaga, Doechii"), "Lady Gaga")
    expectEqual("no separator is unchanged", firstArtistOnly(from: "Lady Gaga"), nil)
    expectEqual("leading and trailing whitespace are trimmed", firstArtistOnly(from: "  Lady Gaga  "), "Lady Gaga")
    expectEqual("empty leading segment is ignored", firstArtistOnly(from: ", Doechii"), nil)

    // ─── Track dedup key (libraryIdentityKey) ────────────────────────────────────
    // Replicates stableLibraryIdentity from Track.swift.

    section("Track · libraryIdentityKey fallback chain")

    func stableLibraryIdentity(persistentID: UInt64?, playbackStoreID: String?, artist: String, title: String, album: String?) -> String {
        func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if let persistentID, persistentID != 0 {
            return "pid:\(persistentID)"
        }
        if let playbackStoreID {
            let trimmed = playbackStoreID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return "sid:\(trimmed.lowercased())" }
        }
        let albumValue = album.map(norm) ?? ""
        return "meta:\(norm(artist))|\(norm(title))|\(albumValue)"
    }

    let keyWithPID    = stableLibraryIdentity(persistentID: 42, playbackStoreID: "sid1", artist: "A", title: "T", album: "Al")
    let keyWithSID    = stableLibraryIdentity(persistentID: nil, playbackStoreID: "sid1", artist: "A", title: "T", album: "Al")
    let keyWithMeta   = stableLibraryIdentity(persistentID: nil, playbackStoreID: nil, artist: "Artist", title: "Title", album: "Album")
    let keyWithMetaLo = stableLibraryIdentity(persistentID: nil, playbackStoreID: nil, artist: "ARTIST", title: "TITLE", album: "ALBUM")

    expect("persistentID takes priority",            keyWithPID == "pid:42",              detail: "got '\(keyWithPID)'")
    expect("playbackStoreID used when no pid",       keyWithSID == "sid:sid1",            detail: "got '\(keyWithSID)'")
    expect("meta key uses normalized components",    keyWithMeta == "meta:artist|title|album", detail: "got '\(keyWithMeta)'")
    expect("meta key is case-insensitive",           keyWithMeta == keyWithMetaLo,        detail: "meta='\(keyWithMeta)' metaLo='\(keyWithMetaLo)'")
    expect("persistentID=0 falls through to sid",   stableLibraryIdentity(persistentID: 0, playbackStoreID: "x", artist: "A", title: "T", album: nil) == "sid:x")
    expect("empty sid falls through to meta",        stableLibraryIdentity(persistentID: nil, playbackStoreID: "  ", artist: "A", title: "T", album: nil) == "meta:a|t|")
}
