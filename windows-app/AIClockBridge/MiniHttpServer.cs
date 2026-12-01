using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Globalization;

namespace AIClockBridge;

// Port of the Swift Network.framework server: a tiny HTTP/1.1 listener on
// 0.0.0.0:<port>. Raw TcpListener instead of HttpListener because binding
// HttpListener to non-localhost prefixes needs an admin urlacl — a plain
// socket doesn't (only the usual firewall prompt on first run).
sealed class MiniHttpServer : IDisposable
{
    readonly int _port;
    readonly Dictionary<string, Func<byte[]>> _routes;
    readonly Dictionary<string, Func<byte[]>> _binaryRoutes;
    readonly Dictionary<string, Func<byte[], byte[]>> _postRoutes;
    TcpListener _listener;
    readonly CancellationTokenSource _stop = new();
    internal int BoundPort => ((IPEndPoint)_listener.LocalEndpoint).Port;

    /// Called with (path, remoteIP) for every request. The ESP8266 polls
    /// /status constantly, so this is how the app learns the device's LAN
    /// address without any scanning.
    public Action<string, string> OnRequest;

    public MiniHttpServer(int port,
                          Dictionary<string, Func<byte[]>> routes,
                          Dictionary<string, Func<byte[]>> binaryRoutes = null,
                          Dictionary<string, Func<byte[], byte[]>> postRoutes = null)
    {
        _port = port;
        _routes = routes;
        _binaryRoutes = binaryRoutes ?? new();
        _postRoutes = postRoutes ?? new();
    }

    public void Start()
    {
        _listener = new TcpListener(IPAddress.Any, _port);
        _listener.Start();
        Task.Run(AcceptLoop);
    }

    public void Dispose()
    {
        _stop.Cancel();
        _listener?.Stop();
    }

    async Task AcceptLoop()
    {
        var token = _stop.Token;
        while (!token.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync(token);
            }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException)
            {
                return; // listener stopped
            }
            catch
            {
                // A transient accept failure must not silently kill the only
                // local service; back off and keep listening.
                if (token.IsCancellationRequested) return;
                await Task.Delay(100);
                continue;
            }
            _ = Handle(client);
        }
    }

    async Task Handle(TcpClient client)
    {
        using (client)
        {
            client.ReceiveTimeout = 10_000;
            client.SendTimeout = 10_000;
            NetworkStream stream;
            try
            {
                stream = client.GetStream();
            }
            catch
            {
                return;
            }

            // The clock polls this service every second. A 64 KB scratch
            // buffer plus List/ToArray copies per request was needless churn;
            // start small and grow only for unusually large headers.
            var headerBuffer = new byte[8192];
            int headerLength = 0;
            int headerEnd = -1;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            timeout.CancelAfter(TimeSpan.FromSeconds(10));
            var ct = timeout.Token;
            try
            {
                // read until end of headers
                while (headerEnd < 0)
                {
                    if (headerLength == headerBuffer.Length)
                    {
                        if (headerBuffer.Length >= 32_768) return;
                        Array.Resize(ref headerBuffer, headerBuffer.Length * 2);
                    }
                    int n = await stream.ReadAsync(headerBuffer.AsMemory(headerLength), ct);
                    if (n <= 0) return;
                    headerLength += n;
                    headerEnd = FindHeaderEnd(headerBuffer, headerLength);
                }

                var header = Encoding.UTF8.GetString(headerBuffer, 0, headerEnd);
                var headerLines = header.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
                var parts = (headerLines.Length > 0 ? headerLines[0] : "").Split(' ');
                var method = parts.Length >= 1 ? parts[0].ToUpperInvariant() : "GET";
                var path = parts.Length >= 2 ? parts[1] : "/";

                int? declaredLength = null;
                foreach (var line in headerLines)
                {
                    if (line.StartsWith("content-length:", StringComparison.OrdinalIgnoreCase))
                    {
                        if (!int.TryParse(line["content-length:".Length..].Trim(), NumberStyles.None,
                                CultureInfo.InvariantCulture, out var length) || length > 1_000_000 ||
                            (declaredLength.HasValue && declaredLength != length)) return;
                        declaredLength = length;
                    }
                }

                int bodyStart = headerEnd + 4;
                int contentLength = declaredLength ?? 0;
                byte[] requestBody = Array.Empty<byte>();
                if (method == "POST" && contentLength > 0)
                {
                    // Read the body into its final buffer instead of appending
                    // every chunk to a List<byte> and copying it again.
                    requestBody = new byte[contentLength];
                    int filled = Math.Min(Math.Max(0, headerLength - bodyStart), contentLength);
                    if (filled > 0)
                        Buffer.BlockCopy(headerBuffer, bodyStart, requestBody, 0, filled);
                    while (filled < contentLength)
                    {
                        int n = await stream.ReadAsync(requestBody.AsMemory(filled), ct);
                        if (n <= 0) return;
                        filled += n;
                    }
                }

                var response = BuildResponse(client, method, path, requestBody);
                await stream.WriteAsync(response.AsMemory(), ct);
            }
            catch (OperationCanceledException)
            {
                // peer stalled; drop the connection
            }
            catch
            {
                // broken pipe / malformed request: just drop the connection
            }
        }
    }

    static int FindHeaderEnd(byte[] buf, int count)
    {
        for (int i = 0; i + 3 < count; i++)
        {
            if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n')
                return i;
        }
        return -1;
    }

    byte[] BuildResponse(TcpClient client, string method, string path, byte[] requestBody)
    {
        var clean = path.Split('?')[0];
        var ip = (client.Client.RemoteEndPoint as IPEndPoint)?.Address?.ToString() ?? "";
        if (ip.StartsWith("::ffff:")) ip = ip["::ffff:".Length..]; // v4-mapped
        if (ip.Length > 0) OnRequest?.Invoke(clean, ip);

        byte[] body;
        string statusLine, contentType;
        if (method == "POST" && _postRoutes.TryGetValue(clean, out var postHandler))
        {
            body = postHandler(requestBody);
            statusLine = "200 OK";
            contentType = "application/json";
        }
        else if (method == "GET" && _routes.TryGetValue(clean, out var provider))
        {
            body = provider();
            statusLine = "200 OK";
            contentType = "application/json";
        }
        else if (method == "GET" && _binaryRoutes.TryGetValue(clean, out var binProvider))
        {
            body = binProvider();
            statusLine = body.Length == 0 ? "404 Not Found" : "200 OK";
            contentType = "application/octet-stream";
        }
        else
        {
            body = Encoding.UTF8.GetBytes("not found");
            statusLine = "404 Not Found";
            contentType = "text/plain";
        }

        var header = $"HTTP/1.1 {statusLine}\r\n"
            + $"Content-Type: {contentType}\r\n"
            + $"Content-Length: {body.Length}\r\n"
            + "Access-Control-Allow-Origin: *\r\n"
            + "Connection: close\r\n\r\n";
        var headerBytes = Encoding.UTF8.GetBytes(header);
        var response = new byte[headerBytes.Length + body.Length];
        headerBytes.CopyTo(response, 0);
        body.CopyTo(response, headerBytes.Length);
        return response;
    }
}
