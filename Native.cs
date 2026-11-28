using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32;

namespace HfutCampus
{
    public static class Credentials
    {
        public static string Protect(SecureString value)
        {
            return Protect(value, false);
        }

        public static string Protect(SecureString value, bool machineScope)
        {
            var clear = new byte[value.Length * 2];
            IntPtr memory = Marshal.SecureStringToGlobalAllocUnicode(value);
            try
            {
                Marshal.Copy(memory, clear, 0, clear.Length);
                var scope = machineScope ? DataProtectionScope.LocalMachine : DataProtectionScope.CurrentUser;
                return Convert.ToBase64String(ProtectedData.Protect(clear, null, scope));
            }
            finally
            {
                Marshal.ZeroFreeGlobalAllocUnicode(memory);
                Array.Clear(clear, 0, clear.Length);
            }
        }

        public static SecureString Unprotect(string value)
        {
            return Unprotect(value, false);
        }

        public static SecureString Unprotect(string value, bool machineScope)
        {
            var scope = machineScope ? DataProtectionScope.LocalMachine : DataProtectionScope.CurrentUser;
            byte[] clear = ProtectedData.Unprotect(Convert.FromBase64String(value), null, scope);
            var secret = new SecureString();
            try
            {
                if ((clear.Length & 1) != 0) throw new CryptographicException();
                for (int i = 0; i < clear.Length; i += 2)
                    secret.AppendChar((char)(clear[i] | (clear[i + 1] << 8)));
                secret.MakeReadOnly();
                return secret;
            }
            catch
            {
                secret.Dispose();
                throw;
            }
            finally { Array.Clear(clear, 0, clear.Length); }
        }
    }

    public sealed class WifiLink
    {
        public Guid Id;
        public string Ssid;
        public string Bssid;
    }

    public sealed class Wifi : IDisposable
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct Notification
        {
            public uint Source;
            public uint Code;
            public Guid Interface;
            public uint Size;
            public IntPtr Data;
        }

        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        private delegate void Callback(ref Notification item, IntPtr context);

        [DllImport("wlanapi.dll")]
        private static extern int WlanOpenHandle(uint version, IntPtr reserved, out uint negotiated, out IntPtr handle);
        [DllImport("wlanapi.dll")]
        private static extern int WlanCloseHandle(IntPtr handle, IntPtr reserved);
        [DllImport("wlanapi.dll")]
        private static extern int WlanEnumInterfaces(IntPtr handle, IntPtr reserved, out IntPtr list);
        [DllImport("wlanapi.dll")]
        private static extern int WlanQueryInterface(IntPtr handle, ref Guid id, int opcode, IntPtr reserved,
            out int size, out IntPtr data, IntPtr valueType);
        [DllImport("wlanapi.dll")]
        private static extern void WlanFreeMemory(IntPtr memory);
        [DllImport("wlanapi.dll")]
        private static extern int WlanRegisterNotification(IntPtr handle, uint source, int ignoreDuplicate,
            Callback callback, IntPtr context, IntPtr reserved, out uint previous);

        private IntPtr handle;
        private readonly Callback callback;
        private bool powerEvents;
        private bool addressEvents;
        private int linkRevision;
        public readonly AutoResetEvent Changed = new AutoResetEvent(false);
        public int LinkRevision { get { return Volatile.Read(ref linkRevision); } }
        public bool WlanEvents { get; private set; }

        public Wifi(bool watch)
        {
            uint version;
            int error = WlanOpenHandle(2, IntPtr.Zero, out version, out handle);
            if (error != 0)
            {
                Changed.Dispose();
                throw new Win32Exception(error);
            }

            if (!watch) return;
            callback = OnWlan;
            uint previous;
            WlanEvents = WlanRegisterNotification(handle, 8, 0, callback, IntPtr.Zero, IntPtr.Zero, out previous) == 0;
            try { NetworkChange.NetworkAddressChanged += OnAddress; addressEvents = true; }
            catch (NetworkInformationException) { }
            try { SystemEvents.PowerModeChanged += OnPower; powerEvents = true; }
            catch (InvalidOperationException) { }
            catch (ExternalException) { }
        }

        // WLAN_INTERFACE_INFO and WLAN_CONNECTION_ATTRIBUTES both use inline UTF-16
        // profile buffers. Read only the state, interface GUID and raw DOT11_SSID.
        public WifiLink[] Links()
        {
            IntPtr list;
            int error = WlanEnumInterfaces(handle, IntPtr.Zero, out list);
            if (error != 0) throw new Win32Exception(error);
            try
            {
                var links = new List<WifiLink>();
                int count = Marshal.ReadInt32(list);
                for (int i = 0; i < count; i++)
                {
                    IntPtr item = IntPtr.Add(list, 8 + i * 532);
                    if (Marshal.ReadInt32(item, 528) != 1) continue;
                    var id = (Guid)Marshal.PtrToStructure(item, typeof(Guid));
                    IntPtr data;
                    int size;
                    error = WlanQueryInterface(handle, ref id, 7, IntPtr.Zero, out size, out data, IntPtr.Zero);
                    if (error == 5023 || error == 1168) continue;
                    if (error != 0) throw new Win32Exception(error);
                    try
                    {
                        if (size < 566 || Marshal.ReadInt32(data) != 1) continue;
                        int length = Marshal.ReadInt32(data, 520);
                        if (length < 1 || length > 32) continue;
                        byte[] bytes = new byte[length];
                        Marshal.Copy(IntPtr.Add(data, 524), bytes, 0, length);
                        byte[] bssid = new byte[6];
                        Marshal.Copy(IntPtr.Add(data, 560), bssid, 0, bssid.Length);
                        try
                        {
                            links.Add(new WifiLink { Id = id, Ssid = new UTF8Encoding(false, true).GetString(bytes),
                                Bssid = BitConverter.ToString(bssid) });
                        }
                        catch (DecoderFallbackException) { }
                    }
                    finally { WlanFreeMemory(data); }
                }
                return links.ToArray();
            }
            finally { WlanFreeMemory(list); }
        }

        private void OnWlan(ref Notification item, IntPtr context)
        {
            if (item.Code != 10 && item.Code != 21 && item.Code != 24 && item.Code != 25) return;
            Signal(true);
        }

        private void OnAddress(object sender, EventArgs args) { Signal(false); }
        private void OnPower(object sender, PowerModeChangedEventArgs args)
        {
            if (args.Mode == PowerModes.Resume) Signal(true);
        }

        private void Signal(bool newLink)
        {
            if (newLink) Interlocked.Increment(ref linkRevision);
            try { Changed.Set(); }
            catch (ObjectDisposedException) { }
        }

        public void Dispose()
        {
            if (powerEvents) SystemEvents.PowerModeChanged -= OnPower;
            if (addressEvents) NetworkChange.NetworkAddressChanged -= OnAddress;
            if (handle != IntPtr.Zero)
            {
                WlanCloseHandle(handle, IntPtr.Zero);
                handle = IntPtr.Zero;
            }
            GC.KeepAlive(callback);
            Changed.Dispose();
        }
    }

    public sealed class HttpResult
    {
        public int ExitCode;
        public int Status;
        public string Location;
        public string Server;
        public string Body;
    }

    public static class Http
    {
        private static readonly Encoding Latin1 = Encoding.GetEncoding(28591);
        private static readonly Encoding Utf8 = new UTF8Encoding(false);
        private const int Limit = 300000;

        public static HttpResult Send(string source, Uri uri, string method, string body, string contentType,
            string pinnedIp, int seconds, CookieContainer cookies)
        {
            string curl = Path.Combine(Environment.SystemDirectory, "curl.exe");
            if (!File.Exists(curl)) return new HttpResult { ExitCode = 120 };
            var settings = new ProcessStartInfo(curl,
                "-q -4 --noproxy \"*\" --proto \"=http,https\" --http1.1 --silent --include " +
                "--globoff --max-filesize 262144 --config -");
            settings.UseShellExecute = false;
            settings.CreateNoWindow = true;
            settings.RedirectStandardInput = true;
            settings.RedirectStandardOutput = true;
            // curl's normal response and config errors remain private.
            settings.RedirectStandardError = true;
            settings.EnvironmentVariables.Remove("SSLKEYLOGFILE");
            settings.EnvironmentVariables.Remove("CURL_CA_BUNDLE");
            settings.EnvironmentVariables.Remove("SSL_CERT_FILE");
            settings.EnvironmentVariables.Remove("SSL_CERT_DIR");

            using (var child = Process.Start(settings))
            using (var output = new MemoryStream())
            {
                try
                {
                    var config = new StringBuilder();
                    Option(config, "interface", source);
                    Option(config, "max-time", seconds.ToString(System.Globalization.CultureInfo.InvariantCulture));
                    Option(config, "url", uri.AbsoluteUri);
                    Option(config, "request", method);
                    if (!String.IsNullOrEmpty(pinnedIp) && uri.HostNameType != UriHostNameType.IPv4)
                        Option(config, "resolve", uri.IdnHost + ":" + uri.Port + ":" + pinnedIp);
                    if (cookies != null)
                    {
                        string value = cookies.GetCookieHeader(uri);
                        if (!String.IsNullOrEmpty(value)) Option(config, "header", "Cookie: " + value);
                    }
                    if (body != null)
                    {
                        Option(config, "header", "Content-Type: " + contentType);
                        Option(config, "header", "Expect:");
                        Option(config, "data-raw", body);
                    }

                    var write = Utf8.GetBytes(config.ToString());
                    try
                    {
                        child.StandardInput.BaseStream.Write(write, 0, write.Length);
                        child.StandardInput.BaseStream.Close();
                    }
                    finally { Array.Clear(write, 0, write.Length); }

                    var read = child.StandardOutput.BaseStream;
                    var chunk = new byte[8192];
                    var deadline = Stopwatch.StartNew();
                    while (true)
                    {
                        int left = (seconds + 2) * 1000 - (int)deadline.ElapsedMilliseconds;
                        var pending = read.ReadAsync(chunk, 0, chunk.Length);
                        if (left <= 0 || !pending.Wait(left)) return new HttpResult { ExitCode = 28 };
                        if (pending.Result == 0) break;
                        if (output.Length + pending.Result > Limit) return new HttpResult { ExitCode = 63 };
                        output.Write(chunk, 0, pending.Result);
                    }
                    if (!child.WaitForExit(1000)) return new HttpResult { ExitCode = 28 };
                    if (child.ExitCode != 0) return new HttpResult { ExitCode = child.ExitCode };
                    return Parse(output.ToArray(), uri, cookies);
                }
                catch (IOException) { return new HttpResult { ExitCode = 1 }; }
                finally
                {
                    if (!child.HasExited)
                    {
                        try { child.Kill(); child.WaitForExit(1000); }
                        catch (InvalidOperationException) { }
                    }
                }
            }
        }

        private static void Option(StringBuilder config, string option, string value)
        {
            config.Append(option).Append(" = \"").Append(value.Replace("\\", "\\\\").Replace("\"", "\\\"")
                .Replace("\r", "\\r").Replace("\n", "\\n").Replace("\t", "\\t").Replace("\v", "\\v"))
                .Append("\"\n");
        }

        private static HttpResult Parse(byte[] bytes, Uri uri, CookieContainer cookies)
        {
            string raw = Latin1.GetString(bytes);
            int start = 0;
            while (start < raw.Length)
            {
                int end = raw.IndexOf("\r\n\r\n", start, StringComparison.Ordinal);
                if (end < 0) break;
                var lines = raw.Substring(start, end - start).Split(new[] { "\r\n" }, StringSplitOptions.None);
                var status = lines[0].Split(' ');
                int code;
                if (!status[0].StartsWith("HTTP/", StringComparison.Ordinal) ||
                    status.Length < 2 || !Int32.TryParse(status[1], out code)) break;
                start = end + 4;
                if (code >= 100 && code < 200) continue;

                var result = new HttpResult { Status = code };
                string contentType = "";
                for (int i = 1; i < lines.Length; i++)
                {
                    int split = lines[i].IndexOf(':');
                    if (split < 1) continue;
                    string name = lines[i].Substring(0, split).ToLowerInvariant();
                    string value = lines[i].Substring(split + 1).Trim();
                    switch (name)
                    {
                        case "location": result.Location = value; break;
                        case "server": result.Server = value; break;
                        case "content-type": contentType = value; break;
                        case "set-cookie":
                            if (cookies != null)
                            {
                                try { cookies.SetCookies(uri, value); }
                                catch (CookieException) { }
                            }
                            break;
                    }
                }

                var charset = System.Text.RegularExpressions.Regex.Match(contentType,
                    @"charset\s*=\s*[""']?([a-zA-Z0-9_-]+)");
                var encoding = Utf8;
                if (charset.Success)
                {
                    try { encoding = Encoding.GetEncoding(charset.Groups[1].Value); }
                    catch (ArgumentException) { }
                }
                result.Body = encoding.GetString(bytes, start, bytes.Length - start);
                return result;
            }
            return new HttpResult { ExitCode = 1 };
        }
    }
}
