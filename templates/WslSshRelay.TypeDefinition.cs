using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// Note: this file is compiled by Windows PowerShell 5.1 (Add-Type), which only supports C# 5.
// Avoid string interpolation, expression-bodied members, nameof, ?. and out var.

public sealed class WslSshRelayOptions
{
    public string DistroName;
    public int Port;
    public string BindAddress = "";
    public int IdleShutdownSeconds = 300;
    public string PreferredListenAddress = "";
    public string PreferredListenInterfaceAlias = "";
    public string LogPath;
    public int MaxConnections = 16;
    public int MaxConnectionsPerIp = 4;
    public int NewConnectionsPerIpPerMinute = 20;
    public string[] AllowedRemoteCidrs = new string[0];
    public long MaxLogBytes = 5L * 1024L * 1024L;
    public int ProcessTimeoutMs = 120000;
}

public enum ConnectionGateDecision
{
    Allowed,
    RejectedNotAllowed,
    RejectedTotalLimit,
    RejectedPerIpLimit,
    RejectedRateLimit
}

public sealed class Ipv4Cidr
{
    private readonly uint _network;
    private readonly uint _mask;

    private Ipv4Cidr(uint network, uint mask)
    {
        _network = network;
        _mask = mask;
    }

    public static Ipv4Cidr Parse(string text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            throw new FormatException("CIDR text is empty.");
        }

        var parts = text.Trim().Split('/');
        IPAddress address;
        int prefixLength;
        if (parts.Length != 2 ||
            !IPAddress.TryParse(parts[0], out address) ||
            address.AddressFamily != AddressFamily.InterNetwork ||
            !int.TryParse(parts[1], out prefixLength) ||
            prefixLength < 0 ||
            prefixLength > 32)
        {
            throw new FormatException("Invalid IPv4 CIDR: " + text);
        }

        var mask = prefixLength == 0 ? 0u : uint.MaxValue << (32 - prefixLength);
        return new Ipv4Cidr(ToUInt32(address) & mask, mask);
    }

    public bool Contains(IPAddress address)
    {
        if (address == null || address.AddressFamily != AddressFamily.InterNetwork)
        {
            return false;
        }

        return (ToUInt32(address) & _mask) == _network;
    }

    private static uint ToUInt32(IPAddress address)
    {
        var bytes = address.GetAddressBytes();
        return ((uint)bytes[0] << 24) | ((uint)bytes[1] << 16) | ((uint)bytes[2] << 8) | bytes[3];
    }
}

// Admission control for inbound connections. sshd only ever sees the relay's address, so this is
// the only place where per-client limits can be enforced.
public sealed class ConnectionGate
{
    private const int MaxTrackedSources = 4096;

    private sealed class SourceState
    {
        public int Active;
        public double Tokens;
        public DateTime LastRefillUtc;
    }

    private readonly object _lock = new object();
    private readonly int _maxConnections;
    private readonly int _maxConnectionsPerIp;
    private readonly double _tokensPerMinute;
    private readonly Ipv4Cidr[] _allowedRanges;
    private readonly Dictionary<string, SourceState> _sources = new Dictionary<string, SourceState>(StringComparer.Ordinal);
    private int _active;

    public ConnectionGate(int maxConnections, int maxConnectionsPerIp, int newConnectionsPerIpPerMinute, string[] allowedRemoteCidrs)
    {
        if (maxConnections < 1) throw new ArgumentOutOfRangeException("maxConnections");
        if (maxConnectionsPerIp < 1) throw new ArgumentOutOfRangeException("maxConnectionsPerIp");
        if (newConnectionsPerIpPerMinute < 1) throw new ArgumentOutOfRangeException("newConnectionsPerIpPerMinute");

        _maxConnections = maxConnections;
        _maxConnectionsPerIp = maxConnectionsPerIp;
        _tokensPerMinute = newConnectionsPerIpPerMinute;

        var ranges = new List<Ipv4Cidr>();
        if (allowedRemoteCidrs != null)
        {
            foreach (var cidr in allowedRemoteCidrs)
            {
                if (!string.IsNullOrWhiteSpace(cidr))
                {
                    ranges.Add(Ipv4Cidr.Parse(cidr));
                }
            }
        }

        _allowedRanges = ranges.ToArray();
    }

    public int ActiveConnections
    {
        get
        {
            lock (_lock)
            {
                return _active;
            }
        }
    }

    public int TrackedSources
    {
        get
        {
            lock (_lock)
            {
                return _sources.Count;
            }
        }
    }

    public static IPAddress Normalize(IPAddress address)
    {
        if (address != null && address.AddressFamily == AddressFamily.InterNetworkV6 && address.IsIPv4MappedToIPv6)
        {
            return address.MapToIPv4();
        }

        return address;
    }

    public ConnectionGateDecision TryAcquire(IPAddress remoteAddress, DateTime utcNow)
    {
        var address = Normalize(remoteAddress);
        if (address == null)
        {
            return ConnectionGateDecision.RejectedNotAllowed;
        }

        if (_allowedRanges.Length > 0)
        {
            var allowed = false;
            foreach (var range in _allowedRanges)
            {
                if (range.Contains(address))
                {
                    allowed = true;
                    break;
                }
            }

            if (!allowed)
            {
                return ConnectionGateDecision.RejectedNotAllowed;
            }
        }

        var key = address.ToString();
        lock (_lock)
        {
            SourceState state;
            if (!_sources.TryGetValue(key, out state))
            {
                if (_sources.Count >= MaxTrackedSources)
                {
                    PruneIdleSources(utcNow);
                    if (_sources.Count >= MaxTrackedSources)
                    {
                        return ConnectionGateDecision.RejectedRateLimit;
                    }
                }

                state = new SourceState { Active = 0, Tokens = _tokensPerMinute, LastRefillUtc = utcNow };
                _sources[key] = state;
            }

            Refill(state, utcNow);
            if (state.Tokens < 1.0)
            {
                return ConnectionGateDecision.RejectedRateLimit;
            }

            state.Tokens -= 1.0;

            if (_active >= _maxConnections)
            {
                return ConnectionGateDecision.RejectedTotalLimit;
            }

            if (state.Active >= _maxConnectionsPerIp)
            {
                return ConnectionGateDecision.RejectedPerIpLimit;
            }

            state.Active++;
            _active++;
            return ConnectionGateDecision.Allowed;
        }
    }

    public void Release(IPAddress remoteAddress)
    {
        var address = Normalize(remoteAddress);
        if (address == null)
        {
            return;
        }

        var key = address.ToString();
        lock (_lock)
        {
            SourceState state;
            if (_sources.TryGetValue(key, out state) && state.Active > 0)
            {
                state.Active--;
                if (_active > 0)
                {
                    _active--;
                }
            }
        }
    }

    // Drops sources that have no open connections and a full token bucket, so they carry no state
    // worth keeping. Safe to call with or without _lock held (Monitor locks are re-entrant).
    public void PruneIdleSources(DateTime utcNow)
    {
        lock (_lock)
        {
            var removable = new List<string>();
            foreach (var pair in _sources)
            {
                Refill(pair.Value, utcNow);
                if (pair.Value.Active == 0 && pair.Value.Tokens >= _tokensPerMinute)
                {
                    removable.Add(pair.Key);
                }
            }

            foreach (var key in removable)
            {
                _sources.Remove(key);
            }
        }
    }

    private void Refill(SourceState state, DateTime utcNow)
    {
        var elapsedMinutes = (utcNow - state.LastRefillUtc).TotalMinutes;
        if (elapsedMinutes <= 0)
        {
            return;
        }

        state.Tokens = Math.Min(_tokensPerMinute, state.Tokens + (elapsedMinutes * _tokensPerMinute));
        state.LastRefillUtc = utcNow;
    }
}

public sealed class WslSshRelay
{
    private const int PollDelayMs = 1000;
    private const int ListenBacklog = 32;
    private const int ProcessExitWaitMs = 5000;
    private const int BindRetryDelayMs = 15000;
    private const int PumpDrainWaitMs = 5000;
    private const int RejectionLogIntervalSeconds = 60;
    private readonly WslSshRelayOptions _options;
    private readonly ConnectionGate _gate;
    private readonly object _logLock = new object();
    private readonly object _keeperLock = new object();
    private readonly object _rejectionLogLock = new object();
    private readonly Dictionary<string, DateTime> _lastRejectionLogUtc = new Dictionary<string, DateTime>(StringComparer.Ordinal);
    private readonly SemaphoreSlim _backendLock = new SemaphoreSlim(1, 1);
    private volatile string _backendAddress;
    private Process _instanceKeeperProcess;
    private int _activeConnections;
    private long _lastActivityUtcTicks = DateTime.UtcNow.Ticks;
    private readonly string _wslExe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "wsl.exe");

    public WslSshRelay(WslSshRelayOptions options)
    {
        if (options == null) throw new ArgumentNullException("options");
        if (string.IsNullOrWhiteSpace(options.DistroName)) throw new ArgumentException("DistroName is required.");
        if (options.Port < 1 || options.Port > 65535) throw new ArgumentOutOfRangeException("Port");
        if (string.IsNullOrWhiteSpace(options.LogPath)) throw new ArgumentException("LogPath is required.");

        _options = options;
        _gate = new ConnectionGate(options.MaxConnections, options.MaxConnectionsPerIp, options.NewConnectionsPerIpPerMinute, options.AllowedRemoteCidrs);
    }

    public void Run()
    {
        EnsureLogDirectory();
        Log("WSL SSH relay starting on TCP port " + _options.Port + ".");
        if (!string.IsNullOrWhiteSpace(_options.PreferredListenAddress))
        {
            Log("Preferred LAN address: " + _options.PreferredListenAddress + (string.IsNullOrWhiteSpace(_options.PreferredListenInterfaceAlias) ? "" : " (" + _options.PreferredListenInterfaceAlias + ")"));
        }

        Log("Limits: " + _options.MaxConnections + " connections total, " + _options.MaxConnectionsPerIp + " per source, " + _options.NewConnectionsPerIpPerMinute + " new connections per source per minute" +
            (_options.AllowedRemoteCidrs != null && _options.AllowedRemoteCidrs.Length > 0 ? ", allowed sources " + string.Join(", ", _options.AllowedRemoteCidrs) : "") + ".");

        var listener = StartListener();

        var idleThread = new Thread(IdleMonitorLoop)
        {
            IsBackground = true,
            Name = "WslSshRelayIdleMonitor"
        };
        idleThread.Start();

        while (true)
        {
            TcpClient client = null;
            try
            {
                client = listener.AcceptTcpClient();
                var remoteEndPoint = client.Client.RemoteEndPoint as IPEndPoint;
                var remoteAddress = remoteEndPoint == null ? null : ConnectionGate.Normalize(remoteEndPoint.Address);
                var remoteText = remoteEndPoint == null ? "unknown" : remoteAddress + ":" + remoteEndPoint.Port;

                var decision = _gate.TryAcquire(remoteAddress, DateTime.UtcNow);
                if (decision != ConnectionGateDecision.Allowed)
                {
                    LogRejection(remoteAddress == null ? "unknown" : remoteAddress.ToString(), decision);
                    CloseQuietly(client);
                    client = null;
                    continue;
                }

                client.NoDelay = true;
                EnableKeepAlive(client);
                var acceptedClient = client;
                var acceptedAddress = remoteAddress;
                var acceptedText = remoteText;
                client = null;
                Task.Run(() =>
                {
                    try
                    {
                        HandleClient(acceptedClient, acceptedText);
                    }
                    finally
                    {
                        _gate.Release(acceptedAddress);
                    }
                });
            }
            catch (Exception ex)
            {
                if (client != null)
                {
                    CloseQuietly(client);
                }

                Log("Listener error: " + ex.Message);
                Thread.Sleep(1000);
            }
        }
    }

    private TcpListener StartListener()
    {
        var bindAddress = IPAddress.Any;
        if (!string.IsNullOrWhiteSpace(_options.BindAddress))
        {
            bindAddress = IPAddress.Parse(_options.BindAddress);
        }

        var loggedFailure = false;
        while (true)
        {
            var listener = new TcpListener(bindAddress, _options.Port);
            listener.ExclusiveAddressUse = true;
            try
            {
                listener.Start(ListenBacklog);
                Log("Listening on " + bindAddress + ":" + _options.Port + ".");
                return listener;
            }
            catch (SocketException ex)
            {
                if (!loggedFailure)
                {
                    Log("Cannot listen on " + bindAddress + ":" + _options.Port + " yet (" + ex.Message + "). Retrying every " + (BindRetryDelayMs / 1000) + " seconds.");
                    loggedFailure = true;
                }

                try { listener.Stop(); } catch { }
                Thread.Sleep(BindRetryDelayMs);
            }
        }
    }

    private void HandleClient(TcpClient client, string remoteText)
    {
        Interlocked.Increment(ref _activeConnections);
        UpdateLastActivityUtc();
        var startedUtc = DateTime.UtcNow;
        Log("Connection from " + remoteText + " accepted.");

        try
        {
            var backendAddress = EnsureBackendReady();
            using (var backend = new TcpClient())
            {
                backend.NoDelay = true;
                if (!TryConnect(backend, backendAddress, _options.Port, 1500))
                {
                    throw new InvalidOperationException("Unable to connect to WSL backend at " + backendAddress + ":" + _options.Port + ".");
                }

                EnableKeepAlive(backend);
                using (var clientStream = client.GetStream())
                using (var backendStream = backend.GetStream())
                {
                    var clientToBackend = Task.Run(() => Pump(clientStream, backendStream));
                    var backendToClient = Task.Run(() => Pump(backendStream, clientStream));
                    Task.WaitAny(clientToBackend, backendToClient);

                    // One direction finished: shut both sockets down so the other pump unblocks,
                    // then wait for it so no task is left running or unobserved.
                    ShutdownQuietly(client);
                    ShutdownQuietly(backend);
                    WaitQuietly(clientToBackend, backendToClient);
                }
            }
        }
        catch (Exception ex)
        {
            Log("Connection from " + remoteText + " failed: " + ex.Message);
        }
        finally
        {
            CloseQuietly(client);
            Interlocked.Decrement(ref _activeConnections);
            UpdateLastActivityUtc();
            Log("Connection from " + remoteText + " closed after " + (int)(DateTime.UtcNow - startedUtc).TotalSeconds + "s.");
        }
    }

    private string EnsureBackendReady()
    {
        var cachedAddress = _backendAddress;
        if (!string.IsNullOrWhiteSpace(cachedAddress) && TryConnectToBackend(cachedAddress, 1000))
        {
            EnsureInstanceKeeperRunning();
            return cachedAddress;
        }

        _backendLock.Wait();
        try
        {
            cachedAddress = _backendAddress;
            if (!string.IsNullOrWhiteSpace(cachedAddress) && TryConnectToBackend(cachedAddress, 1000))
            {
                EnsureInstanceKeeperRunning();
                return cachedAddress;
            }

            try
            {
                StartDistroAndSshService();

                for (var attempt = 1; attempt <= 60; attempt++)
                {
                    var address = GetBackendAddress();
                    if (!string.IsNullOrWhiteSpace(address) && TryConnectToBackend(address, 1000))
                    {
                        _backendAddress = address;
                        Log("WSL backend is ready at " + address + ":" + _options.Port + ".");
                        return address;
                    }

                    Thread.Sleep(PollDelayMs);
                }

                throw new InvalidOperationException("WSL did not become ready in time.");
            }
            catch
            {
                _backendAddress = null;
                StopInstanceKeeper();
                throw;
            }
        }
        finally
        {
            _backendLock.Release();
        }
    }

    private void StartDistroAndSshService()
    {
        RunProcess("Starting WSL distro", _wslExe, "-d", _options.DistroName, "--cd", "/", "--exec", "/bin/true");
        EnsureInstanceKeeperRunning();

        TryRunProcess("Enable ssh.service", _wslExe, "-d", _options.DistroName, "--cd", "/", "-u", "root", "--exec", "/usr/bin/systemctl", "enable", "ssh.service");
        TryRunProcess("Disable ssh.socket", _wslExe, "-d", _options.DistroName, "--cd", "/", "-u", "root", "--exec", "/usr/bin/systemctl", "disable", "ssh.socket");

        if (!TryRunProcess("Start ssh.service", _wslExe, "-d", _options.DistroName, "--cd", "/", "-u", "root", "--exec", "/usr/bin/systemctl", "start", "ssh.service"))
        {
            if (!TryRunProcess("Start ssh via service", _wslExe, "-d", _options.DistroName, "--cd", "/", "-u", "root", "--exec", "/usr/sbin/service", "ssh", "start"))
            {
                throw new InvalidOperationException("Unable to start ssh.service inside WSL.");
            }
        }
    }

    private void EnsureInstanceKeeperRunning()
    {
        lock (_keeperLock)
        {
            if (_instanceKeeperProcess != null)
            {
                if (!_instanceKeeperProcess.HasExited)
                {
                    return;
                }

                try
                {
                    Log("WSL instance keeper exited with code " + _instanceKeeperProcess.ExitCode + ".");
                }
                catch
                {
                }

                _instanceKeeperProcess.Dispose();
                _instanceKeeperProcess = null;
            }

            // The keeper is a plain sleep loop and does not need root or a login shell.
            _instanceKeeperProcess = StartBackgroundProcess(
                "Start WSL instance keeper",
                _wslExe,
                "-d",
                _options.DistroName,
                "--cd",
                "/",
                "--exec",
                "/bin/sh",
                "-c",
                "trap 'exit 0' TERM INT; while :; do /bin/sleep 3600; done");
            Log("WSL instance keeper started.");
        }
    }

    private void StopInstanceKeeper()
    {
        Process keeperToStop = null;
        lock (_keeperLock)
        {
            keeperToStop = _instanceKeeperProcess;
            _instanceKeeperProcess = null;
        }

        if (keeperToStop == null)
        {
            return;
        }

        try
        {
            if (!keeperToStop.HasExited)
            {
                try
                {
                    keeperToStop.Kill();
                }
                catch (InvalidOperationException)
                {
                }
                catch (System.ComponentModel.Win32Exception)
                {
                }

                TryWaitForExit(keeperToStop, ProcessExitWaitMs);
            }
        }
        finally
        {
            keeperToStop.Dispose();
        }
    }

    private string GetBackendAddress()
    {
        var output = RunProcess("Read WSL IPv4 address", _wslExe, "-d", _options.DistroName, "--cd", "/", "--exec", "/bin/hostname", "-I");
        var tokens = output.Split(new[] { ' ', '\r', '\n', '\t' }, StringSplitOptions.RemoveEmptyEntries);
        foreach (var token in tokens)
        {
            IPAddress address;
            if (IPAddress.TryParse(token, out address) && address.AddressFamily == AddressFamily.InterNetwork)
            {
                return token;
            }
        }

        return null;
    }

    private bool TryConnectToBackend(string address, int timeoutMs)
    {
        using (var probe = new TcpClient())
        {
            return TryConnect(probe, address, _options.Port, timeoutMs);
        }
    }

    private static bool TryConnect(TcpClient client, string address, int port, int timeoutMs)
    {
        try
        {
            var connectTask = client.ConnectAsync(address, port);
            if (!connectTask.Wait(timeoutMs))
            {
                // Observe the eventual outcome so a late failure is not reported as unobserved.
                connectTask.ContinueWith(t => { var ignored = t.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                return false;
            }

            return client.Connected;
        }
        catch
        {
            return false;
        }
    }

    private static void Pump(NetworkStream source, NetworkStream destination)
    {
        var buffer = new byte[8192];
        int read;
        while ((read = source.Read(buffer, 0, buffer.Length)) > 0)
        {
            destination.Write(buffer, 0, read);
        }
    }

    private static void EnableKeepAlive(TcpClient client)
    {
        try
        {
            client.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
        }
        catch
        {
        }
    }

    private static void ShutdownQuietly(TcpClient client)
    {
        try
        {
            client.Client.Shutdown(SocketShutdown.Both);
        }
        catch
        {
        }
    }

    private static void CloseQuietly(TcpClient client)
    {
        try
        {
            client.Close();
        }
        catch
        {
        }
    }

    private static void WaitQuietly(params Task[] tasks)
    {
        try
        {
            Task.WaitAll(tasks, PumpDrainWaitMs);
        }
        catch (AggregateException)
        {
        }

        foreach (var task in tasks)
        {
            if (task.IsFaulted)
            {
                var ignored = task.Exception;
            }
        }
    }

    private void IdleMonitorLoop()
    {
        var lastPruneUtc = DateTime.UtcNow;
        while (true)
        {
            Thread.Sleep(5000);

            if ((DateTime.UtcNow - lastPruneUtc).TotalMinutes >= 5)
            {
                _gate.PruneIdleSources(DateTime.UtcNow);
                PruneRejectionLog();
                lastPruneUtc = DateTime.UtcNow;
            }

            if (Interlocked.CompareExchange(ref _activeConnections, 0, 0) > 0)
            {
                continue;
            }

            var backendAddress = _backendAddress;
            if (string.IsNullOrWhiteSpace(backendAddress))
            {
                continue;
            }

            var idleSeconds = (DateTime.UtcNow - GetLastActivityUtc()).TotalSeconds;
            if (idleSeconds < _options.IdleShutdownSeconds)
            {
                continue;
            }

            if (_backendLock.Wait(0))
            {
                try
                {
                    if (Interlocked.CompareExchange(ref _activeConnections, 0, 0) > 0)
                    {
                        continue;
                    }

                    if ((DateTime.UtcNow - GetLastActivityUtc()).TotalSeconds < _options.IdleShutdownSeconds)
                    {
                        continue;
                    }

                    Log("Idle timeout reached. Terminating WSL distro " + _options.DistroName + ".");
                    if (!TryRunProcess("Terminate WSL distro", _wslExe, "--terminate", _options.DistroName))
                    {
                        Log("WSL terminate returned a non-zero exit code.");
                    }

                    StopInstanceKeeper();
                    _backendAddress = null;
                    UpdateLastActivityUtc();
                }
                finally
                {
                    _backendLock.Release();
                }
            }
        }
    }

    private bool TryRunProcess(string description, string fileName, params string[] args)
    {
        try
        {
            RunProcess(description, fileName, args);
            return true;
        }
        catch (Exception ex)
        {
            Log(description + " failed: " + ex.Message);
            return false;
        }
    }

    private static ProcessStartInfo CreateStartInfo(string fileName, string[] args)
    {
        return new ProcessStartInfo
        {
            FileName = fileName,
            Arguments = BuildArguments(args),
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true
        };
    }

    private Process StartBackgroundProcess(string description, string fileName, params string[] args)
    {
        var process = Process.Start(CreateStartInfo(fileName, args));
        if (process == null)
        {
            throw new InvalidOperationException(description + " failed to start.");
        }

        CloseQuietly(process.StandardInput);
        Task.Run(() => DrainReader(process.StandardOutput));
        Task.Run(() => DrainReader(process.StandardError));
        return process;
    }

    private string RunProcess(string description, string fileName, params string[] args)
    {
        using (var process = Process.Start(CreateStartInfo(fileName, args)))
        {
            if (process == null)
            {
                throw new InvalidOperationException(description + " failed to start.");
            }

            CloseQuietly(process.StandardInput);

            // Read both streams concurrently so a full stderr pipe cannot deadlock the child.
            var stdoutTask = process.StandardOutput.ReadToEndAsync();
            var stderrTask = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit(_options.ProcessTimeoutMs))
            {
                try { process.Kill(); } catch { }
                TryWaitForExit(process, ProcessExitWaitMs);
                throw new TimeoutException(description + " did not finish within " + (_options.ProcessTimeoutMs / 1000) + " seconds.");
            }

            var stdout = GetTaskText(stdoutTask);
            var stderr = GetTaskText(stderrTask);
            if (process.ExitCode != 0)
            {
                var message = string.IsNullOrWhiteSpace(stderr) ? stdout : stderr;
                var combined = string.IsNullOrWhiteSpace(message) ? ("exit code " + process.ExitCode) : message.Replace("\0", "").Trim();
                throw new InvalidOperationException(description + " failed with exit code " + process.ExitCode + ". " + combined);
            }

            return stdout;
        }
    }

    private static string GetTaskText(Task<string> task)
    {
        try
        {
            return task.Wait(ProcessExitWaitMs) ? task.Result : "";
        }
        catch
        {
            return "";
        }
    }

    private static void CloseQuietly(StreamWriter writer)
    {
        try
        {
            writer.Close();
        }
        catch
        {
        }
    }

    private static void DrainReader(StreamReader reader)
    {
        try
        {
            reader.ReadToEnd();
        }
        catch
        {
        }
        finally
        {
            reader.Dispose();
        }
    }

    private static void TryWaitForExit(Process process, int timeoutMs)
    {
        try
        {
            process.WaitForExit(timeoutMs);
        }
        catch
        {
        }
    }

    private static string BuildArguments(string[] args)
    {
        var builder = new StringBuilder();
        for (var index = 0; index < args.Length; index++)
        {
            if (index > 0)
            {
                builder.Append(' ');
            }

            builder.Append(QuoteArgument(args[index]));
        }

        return builder.ToString();
    }

    // Quotes one argument using the rules of CommandLineToArgvW: backslashes are only special
    // when they precede a double quote.
    public static string QuoteArgument(string arg)
    {
        if (string.IsNullOrEmpty(arg))
        {
            return "\"\"";
        }

        var needsQuotes = false;
        for (var i = 0; i < arg.Length; i++)
        {
            var c = arg[i];
            if (char.IsWhiteSpace(c) || c == '\"')
            {
                needsQuotes = true;
                break;
            }
        }

        if (!needsQuotes)
        {
            return arg;
        }

        var builder = new StringBuilder();
        builder.Append('\"');
        var backslashes = 0;
        foreach (var c in arg)
        {
            if (c == '\\')
            {
                backslashes++;
                continue;
            }

            if (c == '\"')
            {
                builder.Append('\\', (backslashes * 2) + 1);
                builder.Append('\"');
            }
            else
            {
                builder.Append('\\', backslashes);
                builder.Append(c);
            }

            backslashes = 0;
        }

        builder.Append('\\', backslashes * 2);
        builder.Append('\"');
        return builder.ToString();
    }

    private void LogRejection(string source, ConnectionGateDecision decision)
    {
        var key = source + "|" + decision;
        var now = DateTime.UtcNow;
        lock (_rejectionLogLock)
        {
            DateTime last;
            if (_lastRejectionLogUtc.TryGetValue(key, out last) && (now - last).TotalSeconds < RejectionLogIntervalSeconds)
            {
                return;
            }

            if (_lastRejectionLogUtc.Count >= 4096)
            {
                _lastRejectionLogUtc.Clear();
            }

            _lastRejectionLogUtc[key] = now;
        }

        Log("Rejected connection from " + source + ": " + decision + " (further identical rejections are logged at most once per minute).");
    }

    private void PruneRejectionLog()
    {
        var now = DateTime.UtcNow;
        lock (_rejectionLogLock)
        {
            var expired = new List<string>();
            foreach (var pair in _lastRejectionLogUtc)
            {
                if ((now - pair.Value).TotalSeconds >= RejectionLogIntervalSeconds)
                {
                    expired.Add(pair.Key);
                }
            }

            foreach (var key in expired)
            {
                _lastRejectionLogUtc.Remove(key);
            }
        }
    }

    private void EnsureLogDirectory()
    {
        var directory = Path.GetDirectoryName(_options.LogPath);
        if (!string.IsNullOrWhiteSpace(directory))
        {
            Directory.CreateDirectory(directory);
        }
    }

    private void UpdateLastActivityUtc()
    {
        Interlocked.Exchange(ref _lastActivityUtcTicks, DateTime.UtcNow.Ticks);
    }

    private DateTime GetLastActivityUtc()
    {
        return new DateTime(Interlocked.Read(ref _lastActivityUtcTicks), DateTimeKind.Utc);
    }

    private void RotateLogIfNeeded()
    {
        var info = new FileInfo(_options.LogPath);
        if (!info.Exists || info.Length < _options.MaxLogBytes)
        {
            return;
        }

        var archivePath = _options.LogPath + ".1";
        if (File.Exists(archivePath))
        {
            File.Delete(archivePath);
        }

        File.Move(_options.LogPath, archivePath);
    }

    private void Log(string message)
    {
        var line = DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss") + " " + message;
        lock (_logLock)
        {
            try
            {
                RotateLogIfNeeded();
                File.AppendAllText(_options.LogPath, line + Environment.NewLine, new UTF8Encoding(false));
            }
            catch
            {
                // Logging must never take the relay down (disk full, file locked by a reader, ...).
            }
        }

        try
        {
            Console.WriteLine(line);
        }
        catch
        {
        }
    }
}
