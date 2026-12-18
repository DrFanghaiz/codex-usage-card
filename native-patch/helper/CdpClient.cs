using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Management;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

internal static partial class CodexNativeQuotaPatch
{
    private static int NextCommandId;

    #region Target discovery
    private static async Task<List<CdpTarget>> FindTargetsAsync()
    {
        var processIds = new HashSet<int>();
        foreach (var process in FindCodexRootProcesses()) processIds.Add(process.ProcessId);
        if (processIds.Count == 0) throw new InvalidOperationException("Codex is not running");

        HashSet<string> ports;
        try { ports = FindUnreportedPorts(processIds); }
        catch (ManagementException) { ports = new HashSet<string>(); }
        catch (UnauthorizedAccessException) { ports = new HashSet<string>(); }
        var matches = new List<CdpTarget>();
        var attempted = new HashSet<string>();
        for (var pass = 0; pass < 2; pass++)
        {
            if (pass == 1)
            {
                if (matches.Count > 0) break;
                ports = await FindListeningPortsAsync(processIds);
            }
            foreach (var endpoint in ports)
            {
                if (!attempted.Add(endpoint)) continue;
                try
                {
                    var request = (HttpWebRequest)WebRequest.Create("http://" + endpoint + "/json/list");
                    request.Proxy = null;
                    request.AllowAutoRedirect = false;
                    request.Timeout = 3000;
                    request.ReadWriteTimeout = 3000;
                    using (var deadline = new CancellationTokenSource(3000))
                    using (deadline.Token.Register(request.Abort))
                    using (var response = (HttpWebResponse)request.GetResponse())
                    using (var reader = new StreamReader(response.GetResponseStream()))
                    {
                        var values = Json.DeserializeObject(reader.ReadToEnd()) as object[];
                        if (values == null) continue;
                        var pages = new List<CdpTarget>();
                        foreach (var value in values)
                        {
                            var item = value as Dictionary<string, object>;
                            if (item == null) continue;
                            var target = new CdpTarget
                            {
                                Type = StringValue(item, "type"),
                                Title = StringValue(item, "title"),
                                Url = StringValue(item, "url"),
                                WebSocketDebuggerUrl = StringValue(item, "webSocketDebuggerUrl")
                            };
                            if (target.Type == "page" &&
                                IsCodexPageUrl(target.Url) &&
                                IsLocalCdpWebSocket(target.WebSocketDebuggerUrl, request.RequestUri.Port, request.RequestUri.DnsSafeHost))
                            {
                                pages.Add(target);
                            }
                        }
                        matches.AddRange(pages);
                    }
                }
                catch
                {
                    // Ignore unrelated local listeners and ports that are closing.
                }
            }
        }
        if (matches.Count == 0) throw new InvalidOperationException("Codex page target is unavailable");
        return matches;
    }

    private static bool IsLocalCdpWebSocket(string value, int port, string host = null)
    {
        Uri uri;
        IPAddress address;
        return Uri.TryCreate(value, UriKind.Absolute, out uri) && uri.Scheme == "ws" && uri.Port == port &&
            String.IsNullOrEmpty(uri.UserInfo) && (host == null || uri.DnsSafeHost == host) && IPAddress.TryParse(uri.DnsSafeHost, out address) &&
            (IPAddress.Loopback.Equals(address) || IPAddress.IPv6Loopback.Equals(address));
    }

    private static CdpTarget TargetFromEvent(string message, string sourceUrl)
    {
        if (message.IndexOf("\"Target.", StringComparison.Ordinal) < 0) return null;
        var root = Json.DeserializeObject(message) as Dictionary<string, object>;
        if (root == null) return null;
        var method = StringValue(root, "method");
        if (method != "Target.targetCreated" && method != "Target.targetInfoChanged") return null;
        var parameters = root.ContainsKey("params") ? root["params"] as Dictionary<string, object> : null;
        var info = parameters != null && parameters.ContainsKey("targetInfo")
            ? parameters["targetInfo"] as Dictionary<string, object> : null;
        if (info == null || StringValue(info, "type") != "page" ||
            !IsCodexPageUrl(StringValue(info, "url"))) return null;
        var id = StringValue(info, "targetId");
        if (!Regex.IsMatch(id, "^[A-Za-z0-9_-]+$")) return null;
        var source = new Uri(sourceUrl);
        return new CdpTarget { Type = "page", Title = StringValue(info, "title"), Url = StringValue(info, "url"),
            WebSocketDebuggerUrl = source.GetLeftPart(UriPartial.Authority) + "/devtools/page/" + id };
    }
    #endregion

    #region Page URL
    private static bool IsCodexPageUrl(string value)
    {
        const string mainPage = "app://-/index.html";
        if (value == null || !value.StartsWith(mainPage, StringComparison.OrdinalIgnoreCase) ||
            (value.Length != mainPage.Length && value[mainPage.Length] != '?' && value[mainPage.Length] != '#')) return false;
        foreach (Match route in Regex.Matches(value, @"[?&]initialRoute=([^&#]*)", RegexOptions.IgnoreCase))
            if (Regex.IsMatch(Uri.UnescapeDataString(route.Groups[1].Value), @"(?:^|[/\-])overlay(?:/|\z)", RegexOptions.IgnoreCase)) return false;
        return true;
    }
    #endregion

    private static async Task<HashSet<string>> FindListeningPortsAsync(HashSet<int> processIds)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "netstat.exe"),
            Arguments = "-ano -p tcp",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        using (var process = Process.Start(startInfo))
        {
            if (process == null) throw new InvalidOperationException("netstat failed");
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit(3000))
            {
                process.Kill();
                throw new TimeoutException("Local listener discovery timed out");
            }
            await stderr;
            if (process.ExitCode != 0) throw new IOException("Local listener discovery failed");
            var output = await stdout;
            var ports = new HashSet<string>();
            foreach (var line in output.Split('\n'))
            {
                var parts = Regex.Split(line.Trim(), "\\s+");
                if (parts.Length < 5 || parts[0] != "TCP") continue;
                int pid;
                if (!Int32.TryParse(parts[4], out pid) || !processIds.Contains(pid)) continue;
                var match = Regex.Match(parts[1], "^(127\\.0\\.0\\.1|\\[::1\\]):(\\d+)$");
                int port;
                if (!match.Success || !Int32.TryParse(match.Groups[2].Value, out port) || port < 1 || port > 65535) continue;
                var host = match.Groups[1].Value;
                if (parts[2] == (host == "[::1]" ? "[::]:0" : "0.0.0.0:0")) ports.Add(host + ":" + port);
            }
            return ports;
        }
    }

    #region Port fallback
    private static HashSet<string> FindUnreportedPorts(HashSet<int> processIds)
    {
        // Some systems omit a reachable loopback socket from netstat and report state 0 via CIM.
        // Treat it only as a candidate; FindTargetsAsync still verifies the real Codex CDP page.
        var ports = new HashSet<string>();
        using (var searcher = new ManagementObjectSearcher(@"root\StandardCimv2",
            "SELECT LocalAddress, LocalPort, RemoteAddress, RemotePort, State, OwningProcess FROM MSFT_NetTCPConnection WHERE (State = 0 OR State = 2) AND RemotePort = 0"))
        using (var rows = searcher.Get())
        {
            foreach (ManagementObject row in rows)
            using (row)
            {
                if (row["State"] == null || row["LocalPort"] == null || row["RemotePort"] == null || row["OwningProcess"] == null) continue;
                IPAddress local, remote;
                if (!IPAddress.TryParse(Convert.ToString(row["LocalAddress"]), out local) ||
                    !IPAddress.TryParse(Convert.ToString(row["RemoteAddress"]), out remote)) continue;
                var port = Convert.ToInt32(row["LocalPort"]);
                var state = Convert.ToInt32(row["State"]);
                if ((state == 0 || state == 2) && Convert.ToInt32(row["RemotePort"]) == 0 &&
                    processIds.Contains(Convert.ToInt32(row["OwningProcess"])) && port > 0 && port <= 65535 &&
                    (IPAddress.Loopback.Equals(local) && IPAddress.Any.Equals(remote) ||
                     IPAddress.IPv6Loopback.Equals(local) && IPAddress.IPv6Any.Equals(remote)))
                    ports.Add((IPAddress.Loopback.Equals(local) ? "127.0.0.1:" : "[::1]:") + port);
            }
        }
        return ports;
    }
    #endregion

    #region Command transport
    private static Dictionary<string, object> SendCommand(
        CdpSocket socket,
        string method,
        Dictionary<string, object> parameters)
    {
        var id = Interlocked.Increment(ref NextCommandId);
        var request = new Dictionary<string, object>
        {
            { "id", id },
            { "method", method },
            { "params", parameters }
        };
        // Bound active commands, while idle page event listeners stay blocking and timer-free.
        using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
        using (deadline.Token.Register(socket.Close))
        {
            socket.SendText(Json.Serialize(request));

            while (true)
            {
                var message = socket.ReceiveText();
                var root = Json.DeserializeObject(message) as Dictionary<string, object>;
                if (root == null || !root.ContainsKey("id"))
                {
                    if (socket.OnEvent != null) socket.OnEvent(message);
                    // Runtime.enable replays console history; only queue requests from the live session.
                    var observed = method == "Runtime.enable" ? null : ReadConsoleRequest(root);
                    if (observed != null) socket.PendingEvents.Enqueue(observed);
                    continue;
                }
                if (Convert.ToInt32(root["id"]) != id) continue;
                if (root.ContainsKey("error")) throw new InvalidOperationException("CDP command failed");
                return root.ContainsKey("result")
                    ? root["result"] as Dictionary<string, object> ?? new Dictionary<string, object>()
                    : new Dictionary<string, object>();
            }
        }
    }
    #endregion

    private static Dictionary<string, object> Evaluate(
        CdpSocket socket,
        string expression)
    {
        var result = SendCommand(socket, "Runtime.evaluate", new Dictionary<string, object>
        {
            { "expression", expression },
            { "returnByValue", true }
        });
        var value = result.ContainsKey("result")
            ? result["result"] as Dictionary<string, object>
            : null;
        if (value != null && value.ContainsKey("subtype") && StringValue(value, "subtype") == "error")
            throw new InvalidOperationException("Runtime evaluation failed");
        return result;
    }

    private sealed class CdpTarget
    {
        public string Title;
        public string Type;
        public string Url;
        public string WebSocketDebuggerUrl;
    }

    // A small CDP WebSocket client avoids the .NET Framework ClientWebSocket
    // crash that occurs when Electron reloads its renderer.
    private sealed class CdpSocket : IDisposable
    {
        private readonly Uri uri;
        public string Endpoint { get { return uri.ToString(); } }
        public readonly LoginSession Login = CurrentLogin;
        public string Scope { get { return Login.Scope; } }
        public int Generation { get { return Login.Generation; } }
        public Action<string> OnEvent;
        public volatile Dictionary<string, object> MemberInterval;
        public volatile string LatestUsageRequest;
        public readonly Queue<ConsoleRequest> PendingEvents = new Queue<ConsoleRequest>();
        private TcpClient client;
        private NetworkStream stream;
        private readonly Random random = new Random();

        public CdpSocket(string url)
        {
            uri = new Uri(url);
        }

        public void Connect()
        {
            var address = IPAddress.Parse(uri.DnsSafeHost);
            client = new TcpClient(address.AddressFamily);
            client.ReceiveTimeout = 5000;
            client.SendTimeout = 5000;
            client.Connect(address, uri.Port);
            stream = client.GetStream();
            stream.ReadTimeout = 5000;
            stream.WriteTimeout = 5000;
            var key = Convert.ToBase64String(Guid.NewGuid().ToByteArray());
            var request =
                "GET " + uri.PathAndQuery + " HTTP/1.1\r\n" +
                "Host: " + uri.Host + ":" + uri.Port + "\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Key: " + key + "\r\n" +
                "Sec-WebSocket-Version: 13\r\n\r\n";
            var bytes = Encoding.ASCII.GetBytes(request);
            stream.Write(bytes, 0, bytes.Length);
            stream.Flush();
            var response = ReadHeaders();
            if (!response.StartsWith("HTTP/1.1 101", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("CDP WebSocket handshake failed");
            client.ReceiveTimeout = 0;
            stream.ReadTimeout = Timeout.Infinite;
        }

        public void SendText(string text)
        {
            SendFrame(0x1, Encoding.UTF8.GetBytes(text));
        }

        public string ReceiveText()
        {
            using (var message = new MemoryStream())
            {
                var started = false;
                while (true)
                {
                    var frame = ReceiveFrame();
                    if (frame.Opcode == 0x8)
                        throw new IOException("CDP WebSocket closed");
                    if (frame.Opcode == 0x9)
                    {
                        SendFrame(0xA, frame.Payload);
                        continue;
                    }
                    if (frame.Opcode == 0x1)
                    {
                        if (frame.Fin && !started) return Encoding.UTF8.GetString(frame.Payload);
                        started = true;
                        message.Write(frame.Payload, 0, frame.Payload.Length);
                    }
                    else if (frame.Opcode == 0x0 && started)
                    {
                        message.Write(frame.Payload, 0, frame.Payload.Length);
                    }
                    else
                    {
                        continue;
                    }
                    if (frame.Fin)
                        return Encoding.UTF8.GetString(message.GetBuffer(), 0, (int)message.Length);
                }
            }
        }

        public void Dispose()
        {
            try { if (stream != null) stream.Close(); } catch { }
            try { if (client != null) client.Close(); } catch { }
        }

        public void Close()
        {
            Dispose();
        }

        private void SendFrame(byte opcode, byte[] payload)
        {
            if (payload.Length > Int32.MaxValue - 16)
                throw new InvalidOperationException("CDP frame is too large");
            var mask = new byte[4];
            random.NextBytes(mask);
            var header = new MemoryStream();
            header.WriteByte((byte)(0x80 | opcode));
            if (payload.Length < 126)
            {
                header.WriteByte((byte)(0x80 | payload.Length));
            }
            else if (payload.Length <= UInt16.MaxValue)
            {
                header.WriteByte(0xFE);
                header.WriteByte((byte)(payload.Length >> 8));
                header.WriteByte((byte)payload.Length);
            }
            else
            {
                header.WriteByte(0xFF);
                var length = (ulong)payload.Length;
                for (var shift = 56; shift >= 0; shift -= 8)
                    header.WriteByte((byte)(length >> shift));
            }
            header.Write(mask, 0, mask.Length);
            // Both callers transfer ownership of the newly encoded text or received ping.
            for (var index = 0; index < payload.Length; index++)
                payload[index] ^= mask[index % 4];
            stream.Write(header.GetBuffer(), 0, (int)header.Length);
            stream.Write(payload, 0, payload.Length);
            stream.Flush();
        }

        private Frame ReceiveFrame()
        {
            var first = ReadByte();
            var second = ReadByte();
            var length = (ulong)(second & 0x7F);
            if (length == 126)
                length = ReadUInt16();
            else if (length == 127)
                length = ReadUInt64();
            if (length > Int32.MaxValue)
                throw new InvalidOperationException("CDP frame is too large");
            var masked = (second & 0x80) != 0;
            var mask = masked ? ReadExact(4) : null;
            var payload = ReadExact((int)length);
            if (masked)
                for (var index = 0; index < payload.Length; index++)
                    payload[index] = (byte)(payload[index] ^ mask[index % 4]);
            return new Frame((byte)(first & 0x0F), (first & 0x80) != 0, payload);
        }

        private string ReadHeaders()
        {
            var bytes = new MemoryStream();
            while (bytes.Length < 32768)
            {
                var value = ReadByte();
                bytes.WriteByte(value);
                var data = bytes.ToArray();
                var count = data.Length;
                if (count >= 4 && data[count - 4] == '\r' && data[count - 3] == '\n' &&
                    data[count - 2] == '\r' && data[count - 1] == '\n')
                    return Encoding.ASCII.GetString(data);
            }
            throw new InvalidOperationException("CDP WebSocket response headers are too large");
        }

        private byte ReadByte()
        {
            var value = stream.ReadByte();
            if (value < 0) throw new EndOfStreamException("CDP WebSocket closed");
            return (byte)value;
        }

        private byte[] ReadExact(int count)
        {
            var result = new byte[count];
            var offset = 0;
            while (offset < count)
            {
                var read = stream.Read(result, offset, count - offset);
                if (read <= 0) throw new EndOfStreamException("CDP WebSocket closed");
                offset += read;
            }
            return result;
        }

        private ushort ReadUInt16()
        {
            var bytes = ReadExact(2);
            return (ushort)((bytes[0] << 8) | bytes[1]);
        }

        private ulong ReadUInt64()
        {
            var bytes = ReadExact(8);
            ulong value = 0;
            for (var index = 0; index < bytes.Length; index++)
                value = (value << 8) | bytes[index];
            return value;
        }

        private sealed class Frame
        {
            public readonly byte Opcode;
            public readonly bool Fin;
            public readonly byte[] Payload;

            public Frame(byte opcode, bool fin, byte[] payload)
            {
                Opcode = opcode;
                Fin = fin;
                Payload = payload;
            }
        }
    }
}
