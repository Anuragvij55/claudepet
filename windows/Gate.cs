// Approval gate (PermissionRequest hook <-> ClaudePet app)
//
// The hook (`ClaudePet.exe --hook`) hands a permission request to the running app over a named pipe and
// waits for the answer. Both ends check that the other side is a process running this very exe, and the
// pipe only accepts the current user, so a script talking to the pipe can't approve anything. The app only
// answers "allow" when you click Allow. No answer / no app running = Claude's normal prompt.
// Auto-allow lives only in the app's memory (never on disk), so no session can switch it on for itself.

using System;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace ClaudePet;

public static class Gate
{
    public static string PipeName =>
        Environment.GetEnvironmentVariable("CLAUDEPET_PIPE") is { Length: > 0 } p ? p : "claudepet-gate-" + Environment.UserName;

    static readonly TimeSpan HookWait = TimeSpan.FromSeconds(Hooks.Timeout - 10); // just under the hook's timeout, so the hook never errors out

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref uint size);

    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);

    static string? ExePath(uint pid)
    {
        var h = OpenProcess(0x1000 /* PROCESS_QUERY_LIMITED_INFORMATION */, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            var sb = new StringBuilder(1024);
            uint n = (uint)sb.Capacity;
            return QueryFullProcessImageNameW(h, 0, sb, ref n) ? sb.ToString() : null;
        }
        finally { CloseHandle(h); }
    }

    static readonly string Self = ExePath((uint)Environment.ProcessId) ?? Environment.ProcessPath ?? "";

    static bool IsSelf(uint pid) => pid != 0 && Self.Length > 0 && string.Equals(ExePath(pid), Self, StringComparison.OrdinalIgnoreCase);

    static bool ClientIsSelf(NamedPipeServerStream p) => GetNamedPipeClientProcessId(p.SafePipeHandle, out var pid) && IsSelf(pid);

    static bool ServerIsSelf(NamedPipeClientStream p) => GetNamedPipeServerProcessId(p.SafePipeHandle, out var pid) && IsSelf(pid);

    static async Task<string?> ReadLineAsync(Stream s, CancellationToken ct, int max = 1 << 20)
    {
        var buf = new MemoryStream();
        var one = new byte[1];
        while (buf.Length < max)
        {
            if (await s.ReadAsync(one, ct) == 0) return null;
            if (one[0] == (byte)'\n') return Encoding.UTF8.GetString(buf.ToArray());
            buf.WriteByte(one[0]);
        }
        return null;
    }

    /// Sends one line and closes the pipe once the hook has read it.
    public static void Reply(NamedPipeServerStream pipe, string text)
    {
        try
        {
            pipe.Write(Encoding.UTF8.GetBytes(text + "\n"));
            pipe.Flush();
            pipe.WaitForPipeDrain();
        }
        catch { }
        finally { pipe.Dispose(); }
    }

    /// App side: accept requests from hooks running this same exe. `onRequest` gets the request and the open pipe
    /// to answer on; it runs on a background thread.
    public static void Serve(string name, Action<JsonObject, NamedPipeServerStream> onRequest)
    {
        Task.Run(async () =>
        {
            while (true)
            {
                NamedPipeServerStream pipe;
                try
                {
                    pipe = new NamedPipeServerStream(name, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
                                                     PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                    await pipe.WaitForConnectionAsync();
                }
                catch (Exception)
                {
                    await Task.Delay(1000);
                    continue;
                }
                _ = Task.Run(async () =>
                {
                    try
                    {
                        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2)); // a client that never sends can't hang on
                        if (ClientIsSelf(pipe) && await ReadLineAsync(pipe, cts.Token) is string line && JsonNode.Parse(line) is JsonObject o)
                            onRequest(o, pipe);
                        else
                            pipe.Dispose();
                    }
                    catch { pipe.Dispose(); }
                });
            }
        });
    }

    /// Completes when the hook on the other end goes away (its timeout, or the turn was stopped).
    public static async Task WaitForHangUp(NamedPipeServerStream pipe)
    {
        var b = new byte[1];
        try
        {
            while (await pipe.ReadAsync(b) > 0) { }
        }
        catch { }
    }

    /// Hook side: hand the request to the app and wait. null = let Claude show its normal prompt.
    static string? Ask(string name, JsonObject request, TimeSpan wait)
    {
        try
        {
            using var c = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            c.Connect(500);
            if (!ServerIsSelf(c)) return null;
            c.Write(Encoding.UTF8.GetBytes(request.ToJsonString() + "\n"));
            c.Flush();
            using var cts = new CancellationTokenSource(wait);
            return ReadLineAsync(c, cts.Token).GetAwaiter().GetResult();
        }
        catch { return null; }
    }

    public static void RunHook()
    {
        if ((Environment.GetEnvironmentVariable("CLAUDE_CODE_ENTRYPOINT") ?? "").StartsWith("sdk")) return; // background workers
        JsonObject? o;
        try
        {
            using var stdin = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8);
            o = JsonNode.Parse(stdin.ReadToEnd()) as JsonObject;
        }
        catch { return; }
        var tool = Json.Str(o?["tool_name"]);
        if (o == null || tool == null || tool is "AskUserQuestion" or "ExitPlanMode") return; // need a real answer, not allow/deny
        var request = new JsonObject
        {
            ["session_id"] = Json.Str(o["session_id"]) ?? "",
            ["cwd"] = Json.Str(o["cwd"]) ?? "",
            ["tool"] = tool,
            ["detail"] = Transcript.Detail(tool, o["tool_input"] as JsonObject ?? new JsonObject(), full: true),
            ["brief"] = Transcript.Detail(tool, o["tool_input"] as JsonObject ?? new JsonObject()),
        };
        JsonObject decision;
        switch (Ask(PipeName, request, HookWait))
        {
            case "allow": decision = new JsonObject { ["behavior"] = "allow" }; break;
            case "deny": decision = new JsonObject { ["behavior"] = "deny", ["message"] = "Denied in ClaudePet." }; break;
            default: return;
        }
        var answer = new JsonObject
        {
            ["hookSpecificOutput"] = new JsonObject { ["hookEventName"] = "PermissionRequest", ["decision"] = decision },
        };
        using var stdout = Console.OpenStandardOutput();
        stdout.Write(Encoding.UTF8.GetBytes(answer.ToJsonString()));
        stdout.Flush();
    }
}
