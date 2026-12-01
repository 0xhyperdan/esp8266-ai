import Foundation
import Dispatch

typealias Fn = @convention(c) (DispatchQueue, @escaping ([AnyHashable: Any]?) -> Void) -> Void

func stringValue(_ any: Any?) -> String {
    (any as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

func doubleValue(_ any: Any?) -> Double? {
    if let n = any as? NSNumber { return n.doubleValue }
    if let d = any as? Double { return d }
    return nil
}

func dateValue(_ any: Any?) -> Date? {
    if let d = any as? Date { return d }
    if let n = any as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue) }
    return nil
}

func dataValue(_ any: Any?) -> Data? {
    if let d = any as? Data { return d }
    if let d = any as? NSData { return d as Data }
    return nil
}

let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
guard let handle = dlopen(path, RTLD_NOW),
      let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else {
    print("{}")
    exit(0)
}
let fn = unsafeBitCast(sym, to: Fn.self)
let sem = DispatchSemaphore(value: 0)
var output: [String: Any] = [:]
fn(.main) { info in
    let info = info ?? [:]
    let now = Date()
    let timestamp = dateValue(info["kMRMediaRemoteNowPlayingInfoTimestamp"])
    let rate = doubleValue(info["kMRMediaRemoteNowPlayingInfoPlaybackRate"]) ?? 0
    let rawElapsed = doubleValue(info["kMRMediaRemoteNowPlayingInfoElapsedTime"]) ?? 0
    let duration = doubleValue(info["kMRMediaRemoteNowPlayingInfoDuration"]) ?? 0
    var elapsed = rawElapsed
    if rate > 0, let timestamp {
        elapsed += now.timeIntervalSince(timestamp) * rate
    }
    elapsed = duration > 0 ? max(0, min(duration, elapsed)) : max(0, elapsed)
    let artwork = dataValue(info["kMRMediaRemoteNowPlayingInfoArtworkData"])
    output = [
        "title": stringValue(info["kMRMediaRemoteNowPlayingInfoTitle"]),
        "artist": stringValue(info["kMRMediaRemoteNowPlayingInfoArtist"]),
        "album": stringValue(info["kMRMediaRemoteNowPlayingInfoAlbum"]),
        "playing": rate > 0.01,
        "elapsed": elapsed,
        "duration": duration,
        "artwork_b64": artwork?.base64EncodedString() ?? "",
    ]
    sem.signal()
}
RunLoop.main.perform { }
DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
    sem.signal()
}
while sem.wait(timeout: .now()) != .success {
    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
}
let data = (try? JSONSerialization.data(withJSONObject: output)) ?? Data("{}".utf8)
FileHandle.standardOutput.write(data)
