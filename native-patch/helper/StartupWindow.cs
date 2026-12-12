using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

internal static partial class CodexNativeQuotaPatch
{
    private static Task WaitForCodexStartAsync()
    {
        return Task.Run(() => WaitForCodexWindow());
    }

    private static void WaitForCodexWindow()
    {
        // Window events work in the limited user session; kernel process-trace subscriptions may not.
        var ownerThread = GetCurrentThreadId();
        NativeMessage message;
        PeekMessage(out message, IntPtr.Zero, 0, 0, 0); // Create the queue before callbacks can post to it.
        var pending = true;
        var startupGrace = false;
        Exception callbackError = null;
        WinEventCallback callback = (hook, kind, window, objectId, childId, thread, time) =>
        {
            try
            {
                if (window == IntPtr.Zero || objectId != 0 || childId != 0 || !IsCodexWindow(window)) return;
                if (!pending)
                {
                    pending = true;
                    startupGrace = true;
                    if (!PostThreadMessage(ownerThread, 0x8001, UIntPtr.Zero, IntPtr.Zero))
                        callbackError = new Win32Exception(Marshal.GetLastWin32Error());
                }
            }
            catch (Exception error)
            {
                // Never throw across the native callback boundary.
                callbackError = error;
                PostThreadMessage(ownerThread, 0x8001, UIntPtr.Zero, IntPtr.Zero);
            }
        };
        var callbackHandle = GCHandle.Alloc(callback);
        var foregroundHook = IntPtr.Zero;
        var shownHook = IntPtr.Zero;
        try
        {
            // WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS: no DLL injection, no self-dialog loop.
            foregroundHook = SetWinEventHook(0x0003, 0x0003, IntPtr.Zero, callback, 0, 0, 2);
            shownHook = SetWinEventHook(0x8002, 0x8002, IntPtr.Zero, callback, 0, 0, 2);
            if (foregroundHook == IntPtr.Zero || shownHook == IntPtr.Zero)
                throw new InvalidOperationException("Codex window observation could not start");
            while (true)
            {
                if (callbackError != null) throw new IOException("Codex window observation failed", callbackError);
                if (pending)
                {
                    pending = false;
                    if (startupGrace) Thread.Sleep(2000); // One coalesced startup delay, before process discovery.
                    startupGrace = false;
                    if (InspectCodexStartup()) return;
                    continue;
                }
                var received = GetMessage(out message, IntPtr.Zero, 0, 0);
                if (received == 0) return;
                if (received < 0) throw new Win32Exception(Marshal.GetLastWin32Error());
                TranslateMessage(ref message);
                DispatchMessage(ref message);
            }
        }
        finally
        {
            if (shownHook != IntPtr.Zero) UnhookWinEvent(shownHook);
            if (foregroundHook != IntPtr.Zero) UnhookWinEvent(foregroundHook);
            callbackHandle.Free();
        }
    }

    private static bool IsCodexWindow(IntPtr window)
    {
        uint processId;
        GetWindowThreadProcessId(window, out processId);
        if (processId == 0) return false;
        try
        {
            using (var process = Process.GetProcessById((int)processId))
                return String.Equals(process.ProcessName, "ChatGPT", StringComparison.OrdinalIgnoreCase);
        }
        catch (ArgumentException) { return false; } // A short-lived window may already have closed.
        catch (InvalidOperationException) { return false; }
        catch (Win32Exception) { return false; }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeMessage
    {
        public IntPtr Window;
        public uint Message;
        public UIntPtr WParam;
        public IntPtr LParam;
        public uint Time;
        public int X, Y;
        public uint Private;
    }

    private delegate void WinEventCallback(IntPtr hook, uint kind, IntPtr window, int objectId, int childId, uint thread, uint time);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    private static extern IntPtr SetWinEventHook(uint minimum, uint maximum, IntPtr module, WinEventCallback callback, uint process, uint thread, uint flags);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnhookWinEvent(IntPtr hook);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetMessage(out NativeMessage message, IntPtr window, uint minimum, uint maximum);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PeekMessage(out NativeMessage message, IntPtr window, uint minimum, uint maximum, uint remove);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostThreadMessage(uint thread, uint message, UIntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TranslateMessage(ref NativeMessage message);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr DispatchMessage(ref NativeMessage message);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
}
