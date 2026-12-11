# lidwaked for Windows - LidWake's remote control server. Serves the web page and a
# small JSON API (the same one the Mac's lidwaked has), handled in-process by the
# functions in lidwake.ps1. For access from anywhere it connects out to a LidWake
# relay (PUBLIC=relay: end-to-end encrypted, permanent link - see relay/) or runs a
# Cloudflare quick tunnel (PUBLIC=cloudflare); Tailscale Funnel is set up by
# `lidwake remote --public tailscale` instead. Direct /api calls need the token from
# `lidwake remote`. Started at sign-in; the tray app restarts it if it dies.
#
# Network I/O runs on C# threads; every API call is handed to this script's main
# thread, so the lidwake functions never run concurrently.
#
# Keep this file pure ASCII: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

$single = New-Object System.Threading.Mutex($false, 'Local\LidWake.remote')
$gotIt = $false
try { $gotIt = $single.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $gotIt = $true }
if (-not $gotIt) { exit 0 }   # already running

. (Join-Path $here 'lidwake.ps1')
$script:Self = Join-Path $here 'lidwake.ps1'

# C# 5 only (that's what Windows PowerShell 5.1 compiles): no $"", ?., => members, nameof.
Add-Type -ReferencedAssemblies System.Web.Extensions -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

namespace LidWakeRemote {

public class Call {
    public string Method;
    public string Path;
    public string Body;      // JSON object
    public int Status = 500;
    public string Reply = "{\"error\":\"no reply\"}";
    internal ManualResetEvent Done = new ManualResetEvent(false);
}

// AES-256-GCM through Windows CNG (bcrypt.dll): .NET Framework has no AesGcm class.
// Wire format, shared with the browser and the Mac: base64(iv[12] | ciphertext | tag[16]).
public static class Gcm {
    [DllImport("bcrypt.dll", CharSet = CharSet.Unicode)] static extern int BCryptOpenAlgorithmProvider(out IntPtr alg, string id, string impl, int flags);
    [DllImport("bcrypt.dll", CharSet = CharSet.Unicode)] static extern int BCryptSetProperty(IntPtr handle, string prop, byte[] input, int size, int flags);
    [DllImport("bcrypt.dll")] static extern int BCryptGenerateSymmetricKey(IntPtr alg, out IntPtr key, IntPtr keyObject, int keyObjectSize, byte[] secret, int secretSize, int flags);
    [DllImport("bcrypt.dll")] static extern int BCryptEncrypt(IntPtr key, byte[] input, int inputSize, ref AuthInfo info, IntPtr iv, int ivSize, byte[] output, int outputSize, out int result, int flags);
    [DllImport("bcrypt.dll")] static extern int BCryptDecrypt(IntPtr key, byte[] input, int inputSize, ref AuthInfo info, IntPtr iv, int ivSize, byte[] output, int outputSize, out int result, int flags);
    [DllImport("bcrypt.dll")] static extern int BCryptDestroyKey(IntPtr key);
    [DllImport("bcrypt.dll")] static extern int BCryptCloseAlgorithmProvider(IntPtr alg, int flags);

    // BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO
    [StructLayout(LayoutKind.Sequential)]
    struct AuthInfo {
        public int cbSize;
        public int dwInfoVersion;
        public IntPtr pbNonce;
        public int cbNonce;
        public IntPtr pbAuthData;
        public int cbAuthData;
        public IntPtr pbTag;
        public int cbTag;
        public IntPtr pbMacContext;
        public int cbMacContext;
        public int cbAAD;
        public long cbData;
        public int dwFlags;
    }

    static readonly RNGCryptoServiceProvider rng = new RNGCryptoServiceProvider();

    static byte[] Run(byte[] key, byte[] iv, byte[] input, byte[] tag, bool encrypt) {
        IntPtr alg = IntPtr.Zero, handle = IntPtr.Zero;
        GCHandle ivPin = GCHandle.Alloc(iv, GCHandleType.Pinned);
        GCHandle tagPin = GCHandle.Alloc(tag, GCHandleType.Pinned);
        try {
            if (BCryptOpenAlgorithmProvider(out alg, "AES", null, 0) != 0) throw new CryptographicException("AES unavailable");
            byte[] mode = Encoding.Unicode.GetBytes("ChainingModeGCM\0");
            if (BCryptSetProperty(alg, "ChainingMode", mode, mode.Length, 0) != 0) throw new CryptographicException("GCM unavailable");
            if (BCryptGenerateSymmetricKey(alg, out handle, IntPtr.Zero, 0, key, key.Length, 0) != 0) throw new CryptographicException("bad key");
            AuthInfo info = new AuthInfo();
            info.cbSize = Marshal.SizeOf(typeof(AuthInfo));
            info.dwInfoVersion = 1;
            info.pbNonce = ivPin.AddrOfPinnedObject(); info.cbNonce = iv.Length;
            info.pbTag = tagPin.AddrOfPinnedObject(); info.cbTag = tag.Length;
            byte[] output = new byte[input.Length];
            int written;
            int status = encrypt
                ? BCryptEncrypt(handle, input, input.Length, ref info, IntPtr.Zero, 0, output, output.Length, out written, 0)
                : BCryptDecrypt(handle, input, input.Length, ref info, IntPtr.Zero, 0, output, output.Length, out written, 0);
            if (status != 0) return null;   // e.g. STATUS_AUTH_TAG_MISMATCH
            return output;
        } finally {
            if (handle != IntPtr.Zero) BCryptDestroyKey(handle);
            if (alg != IntPtr.Zero) BCryptCloseAlgorithmProvider(alg, 0);
            ivPin.Free(); tagPin.Free();
        }
    }

    public static string Seal(byte[] key, byte[] plain) {
        byte[] iv = new byte[12]; rng.GetBytes(iv);
        byte[] tag = new byte[16];
        byte[] ct = Run(key, iv, plain, tag, true);
        if (ct == null) throw new CryptographicException("encrypt failed");
        byte[] all = new byte[12 + ct.Length + 16];
        Buffer.BlockCopy(iv, 0, all, 0, 12);
        Buffer.BlockCopy(ct, 0, all, 12, ct.Length);
        Buffer.BlockCopy(tag, 0, all, 12 + ct.Length, 16);
        return Convert.ToBase64String(all);
    }

    public static byte[] Open(byte[] key, string text) {
        byte[] all;
        try { all = Convert.FromBase64String(text); } catch { return null; }
        if (all.Length < 28) return null;
        byte[] iv = new byte[12], tag = new byte[16], ct = new byte[all.Length - 28];
        Buffer.BlockCopy(all, 0, iv, 0, 12);
        Buffer.BlockCopy(all, 12, ct, 0, ct.Length);
        Buffer.BlockCopy(all, 12 + ct.Length, tag, 0, 16);
        return Run(key, iv, ct, tag, false);
    }

    public static byte[] KeyFromBase64Url(string s) {
        string b64 = s.Replace('-', '+').Replace('_', '/');
        b64 += new string('=', (4 - b64.Length % 4) % 4);
        return Convert.FromBase64String(b64);
    }
}

public static class Server {
    public static string LogFile;
    static readonly object logLock = new object();
    static BlockingCollection<Call> calls = new BlockingCollection<Call>();
    static string publicUrl;   // set when a tunnel URL appears; taken by the script to notify

    public static void Log(string message) {
        string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " lidwaked: " + message + "\r\n";
        lock (logLock) { try { File.AppendAllText(LogFile, line); } catch { } }
    }

    // ---- hand-off to the PowerShell thread ----

    public static Call Take(int timeoutMs) {
        Call c;
        return calls.TryTake(out c, timeoutMs) ? c : null;
    }

    public static void Complete(Call c, int status, string reply) {
        c.Status = status; c.Reply = reply; c.Done.Set();
    }

    static Call Dispatch(string method, string path, string body) {
        Call c = new Call(); c.Method = method; c.Path = path; c.Body = body;
        calls.Add(c);
        if (!c.Done.WaitOne(60000)) { c.Status = 500; c.Reply = "{\"error\":\"timed out\"}"; }
        return c;
    }

    public static string TakePublicUrl() { return Interlocked.Exchange(ref publicUrl, null); }

    // ---- HTTP (the page and /api with a bearer token) ----

    static string webRoot, tokenFile;
    static readonly object authLock = new object();
    static List<DateTime> authFailures = new List<DateTime>();

    public static void StartHttp(int port, bool lan, string pageFile, string tokenPath) {
        webRoot = pageFile; tokenFile = tokenPath;
        TcpListener listener = new TcpListener(lan ? IPAddress.Any : IPAddress.Loopback, port);
        listener.Start();
        Thread t = new Thread(delegate() {
            while (true) {
                try {
                    TcpClient client = listener.AcceptTcpClient();
                    ThreadPool.QueueUserWorkItem(delegate { Serve(client); });
                } catch (Exception e) { Log("accept failed: " + e.Message); Thread.Sleep(1000); }
            }
        });
        t.IsBackground = true;
        t.Start();
        Log("listening on " + (lan ? "all networks" : "this PC only") + ", port " + port);
    }

    static int IndexOf(byte[] data, int count, byte[] pattern) {
        for (int i = 0; i + pattern.Length <= count; i++) {
            bool ok = true;
            for (int j = 0; j < pattern.Length; j++) if (data[i + j] != pattern[j]) { ok = false; break; }
            if (ok) return i;
        }
        return -1;
    }

    static void Serve(TcpClient client) {
        try {
            using (client) {
                client.ReceiveTimeout = 15000; client.SendTimeout = 15000;
                NetworkStream s = client.GetStream();
                byte[] buf = new byte[256 * 1024];
                int count = 0, headEnd = -1;
                byte[] crlf2 = Encoding.ASCII.GetBytes("\r\n\r\n");
                while (headEnd < 0) {
                    if (count == buf.Length) return;
                    int n = s.Read(buf, count, buf.Length - count);
                    if (n <= 0) return;
                    count += n;
                    headEnd = IndexOf(buf, count, crlf2);
                }
                string[] lines = Encoding.UTF8.GetString(buf, 0, headEnd).Split(new string[] { "\r\n" }, StringSplitOptions.None);
                string[] first = lines[0].Split(' ');
                if (first.Length < 2) return;
                Dictionary<string, string> headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                for (int i = 1; i < lines.Length; i++) {
                    int colon = lines[i].IndexOf(':');
                    if (colon > 0) headers[lines[i].Substring(0, colon).Trim()] = lines[i].Substring(colon + 1).Trim();
                }
                int length = 0;
                string cl;
                if (headers.TryGetValue("Content-Length", out cl)) int.TryParse(cl, out length);
                int bodyStart = headEnd + 4;
                if (length < 0 || bodyStart + length > buf.Length) return;
                while (count < bodyStart + length) {
                    int n = s.Read(buf, count, bodyStart + length - count);
                    if (n <= 0) return;
                    count += n;
                }
                string body = Encoding.UTF8.GetString(buf, bodyStart, length);
                string path = first[1].Split('?')[0];

                int status; string type; byte[] payload;
                Handle(first[0], path, headers, body, out status, out type, out payload);
                string reason = status == 200 ? "OK" : status == 401 ? "Unauthorized" : status == 404 ? "Not Found"
                    : status == 429 ? "Too Many Requests" : status == 400 ? "Bad Request" : "Internal Server Error";
                string head = "HTTP/1.1 " + status + " " + reason + "\r\n"
                    + "Content-Type: " + type + "\r\n"
                    + "Content-Length: " + payload.Length + "\r\n"
                    + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n"
                    + "Referrer-Policy: no-referrer\r\nConnection: close\r\n\r\n";
                byte[] h = Encoding.ASCII.GetBytes(head);
                s.Write(h, 0, h.Length);
                s.Write(payload, 0, payload.Length);
            }
        } catch { }
    }

    static byte[] Json(string text) { return Encoding.UTF8.GetBytes(text); }

    static void Handle(string method, string path, Dictionary<string, string> headers, string body,
                       out int status, out string type, out byte[] payload) {
        type = "application/json";
        if (method == "GET" && (path == "/" || path == "/index.html")) {
            try { payload = File.ReadAllBytes(webRoot); status = 200; type = "text/html; charset=utf-8"; }
            catch { status = 500; payload = Json("{\"error\":\"web page missing\"}"); }
            return;
        }
        if (!path.StartsWith("/api/")) { status = 404; payload = Json("{\"error\":\"not found\"}"); return; }
        // The page can be on the public internet: after 20 wrong tokens in a minute, refuse everything for a minute.
        lock (authLock) {
            DateTime cutoff = DateTime.UtcNow.AddMinutes(-1);
            authFailures.RemoveAll(delegate(DateTime d) { return d < cutoff; });
            if (authFailures.Count >= 20) { status = 429; payload = Json("{\"error\":\"too many wrong tokens - try again in a minute\"}"); return; }
        }
        string given;
        headers.TryGetValue("Authorization", out given);
        if (!Authorized(given ?? "")) {
            lock (authLock) authFailures.Add(DateTime.UtcNow);
            status = 401; payload = Json("{\"error\":\"missing or wrong token\"}");
            return;
        }
        Call c = Dispatch(method, path, body.Length > 0 ? body : "{}");
        status = c.Status; payload = Json(c.Reply);
    }

    static bool Authorized(string given) {
        string token;
        try { token = File.ReadAllText(tokenFile).Trim(); } catch { return false; }
        if (token.Length == 0) return false;
        byte[] a = Encoding.UTF8.GetBytes(given), b = Encoding.UTF8.GetBytes("Bearer " + token);
        if (a.Length != b.Length) return false;
        int diff = 0;
        for (int i = 0; i < a.Length; i++) diff |= a[i] ^ b[i];
        return diff == 0;
    }

    // ---- relay: long-poll a LidWake relay, every request and reply end-to-end encrypted ----

    static string relayBase, relaySecret;
    static byte[] relayKey;
    static readonly object nonceLock = new object();
    static Dictionary<string, DateTime> seenNonces = new Dictionary<string, DateTime>();

    public static void StartRelay(string baseUrl, string secret, string key) {
        relayBase = baseUrl.TrimEnd('/'); relaySecret = secret; relayKey = Gcm.KeyFromBase64Url(key);
        if (relayKey.Length != 32) throw new ArgumentException("relay key must be 32 bytes");
        ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072;   // TLS 1.2
        ServicePointManager.DefaultConnectionLimit = 16;
        ServicePointManager.Expect100Continue = false;
        Thread t = new Thread(PollLoop);
        t.IsBackground = true;
        t.Start();
        Log("relay: connecting to " + relayBase);
    }

    static void PollLoop() {
        int failures = 0;
        JavaScriptSerializer json = new JavaScriptSerializer();
        while (true) {
            try {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(relayBase + "/agent/poll");
                req.Headers["X-Agent-Secret"] = relaySecret;
                req.Timeout = 45000; req.ReadWriteTimeout = 45000;
                string text;
                using (HttpWebResponse res = (HttpWebResponse)req.GetResponse())
                using (StreamReader r = new StreamReader(res.GetResponseStream(), Encoding.UTF8)) text = r.ReadToEnd();
                Dictionary<string, object> obj = json.DeserializeObject(text) as Dictionary<string, object>;
                object list;
                if (obj == null || !obj.TryGetValue("requests", out list) || !(list is object[])) throw new Exception("bad response");
                if (failures >= 3) Log("relay: connected");
                failures = 0;
                foreach (object item in (object[])list) {
                    Dictionary<string, object> d = item as Dictionary<string, object>;
                    if (d != null) ThreadPool.QueueUserWorkItem(delegate { HandleRelayItem(d); });
                }
            } catch (Exception e) {
                // Relay down, cold-starting (Render free tier) or no network: back off up to 30 s.
                failures++;
                if (failures == 3) Log("relay: unreachable (" + e.Message + "), retrying");
                Thread.Sleep((int)Math.Min(30000, 1000 * Math.Pow(2, failures)));
            }
        }
    }

    static bool IsFresh(string nonce) {
        lock (nonceLock) {
            DateTime cutoff = DateTime.UtcNow.AddMinutes(-5);
            List<string> old = new List<string>();
            foreach (KeyValuePair<string, DateTime> kv in seenNonces) if (kv.Value < cutoff) old.Add(kv.Key);
            foreach (string k in old) seenNonces.Remove(k);
            if (seenNonces.ContainsKey(nonce)) return false;
            seenNonces[nonce] = DateTime.UtcNow;
            return true;
        }
    }

    static void HandleRelayItem(Dictionary<string, object> item) {
        JavaScriptSerializer json = new JavaScriptSerializer();
        object idObj, dataObj;
        if (!item.TryGetValue("id", out idObj) || !item.TryGetValue("data", out dataObj)) return;
        string id = idObj as string, sealedText = dataObj as string;
        if (id == null || sealedText == null) return;
        try {
            byte[] plain = Gcm.Open(relayKey, sealedText);
            Dictionary<string, object> msg = plain == null ? null : json.DeserializeObject(Encoding.UTF8.GetString(plain)) as Dictionary<string, object>;
            object nonceObj, tsObj, methodObj, pathObj, bodyObj;
            if (msg == null || !msg.TryGetValue("nonce", out nonceObj) || !msg.TryGetValue("ts", out tsObj)
                || !msg.TryGetValue("method", out methodObj) || !msg.TryGetValue("path", out pathObj)
                || !(nonceObj is string) || !(methodObj is string) || !(pathObj is string)) {
                Reply("{\"id\":" + json.Serialize(id) + ",\"error\":\"undecryptable\"}");
                return;
            }
            double sentAt = Convert.ToDouble(tsObj) / 1000.0;
            double now = (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
            if (Math.Abs(now - sentAt) >= 120 || !IsFresh((string)nonceObj)) {
                Reply("{\"id\":" + json.Serialize(id) + ",\"error\":\"stale\"}");
                return;
            }
            msg.TryGetValue("body", out bodyObj);
            string body = bodyObj is Dictionary<string, object> ? json.Serialize(bodyObj) : "{}";
            Call c = Dispatch((string)methodObj, (string)pathObj, body);
            string answer = "{\"nonce\":" + json.Serialize((string)nonceObj) + ",\"status\":" + c.Status + ",\"body\":" + c.Reply + "}";
            Reply("{\"id\":" + json.Serialize(id) + ",\"data\":" + json.Serialize(Gcm.Seal(relayKey, Encoding.UTF8.GetBytes(answer))) + "}");
        } catch (Exception e) {
            Log("relay: request failed: " + e.Message);
        }
    }

    static void Reply(string payload) {
        try {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(relayBase + "/agent/reply");
            req.Method = "POST";
            req.ContentType = "application/json";
            req.Headers["X-Agent-Secret"] = relaySecret;
            req.Timeout = 30000;
            byte[] data = Encoding.UTF8.GetBytes(payload);
            req.ContentLength = data.Length;
            using (Stream s = req.GetRequestStream()) s.Write(data, 0, data.Length);
            using (WebResponse res = req.GetResponse()) { }
        } catch (Exception e) { Log("relay: reply failed: " + e.Message); }
    }

    // ---- Cloudflare quick tunnel: runs cloudflared and records its https URL ----

    public static void StartCloudflare(string exe, int port, string urlFile) {
        Thread t = new Thread(delegate() {
            while (true) {
                try { File.Delete(urlFile); } catch { }
                try {
                    ProcessStartInfo psi = new ProcessStartInfo(exe, "tunnel --no-autoupdate --url http://127.0.0.1:" + port);
                    psi.UseShellExecute = false; psi.CreateNoWindow = true;
                    psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
                    Process p = new Process();
                    p.StartInfo = psi;
                    bool[] found = new bool[1];
                    DataReceivedEventHandler scan = delegate(object sender, DataReceivedEventArgs e) {
                        if (e.Data == null || found[0]) return;
                        Match m = Regex.Match(e.Data, @"https://[a-z0-9-]+\.trycloudflare\.com");
                        if (!m.Success) return;
                        found[0] = true;
                        string url = m.Value + "/";
                        try { File.WriteAllText(urlFile, url); } catch { }
                        Log("public URL: " + url);
                        publicUrl = url;
                    };
                    p.OutputDataReceived += scan; p.ErrorDataReceived += scan;
                    p.Start();
                    p.BeginOutputReadLine(); p.BeginErrorReadLine();
                    p.WaitForExit();
                } catch (Exception e) { Log("couldn't run cloudflared: " + e.Message); }
                try { File.Delete(urlFile); } catch { }
                Log("cloudflared exited; restarting in 10s");
                Thread.Sleep(10000);
            }
        });
        t.IsBackground = true;
        t.Start();
    }
}

}
'@

if ($env:LIDWAKE_REMOTE_CHECK -eq '1') { Write-Output 'lidwaked: compiled'; exit 0 }   # used by windows/test.ps1

# ---- the API (same endpoints as the Mac's lidwaked) -----------------------------

function ConvertTo-JsonText($obj) { return (ConvertTo-Json -InputObject $obj -Depth 6 -Compress) }

# Event arguments from the web page. --cmd is refused: it would turn the token into a remote shell.
function Get-RemoteEventArgs($body) {
  $a = @()
  if ($body -and $null -ne $body.args) { $a = @($body.args | ForEach-Object { [string]$_ }) }
  foreach ($x in $a) { if ($x -in '--cmd', '-b', '--background') { Fail "that event can't be used remotely" } }
  return , $a
}

function Invoke-RemoteRoute([string]$method, [string]$path, [string]$bodyJson) {
  try {
    $body = $null
    if ($bodyJson) { $body = $bodyJson | ConvertFrom-Json }
    $id = ''
    if ($body -and $null -ne $body.id) { $id = [string]$body.id }
    switch ("$method $path") {
      'GET /api/status' { }
      'POST /api/start' { Invoke-Start (@('--background') + (Get-RemoteEventArgs $body)) }
      'POST /api/add' { Invoke-Add (Get-RemoteEventArgs $body) }
      'POST /api/remove' { Invoke-Remove $id }
      'POST /api/extend' { $by = '30m'; if ($body -and $body.by) { $by = [string]$body.by }; Invoke-Extend $id $by }
      'POST /api/then' { $v = ''; if ($body -and $body.action) { $v = [string]$body.action }; Invoke-Set 'then' $v }
      'POST /api/stop' { Invoke-Stop }
      'POST /api/end' { Invoke-End }
      default { return @(404, '{"error":"unknown endpoint"}') }
    }
    return @(200, (ConvertTo-JsonText (Get-LidWakeStatus)))
  } catch {
    $msg = ($_.Exception.Message -replace '^lidwake: ', '')
    if (-not $msg) { $msg = 'command failed' }
    return @(400, (ConvertTo-JsonText @{ error = $msg }))
  }
}

# ---- main ----------------------------------------------------------------------

[LidWakeRemote.Server]::LogFile = $RemoteLogFile
Set-Text $RemotePidFile ([string]$PID)
Initialize-RemoteKeys
Stop-OrphanTunnels

$port = Get-RemotePort
$lan = (Get-Config 'REMOTE_LAN') -eq '1'
try {
  $page = Join-Path $here 'index.html'   # installed copy; in a repo checkout it's remote/index.html
  if (-not (Test-Path -LiteralPath $page)) { $page = Join-Path (Split-Path $here) 'remote\index.html' }
  [LidWakeRemote.Server]::StartHttp($port, $lan, $page, $TokenFile)
} catch {
  [LidWakeRemote.Server]::Log("can't listen on port ${port}: $($_.Exception.Message)")
  exit 1
}

switch (Get-Config 'PUBLIC') {
  'relay' {
    $url = Get-Config 'RELAY_URL'
    if ($url) { [LidWakeRemote.Server]::StartRelay($url, (Get-Text $RelaySecretFile), (Get-Text $RelayKeyFile)) }
    else { [LidWakeRemote.Server]::Log('relay: no RELAY_URL - run: lidwake remote --public relay URL') }
  }
  'cloudflare' {
    $cf = Find-Cloudflared
    if ($cf) { [LidWakeRemote.Server]::StartCloudflare($cf, $port, $PublicUrlFile) }
    else { [LidWakeRemote.Server]::Log("PUBLIC=cloudflare but cloudflared isn't installed (winget install Cloudflare.cloudflared)") }
  }
}

$nextWatch = (Now) + 30
while ($true) {
  $c = [LidWakeRemote.Server]::Take(1000)
  if ($c) {
    $r = Invoke-RemoteRoute $c.Method $c.Path $c.Body
    [LidWakeRemote.Server]::Complete($c, [int]$r[0], [string]$r[1])
  }
  $u = [LidWakeRemote.Server]::TakePublicUrl()
  # No token in the push: an ntfy topic isn't secret enough for it.
  if ($u) { Send-Notify "Remote control is now at $u" }
  if ((Now) -ge $nextWatch) {
    # Watchdog: a killed session can't put the lid setting back itself.
    $nextWatch = (Now) + 30
    try { Invoke-Recover '--if-crashed' } catch {}
  }
}
