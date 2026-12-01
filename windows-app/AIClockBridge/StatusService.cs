using System.Text.Json;

namespace AIClockBridge;

/// Minimal heartbeat consumed by the clock over HTTP and USB.
sealed class StatusService
{
    public byte[] Snapshot(bool musicPlaying) =>
        JsonSerializer.SerializeToUtf8Bytes(new
        {
            ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            music_playing = musicPlaying,
        });
}
