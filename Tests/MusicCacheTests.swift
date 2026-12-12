// Copyright (C) 2026 Moshroom. Licensed under GPLv3; see COPYING.
import Foundation

// No app, real cache, network, player or device is needed.
enum MoshLog {
  static func log(_ area: String, _ message: String) {}
}

@main
struct MusicCacheTests {
  static func main() throws {
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = scratch.appendingPathComponent("audio")
    let index = scratch.appendingPathComponent("index.json")
    let atlas = MoshifyTrack(host: "atlas", remotePath: "/music/same.mp3", fileName: "same.mp3", size: 2)
    let lab = MoshifyTrack(host: "lab", remotePath: atlas.remotePath, fileName: atlas.fileName, size: 2)
    precondition(atlas != lab && atlas.cacheKey != lab.cacheKey)
    let b = MoshifyTrack(host: "atlas", remotePath: "/music/b.mp3", fileName: "b.mp3", size: 2)
    let c = MoshifyTrack(host: "atlas", remotePath: "/music/c.mp3", fileName: "c.mp3", size: 2)
    // The two-track window can contain only the download being skipped.
    precondition(Moshify.trackAfterSkipping(atlas, in: [atlas, b], upcoming: [atlas], shuffle: false) == b)
    precondition(Moshify.trackAfterSkipping(atlas, in: [atlas, b], upcoming: [atlas], shuffle: true) == b)
    precondition(Moshify.trackAfterSkipping(c, in: [atlas, b, c], upcoming: [b, c], shuffle: false) == atlas)
    precondition(Moshify.trackAfterSkipping(c, in: [atlas, b, c], upcoming: [c, b], shuffle: true) == b)
    precondition(Moshify.trackAfterSkipping(atlas, in: [atlas], upcoming: [], shuffle: false) == nil)
    let atlasFolder = root.appendingPathComponent(atlas.host)
    try fm.createDirectory(at: atlasFolder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: scratch) }

    // Previous releases indexed only by path. Keep the existing name, bytes and metadata.
    let first = atlasFolder.appendingPathComponent("old-name.mp3")
    try Data([1, 2]).write(to: first)
    let legacy = MoshifyCache.Entry(remotePath: atlas.remotePath, fileName: first.lastPathComponent,
                                  size: 2, lastPlayed: nil, playCount: 6, duration: 123, host: atlas.host)
    try JSONEncoder().encode(["path-only": legacy]).write(to: index)
    let cache = MoshifyCache(root: root, index: index)
    precondition(cache.localURL(for: atlas) == first && cache.entries[atlas.cacheKey]?.playCount == 6)
    precondition(cache.duration(of: atlas) == 123 && !cache.isCached(lab))

    // A user-owned file visible in Files must survive a collision and a restart.
    let local = root.appendingPathComponent("lab/same.mp3")
    try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([9]).write(to: local)
    let other = cache.destinationURL(for: lab)
    precondition(other != local && other == cache.destinationURL(for: lab))
    try Data([3, 4]).write(to: other)
    cache.noteDownloaded(lab, at: other)
    cache.noteDuration(50, for: lab)
    cache.noteDuration(.infinity, for: lab)
    let again = MoshifyCache(root: root, index: index)
    precondition(again.totalSize == 4 && again.duration(of: lab) == 50)
    precondition(again.duration(of: atlas) == 123 && again.localURL(for: lab) == other)
    precondition(!again.canFit(incoming: .max, planned: 1, cap: 8, protected: []))
    precondition(again.canFit(incoming: 2, planned: 0, cap: 4, protected: [atlas.cacheKey]))
    again.purge(notIn: [], host: lab.host, folder: "/music")
    precondition(!again.isCached(lab) && again.isCached(atlas))
    precondition(fm.fileExists(atPath: first.path) && !fm.fileExists(atPath: other.path))

    let damaged = Data("invalid index".utf8)
    try damaged.write(to: index)
    let unreadable = MoshifyCache(root: root, index: index)
    precondition(unreadable.entries.isEmpty)
    let bytes = try Data(contentsOf: index)
    let userFile = try Data(contentsOf: local)
    precondition(bytes == damaged && userFile == Data([9]) && fm.fileExists(atPath: first.path))
    print("Music cache passed (host isolation, index migration, user files, eviction budget, damaged index)")
  }
}
