#Requires -Version 5.1
Set-StrictMode -Version Latest

# Windows only. Starts a program without letting its window take keyboard focus, and keeps its windows
# where the caller says without activating them. It never calls SetForegroundWindow, sends no input and
# makes no window topmost. Every native call goes through one of the small functions below that a test
# replaces (Start-NoActProcess, Start-NoActDesktopProcess, Set-NoActWindowPosition, Get-NoActWindowList,
# Get-NoActForegroundProcessId, Set-NoActErrorMode, Get-NoActAudioSessionList), so the logic runs without
# a desktop.

$script:NoActNativeReady = $false
$script:NoActDisplay = $null

function Initialize-NoActNative {
    # Compiles the P/Invoke classes on first use, so importing the module on a system without Windows works.
    # The namespace carries the version: a session that already loaded an older NoActivate keeps its own
    # classes, and these compile beside them instead of being skipped.
    if ($script:NoActNativeReady) { return }
    if (-not ('UppercutLabs.NoActivate.V1_1.NativeMethods' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
namespace UppercutLabs.NoActivate.V1_1 {
    // Core Audio, declared in vtable order. Methods this code never calls keep their slot with IntPtr parameters.
    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDeviceEnumerator {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
    }
    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDeviceCollection {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int Item(uint index, out IMMDevice device);
    }
    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMDevice {
        [PreserveSig] int Activate(ref Guid iid, int context, IntPtr parameters, [MarshalAs(UnmanagedType.IUnknown)] out object instance);
        [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    }
    [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioSessionManager2 {
        [PreserveSig] int GetAudioSessionControl(IntPtr sessionGuid, int flags, out IntPtr control);
        [PreserveSig] int GetSimpleAudioVolume(IntPtr sessionGuid, int flags, out IntPtr volume);
        [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator sessions);
        [PreserveSig] int RegisterSessionNotification(IAudioSessionNotification notification);
        [PreserveSig] int UnregisterSessionNotification(IAudioSessionNotification notification);
    }
    [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioSessionEnumerator {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetSession(int index, [MarshalAs(UnmanagedType.IUnknown)] out object session);
    }
    [ComImport, Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioSessionControl2 {
        [PreserveSig] int GetState(out int state);
        [PreserveSig] int GetDisplayName(out IntPtr name);
        [PreserveSig] int SetDisplayName(IntPtr name, IntPtr context);
        [PreserveSig] int GetIconPath(out IntPtr path);
        [PreserveSig] int SetIconPath(IntPtr path, IntPtr context);
        [PreserveSig] int GetGroupingParam(out Guid grouping);
        [PreserveSig] int SetGroupingParam(IntPtr grouping, IntPtr context);
        [PreserveSig] int RegisterAudioSessionNotification(IntPtr events);
        [PreserveSig] int UnregisterAudioSessionNotification(IntPtr events);
        [PreserveSig] int GetSessionIdentifier(out IntPtr id);
        [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr id);
        [PreserveSig] int GetProcessId(out uint pid);
    }
    [ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface ISimpleAudioVolume {
        [PreserveSig] int SetMasterVolume(float level, ref Guid context);
        [PreserveSig] int GetMasterVolume(out float level);
        [PreserveSig] int SetMute(int mute, ref Guid context);
        [PreserveSig] int GetMute(out int mute);
    }
    [ComImport, Guid("641DD20B-4D41-49CC-ABA3-174B9477BB08"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IAudioSessionNotification {
        [PreserveSig] int OnSessionCreated([MarshalAs(UnmanagedType.IUnknown)] object session);
    }

    public sealed class AudioSessionInfo {
        public int ProcessId; public bool Muted; public string State; public string Device;
    }

    // Mutes every audio session, on every active render endpoint, that belongs to a process in a job. It
    // checks every 100 ms on its own MTA thread and also when Windows reports a new session, and re-mutes a
    // session that something else unmuted. It never unmutes: Windows saves a session's mute for its program
    // and endpoint when the session's last stream ends, and a change made after that is not saved, so a mute
    // could only be put back while the program can still play.
    [ComVisible(true)]
    public sealed class AudioMuter : IAudioSessionNotification {
        static readonly Guid Context = new Guid("8f0e3c55-1b6e-4d43-9a3a-6e6f61637431");
        static readonly Guid ClsidEnumerator = new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E");
        static readonly Guid IidManager2 = new Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F");
        static readonly List<AudioMuter> Live = new List<AudioMuter>();
        public const int IntervalMilliseconds = 100;

        readonly IntPtr job;
        readonly bool ownsJob;
        readonly bool untilJobEmpty;
        readonly AutoResetEvent wake = new AutoResetEvent(false);
        readonly ManualResetEvent ready = new ManualResetEvent(false);
        readonly HashSet<string> muted = new HashSet<string>();
        readonly Dictionary<string, IAudioSessionManager2> managers = new Dictionary<string, IAudioSessionManager2>();
        IMMDeviceEnumerator enumerator;
        Thread thread;
        volatile bool stopping;
        volatile string error;

        // untilJobEmpty: the watcher ends by itself, and closes the job when it owns it, once the job is empty.
        public AudioMuter(IntPtr job, bool ownsJob, bool untilJobEmpty) {
            this.job = job; this.ownsJob = ownsJob; this.untilJobEmpty = untilJobEmpty;
        }

        public string Error { get { return error; } }
        public int MutedSessions { get { lock (muted) { return muted.Count; } } }

        // Returns once the first pass over every endpoint is done and new-session notifications are on.
        public void Start() {
            lock (Live) { Live.Add(this); }
            thread = new Thread(Run);
            thread.IsBackground = true;
            thread.SetApartmentState(ApartmentState.MTA);
            thread.Start();
            if (!ready.WaitOne(10000)) error = "the audio watcher did not start within 10 seconds";
        }

        public void Stop() {
            stopping = true;
            wake.Set();
            if (thread != null) thread.Join(10000);
        }

        public int OnSessionCreated(object session) {
            try {
                if (!stopping) Mute(session, new HashSet<int>(NativeMethods.JobProcessIds(job)), "");
            } catch (Exception e) { error = "new session: " + e.Message; }
            finally { Release(session); }
            wake.Set();
            return 0;
        }

        void Run() {
            try {
                enumerator = (IMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(ClsidEnumerator));
                RefreshDevices();
                Scan();
            } catch (Exception e) { error = "audio watcher: " + e.Message; }
            ready.Set();
            try {
                int tick = 0;
                while (!stopping) {
                    wake.WaitOne(IntervalMilliseconds);
                    if (stopping) break;
                    if (enumerator != null) {
                        if (++tick % 10 == 0) RefreshDevices();
                        Scan();
                    }
                    if (untilJobEmpty && NativeMethods.JobProcessIds(job).Length == 0) break;
                }
            } catch (Exception e) { error = "audio watcher: " + e.Message; }
            finally {
                try { Finish(); } catch (Exception e) { error = "audio watcher: " + e.Message; }
                lock (Live) { Live.Remove(this); }
            }
        }

        void RefreshDevices() {
            IMMDeviceCollection devices;
            if (enumerator.EnumAudioEndpoints(0, 1, out devices) != 0) return;   // eRender, DEVICE_STATE_ACTIVE
            uint count; devices.GetCount(out count);
            for (uint i = 0; i < count; i++) {
                IMMDevice device; string id;
                if (devices.Item(i, out device) != 0 || device.GetId(out id) != 0 || managers.ContainsKey(id)) { Release(device); continue; }
                Guid iid = IidManager2; object instance;
                int hr = device.Activate(ref iid, 23, IntPtr.Zero, out instance);   // CLSCTX_ALL
                Release(device);
                if (hr != 0) continue;
                IAudioSessionManager2 manager = (IAudioSessionManager2)instance;
                IAudioSessionEnumerator first;
                if (manager.GetSessionEnumerator(out first) == 0) Release(first);   // no notifications before this call
                manager.RegisterSessionNotification(this);
                managers[id] = manager;
            }
            Release(devices);
        }

        void Scan() {
            HashSet<int> pids = new HashSet<int>(NativeMethods.JobProcessIds(job));
            if (pids.Count == 0) return;
            foreach (KeyValuePair<string, IAudioSessionManager2> pair in managers) {
                IAudioSessionEnumerator sessions;
                if (pair.Value.GetSessionEnumerator(out sessions) != 0) continue;
                int count; sessions.GetCount(out count);
                for (int i = 0; i < count; i++) {
                    object session;
                    if (sessions.GetSession(i, out session) != 0) continue;
                    try { Mute(session, pids, pair.Key); } finally { Release(session); }
                }
                Release(sessions);
            }
        }

        // Lets go of one reference as soon as it is done with, instead of waiting for the garbage collector. A COM
        // object reached twice shares one wrapper in this process (also with Read), so each reference taken is
        // released once, never all of them at once.
        static void Release(object instance) {
            if (instance != null && Marshal.IsComObject(instance)) Marshal.ReleaseComObject(instance);
        }

        void Mute(object session, HashSet<int> pids, string device) {
            IAudioSessionControl2 control = session as IAudioSessionControl2;
            ISimpleAudioVolume volume = session as ISimpleAudioVolume;
            if (control == null || volume == null) return;
            uint pid;
            if (control.GetProcessId(out pid) != 0 || !pids.Contains((int)pid)) return;   // S_OK only: one process
            string key = InstanceId(control);
            if (key == null) key = device + "|" + pid;
            lock (muted) { muted.Add(key); }
            int state;
            if (volume.GetMute(out state) == 0 && state == 0) { Guid context = Context; volume.SetMute(1, ref context); }
        }

        static string InstanceId(IAudioSessionControl2 control) {
            IntPtr text;
            if (control.GetSessionInstanceIdentifier(out text) != 0 || text == IntPtr.Zero) return null;
            try { return Marshal.PtrToStringUni(text); } finally { Marshal.FreeCoTaskMem(text); }
        }

        void Finish() {
            foreach (IAudioSessionManager2 manager in managers.Values) {
                try { manager.UnregisterSessionNotification(this); } catch { }
                Release(manager);
            }
            managers.Clear();
            Release(enumerator);
            enumerator = null;
            if (ownsJob) NativeMethods.CloseJob(job);
        }

        // Every session of the given processes on every active render endpoint, read once.
        public static AudioSessionInfo[] Read(int[] processIds) {
            List<AudioSessionInfo> found = new List<AudioSessionInfo>();
            Exception failure = null;
            Thread reader = new Thread(delegate () {
                try {
                    HashSet<int> wanted = new HashSet<int>(processIds);
                    IMMDeviceEnumerator devicesEnumerator = (IMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(ClsidEnumerator));
                    IMMDeviceCollection devices;
                    if (devicesEnumerator.EnumAudioEndpoints(0, 1, out devices) != 0) return;
                    uint count; devices.GetCount(out count);
                    for (uint i = 0; i < count; i++) {
                        IMMDevice device; string id;
                        if (devices.Item(i, out device) != 0 || device.GetId(out id) != 0) continue;
                        Guid iid = IidManager2; object instance;
                        if (device.Activate(ref iid, 23, IntPtr.Zero, out instance) != 0) continue;
                        IAudioSessionEnumerator sessions;
                        if (((IAudioSessionManager2)instance).GetSessionEnumerator(out sessions) != 0) continue;
                        int n; sessions.GetCount(out n);
                        for (int j = 0; j < n; j++) {
                            object session;
                            if (sessions.GetSession(j, out session) != 0) continue;
                            IAudioSessionControl2 control = session as IAudioSessionControl2;
                            ISimpleAudioVolume volume = session as ISimpleAudioVolume;
                            uint pid; int mute; int state;
                            if (control != null && volume != null && control.GetProcessId(out pid) == 0 && wanted.Contains((int)pid)) {
                                volume.GetMute(out mute); control.GetState(out state);
                                AudioSessionInfo info = new AudioSessionInfo();
                                info.ProcessId = (int)pid; info.Muted = mute != 0; info.Device = id;
                                info.State = state == 1 ? "Active" : state == 2 ? "Expired" : "Inactive";
                                found.Add(info);
                            }
                            Release(session);
                        }
                        Release(sessions); Release(instance);
                    }
                    Release(devicesEnumerator);
                } catch (Exception e) { failure = e; }
            });
            reader.SetApartmentState(ApartmentState.MTA);
            reader.Start();
            reader.Join();
            if (failure != null) throw failure;
            return found.ToArray();
        }
    }

    public sealed class LaunchResult { public int ProcessId; public string AudioError; }
    public sealed class RunResult { public string Summary; public int MutedSessions; public string AudioError; }

    public static class NativeMethods {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct STARTUPINFO {
            public int cb; public string reserved; public string desktop; public string title;
            public int x, y, xSize, ySize, xChars, yChars, fillAttribute, flags;
            public short showWindow, reserved2;
            public IntPtr reserved3, stdInput, stdOutput, stdError;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct PROCESS_INFORMATION { public IntPtr process, thread; public int processId, threadId; }
        [StructLayout(LayoutKind.Sequential)]
        struct RECT { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)]
        struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit;
            public UIntPtr Affinity; public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct IO_COUNTERS { public ulong Read, Write, Other, ReadBytes, WriteBytes, OtherBytes; }
        [StructLayout(LayoutKind.Sequential)]
        struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
            public JOBOBJECT_BASIC_LIMIT_INFORMATION Basic; public IO_COUNTERS Io;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit,
            uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
        [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr h, out uint code);
        [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr h, uint code);
        [DllImport("kernel32.dll")] static extern uint ResumeThread(IntPtr h);
        [DllImport("kernel32.dll")] static extern uint SetErrorMode(uint mode);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObjectW(IntPtr sa, string name);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, int size);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateJobObject(IntPtr job, uint code);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool QueryInformationJobObject(IntPtr job, int infoClass, IntPtr info, int size, IntPtr returned);
        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr CreateDesktopW(string name, IntPtr device, IntPtr devMode, uint flags, uint access, IntPtr sa);
        [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr h);
        [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
        delegate bool EnumProc(IntPtr h, IntPtr p);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr p);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int hh, uint flags);
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();

        const uint CreateSuspended = 0x4;
        const uint KillOnJobClose = 0x2000, DieOnUnhandledException = 0x400, BreakawayOk = 0x800;

        public static uint SetMode(uint mode) { return SetErrorMode(mode); }

        static IntPtr CreateJob(uint limits) {
            IntPtr job = CreateJobObjectW(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            info.Basic.LimitFlags = limits;
            if (!SetInformationJobObject(job, 9, ref info, Marshal.SizeOf(info))) {
                int code = Marshal.GetLastWin32Error(); CloseHandle(job);
                throw new System.ComponentModel.Win32Exception(code);
            }
            return job;
        }

        public static void CloseJob(IntPtr job) { CloseHandle(job); }

        // The ids of the processes in a job that are still running; empty when the job cannot be read.
        public static int[] JobProcessIds(IntPtr job) {
            for (int capacity = 256; capacity <= 65536; capacity *= 4) {
                int size = 8 + IntPtr.Size * capacity;
                IntPtr buffer = Marshal.AllocHGlobal(size);
                try {
                    if (QueryInformationJobObject(job, 3, buffer, size, IntPtr.Zero)) {
                        int count = Marshal.ReadInt32(buffer, 4);
                        int[] ids = new int[count];
                        for (int i = 0; i < count; i++) ids[i] = (int)Marshal.ReadIntPtr(buffer, 8 + i * IntPtr.Size).ToInt64();
                        return ids;
                    }
                    if (Marshal.GetLastWin32Error() != 234) return new int[0];   // ERROR_MORE_DATA
                } finally { Marshal.FreeHGlobal(buffer); }
            }
            return new int[0];
        }

        static void WaitJobEmpty(IntPtr job, int timeoutMs) {
            DateTime end = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (JobProcessIds(job).Length > 0 && DateTime.UtcNow < end) Thread.Sleep(20);
        }

        // Creates the process suspended with the given error mode, puts it in the job, and returns it still
        // suspended. The error mode of the calling process is put back at once.
        static PROCESS_INFORMATION CreateInJob(string exe, string commandLine, string dir, uint flags, ref STARTUPINFO si, IntPtr job, uint errorMode) {
            PROCESS_INFORMATION pi;
            uint previous = errorMode != 0 ? SetErrorMode(errorMode) : 0;
            bool created = CreateProcessW(exe, new StringBuilder(commandLine), IntPtr.Zero, IntPtr.Zero, false, flags | CreateSuspended, IntPtr.Zero, dir, ref si, out pi);
            int lastError = Marshal.GetLastWin32Error();
            if (errorMode != 0) SetErrorMode(previous);
            if (!created) throw new System.ComponentModel.Win32Exception(lastError);
            if (!AssignProcessToJobObject(job, pi.process)) {
                lastError = Marshal.GetLastWin32Error();
                TerminateProcess(pi.process, 1); CloseHandle(pi.thread); CloseHandle(pi.process);
                throw new System.ComponentModel.Win32Exception(lastError);
            }
            return pi;
        }

        // STARTF_USESHOWWINDOW with the given show command: 4 = SW_SHOWNOACTIVATE, 7 = SW_SHOWMINNOACTIVE.
        public static int Start(string exe, string commandLine, string dir, uint flags, short show) {
            STARTUPINFO si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(si); si.flags = 0x1; si.showWindow = show;
            PROCESS_INFORMATION pi;
            if (!CreateProcessW(exe, new StringBuilder(commandLine), IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, dir, ref si, out pi))
                throw new System.ComponentModel.Win32Exception();
            CloseHandle(pi.thread); CloseHandle(pi.process);
            return pi.processId;
        }

        // As Start, with every audio session of the program and its descendants muted until the last of them
        // exits. The tree is tracked by a job without kill-on-close, so the program outlives the caller as before.
        public static LaunchResult StartMuted(string exe, string commandLine, string dir, uint flags, short show) {
            STARTUPINFO si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(si); si.flags = 0x1; si.showWindow = show;
            IntPtr job = CreateJob(BreakawayOk);
            PROCESS_INFORMATION pi;
            try { pi = CreateInJob(exe, commandLine, dir, flags, ref si, job, 0); }
            catch { CloseHandle(job); throw; }
            try {
                AudioMuter muter = new AudioMuter(job, true, true);
                muter.Start();
                ResumeThread(pi.thread);
                LaunchResult result = new LaunchResult();
                result.ProcessId = pi.processId; result.AudioError = muter.Error;
                return result;
            } finally { CloseHandle(pi.thread); CloseHandle(pi.process); }
        }

        // Runs the program on a new desktop that is never switched to, in a job that ends its whole tree with
        // the run: at the timeout, when the program exits and leaves children behind, and when the calling
        // process dies (kill-on-close). Summary is "exit <code> pid <pid>" or "timeout, killed pid <pid>".
        public static RunResult RunOnDesktop(string exe, string commandLine, string dir, string desktop, int timeoutMs, uint errorMode, bool mute) {
            RunResult result = new RunResult();
            IntPtr d = CreateDesktopW(desktop, IntPtr.Zero, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero);
            if (d == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
            try {
                IntPtr job = CreateJob(KillOnJobClose | (errorMode != 0 ? DieOnUnhandledException : 0));
                try {
                    STARTUPINFO si = new STARTUPINFO();
                    si.cb = Marshal.SizeOf(si); si.desktop = "WinSta0\\" + desktop; si.flags = 0x1; si.showWindow = 4;
                    PROCESS_INFORMATION pi = CreateInJob(exe, commandLine, dir, 0, ref si, job, errorMode);
                    AudioMuter muter = null;
                    try {
                        if (mute) { muter = new AudioMuter(job, false, false); muter.Start(); }
                        ResumeThread(pi.thread);
                        bool timedOut = WaitForSingleObject(pi.process, (uint)timeoutMs) != 0;
                        if (timedOut) TerminateJobObject(job, 1);
                        WaitForSingleObject(pi.process, 10000);
                        uint code = 0;
                        if (!timedOut) GetExitCodeProcess(pi.process, out code);
                        TerminateJobObject(job, 1);
                        WaitJobEmpty(job, 10000);
                        result.Summary = timedOut ? "timeout, killed pid " + pi.processId : "exit " + code + " pid " + pi.processId;
                    } finally {
                        if (muter != null) {
                            muter.Stop();
                            result.MutedSessions = muter.MutedSessions; result.AudioError = muter.Error;
                        }
                        CloseHandle(pi.thread); CloseHandle(pi.process);
                    }
                } finally { CloseHandle(job); }
            } finally { CloseDesktop(d); }
            return result;
        }

        // Visible top-level windows of a process, as groups of five numbers: handle, left, top, right, bottom.
        public static long[] Windows(uint pid) {
            SetProcessDpiAwarenessContext((IntPtr)(-4));
            List<long> found = new List<long>();
            EnumWindows(delegate (IntPtr h, IntPtr p) {
                uint owner; GetWindowThreadProcessId(h, out owner);
                if (owner != pid || !IsWindowVisible(h)) return true;
                RECT r; GetWindowRect(h, out r);
                found.Add(h.ToInt64()); found.Add(r.Left); found.Add(r.Top); found.Add(r.Right); found.Add(r.Bottom);
                return true;
            }, IntPtr.Zero);
            return found.ToArray();
        }

        // SWP_NOZORDER | SWP_NOACTIVATE: the window moves and nothing else about it changes.
        public static void Place(long handle, int x, int y, int w, int h) {
            SetWindowPos(new IntPtr(handle), IntPtr.Zero, x, y, w, h, 0x0004 | 0x0010);
        }

        public static uint ForegroundPid() {
            uint pid = 0; IntPtr h = GetForegroundWindow();
            if (h != IntPtr.Zero) GetWindowThreadProcessId(h, out pid);
            return pid;
        }
    }
}
'@
    }
    $script:NoActNativeReady = $true
}

function Set-NoActErrorMode {
    param([uint32]$Mode)
    Initialize-NoActNative
    [void][UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode($Mode)
}

function Start-NoActProcess {
    param([string]$Executable, [string]$CommandLine, [string]$WorkingDirectory, [uint32]$CreationFlags, [int]$Show, [bool]$Mute)
    Initialize-NoActNative
    if (-not $Mute) {
        return [UppercutLabs.NoActivate.V1_1.NativeMethods]::Start($Executable, $CommandLine, $WorkingDirectory, $CreationFlags, [int16]$Show)
    }
    $result = [UppercutLabs.NoActivate.V1_1.NativeMethods]::StartMuted($Executable, $CommandLine, $WorkingDirectory, $CreationFlags, [int16]$Show)
    if ($result.AudioError) { Write-Warning "NoActivate -Mute: $($result.AudioError)" }
    $result.ProcessId
}

function Start-NoActDesktopProcess {
    param([string]$Executable, [string]$CommandLine, [string]$WorkingDirectory, [string]$Desktop, [int]$TimeoutMilliseconds, [uint32]$ErrorMode, [bool]$Mute)
    Initialize-NoActNative
    $result = [UppercutLabs.NoActivate.V1_1.NativeMethods]::RunOnDesktop($Executable, $CommandLine, $WorkingDirectory, $Desktop, $TimeoutMilliseconds, $ErrorMode, $Mute)
    if ($Mute) {
        if ($result.AudioError) { Write-Warning "NoActivate -Mute: $($result.AudioError)" }
        Write-Verbose "Muted $($result.MutedSessions) audio session(s) of the program's process tree."
    }
    $result.Summary
}

function Get-NoActAudioSessionList {
    param([int[]]$ProcessId)
    Initialize-NoActNative
    [UppercutLabs.NoActivate.V1_1.AudioMuter]::Read($ProcessId)
}

function Get-NoActWindowList {
    param([int]$ProcessId)
    Initialize-NoActNative
    $numbers = [UppercutLabs.NoActivate.V1_1.NativeMethods]::Windows([uint32]$ProcessId)
    for ($i = 0; $i -lt $numbers.Count; $i += 5) {
        [pscustomobject]@{
            Handle = [IntPtr][long]$numbers[$i]
            Left   = [int]$numbers[$i + 1]
            Top    = [int]$numbers[$i + 2]
            Right  = [int]$numbers[$i + 3]
            Bottom = [int]$numbers[$i + 4]
        }
    }
}

function Set-NoActWindowPosition {
    param([IntPtr]$Handle, [int]$X, [int]$Y, [int]$Width, [int]$Height)
    Initialize-NoActNative
    [UppercutLabs.NoActivate.V1_1.NativeMethods]::Place([long]$Handle, $X, $Y, $Width, $Height)
}

function Get-NoActForegroundProcessId {
    Initialize-NoActNative
    [int][UppercutLabs.NoActivate.V1_1.NativeMethods]::ForegroundPid()
}

function Push-NoActEnvironment {
    # Sets process environment variables for one launch and returns what to put back with Pop-NoActEnvironment.
    param([System.Collections.IDictionary]$Variables)
    $saved = @{}
    foreach ($name in $Variables.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $Variables[$name], 'Process')
    }
    $saved
}

function Pop-NoActEnvironment {
    param([hashtable]$Saved)
    foreach ($name in $Saved.Keys) { [Environment]::SetEnvironmentVariable($name, $Saved[$name], 'Process') }
}

function Add-NoActMuteVariables {
    # SDL's own silent driver, the first line for SDL programs. A value the caller already set wins.
    param([System.Collections.IDictionary]$Variables)
    if (-not [Environment]::GetEnvironmentVariable('SDL_AUDIO_DRIVER', 'Process')) { $Variables['SDL_AUDIO_DRIVER'] = 'disk' }
    if (-not [Environment]::GetEnvironmentVariable('SDL_AUDIO_DISK_OUTPUT_FILE', 'Process')) { $Variables['SDL_AUDIO_DISK_OUTPUT_FILE'] = 'NUL' }
}

function ConvertTo-NoActCommandLine {
    <#
    .SYNOPSIS
    Builds the command line CreateProcess expects: the program and each argument in double quotes.
    .DESCRIPTION
    Backslashes before a quote, and at the end of an argument, are doubled and embedded quotes are escaped,
    so a program that parses its line the usual way (the C runtime, .NET) reads back exactly the arguments
    that were given. An empty argument stays an empty quoted argument.
    .EXAMPLE
    ConvertTo-NoActCommandLine -Executable 'C:\Apps\a.exe' -ArgumentList @('one', 'two words', 'C:\dir\')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Executable,
        [string[]]$ArgumentList = @()
    )
    $quote = {
        param([string]$Text)
        $escaped = [regex]::Replace($Text, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        '"' + $escaped + '"'
    }
    $parts = @(& $quote $Executable)
    foreach ($argument in @($ArgumentList)) { $parts += (& $quote ([string]$argument)) }
    $parts -join ' '
}

function Start-NoActivate {
    <#
    .SYNOPSIS
    Starts a program so its first window is shown without taking keyboard focus, and returns the Process.
    .DESCRIPTION
    Uses CreateProcess with STARTUPINFO wShowWindow set to SW_SHOWNOACTIVATE (4). Programs that choose their
    own show command are told not to activate by environment variables that SDL 2 and SDL 3 read. Those
    variables are set only for the launch and restored afterwards, so they do not reach later children of the
    caller.

    The show flags are not airtight. Some programs still take the foreground now and then; for those, give the
    window an unfocusable style inside the program itself, or use Invoke-OnPrivateDesktop.

    By default the child inherits SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX and SEM_NOOPENFILEERRORBOX, so a
    missing DLL or a crash fails silently (read the exit code and the logs) instead of leaving a modal error box
    on the owner's screen. -AllowErrorDialogs opts out. The setting stays on the calling process.
    .PARAMETER Executable
    The program to start. Its full path.
    .PARAMETER ArgumentList
    Arguments, one array item each. Each is quoted for you.
    .PARAMETER WorkingDirectory
    Defaults to the folder of the program.
    .PARAMETER NoConsole
    Creates the process with CREATE_NO_WINDOW, so a console program gets no console window at all.
    .PARAMETER Mute
    Starts an SDL program with its "disk" audio driver writing to the null device. A value already set in the
    environment for SDL_AUDIO_DRIVER or SDL_AUDIO_DISK_OUTPUT_FILE wins. As a backstop, a watcher in the calling
    PowerShell process also mutes every Windows audio session of the program and its descendants, on every
    playback device, until the last of them exits. The watcher lives in the calling process, so keep that
    process running for the program's life. Windows remembers the mute for the program's path, so a later run
    of the same program without -Mute starts muted too (see the README).
    .PARAMETER Show
    4 (SW_SHOWNOACTIVATE, the default) or 7 (SW_SHOWMINNOACTIVE, shown minimized).
    .OUTPUTS
    System.Diagnostics.Process. Its handle is opened before it is returned, so ExitCode still reads after the
    process has exited.
    .EXAMPLE
    $p = Start-NoActivate -Executable 'C:\Apps\Example\Example.exe' -ArgumentList @('--windowed', 'my file.dat') -Mute
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][Alias('Exe')][string]$Executable,
        [Alias('ArgList')][string[]]$ArgumentList = @(),
        [Alias('WorkDir')][string]$WorkingDirectory,
        [switch]$NoConsole,
        [switch]$AllowErrorDialogs,
        [switch]$Mute,
        [ValidateSet(4, 7)][int]$Show = 4
    )
    if (-not $AllowErrorDialogs) { Set-NoActErrorMode -Mode 0x8003 }
    $variables = [ordered]@{
        SDL_WINDOW_ACTIVATE_WHEN_SHOWN      = '0'   # SDL 3
        SDL_WINDOW_ACTIVATE_WHEN_RAISED     = '0'   # SDL 3
        SDL_WINDOW_NO_ACTIVATION_WHEN_SHOWN = '1'   # SDL 2
    }
    if ($Mute) { Add-NoActMuteVariables -Variables $variables }
    $saved = Push-NoActEnvironment -Variables $variables
    try {
        if (-not $WorkingDirectory) { $WorkingDirectory = Split-Path -Parent $Executable }
        $commandLine = ConvertTo-NoActCommandLine -Executable $Executable -ArgumentList $ArgumentList
        $flags = if ($NoConsole) { 0x08000000 } else { 0 }
        $processId = Start-NoActProcess -Executable $Executable -CommandLine $commandLine -WorkingDirectory $WorkingDirectory -CreationFlags $flags -Show $Show -Mute ([bool]$Mute)
        $process = [System.Diagnostics.Process]::GetProcessById([int]$processId)
        [void]$process.Handle
        $process
    } finally {
        Pop-NoActEnvironment -Saved $saved
    }
}

function Invoke-OnPrivateDesktop {
    <#
    .SYNOPSIS
    Runs a program on a Windows desktop that is never switched to, and waits for it.
    .DESCRIPTION
    Creates a desktop (CreateDesktop) and starts the program on it (STARTUPINFO lpDesktop), so none of its
    windows or dialogs can reach the owner's desktop, focus or input. Use it where Start-NoActivate is not
    enough. It is not a drop-in for every program: some exit at once, or idle, when they find no usable display.

    The program runs in a job object with kill-on-close, so its whole process tree ends with the run: at
    -TimeoutSeconds, when the program exits and leaves children behind, and when the calling PowerShell process
    dies. The program starts with SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX and SEM_NOOPENFILEERRORBOX, so a
    crash or a missing DLL ends the run with its exit code instead of a dialog nobody can see holding it until
    the timeout. -AllowErrorDialogs opts out. The calling process's own error mode is left as it was.
    .PARAMETER Mute
    Sets the SDL silent-driver variables for the launch, as Start-NoActivate -Mute does, and mutes every Windows
    audio session of the program's process tree on every playback device for the whole run. Windows remembers
    the mute for the program's path, so a later run of the same program without -Mute starts muted too.
    .OUTPUTS
    The string "exit <code> pid <pid>", or "timeout, killed pid <pid>".
    .EXAMPLE
    Invoke-OnPrivateDesktop -Executable 'C:\Apps\Example\Example.exe' -ArgumentList @('--batch') -Desktop 'example-run' -TimeoutSeconds 300 -Mute
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][Alias('Exe')][string]$Executable,
        [Alias('ArgList')][string[]]$ArgumentList = @(),
        [Alias('WorkDir')][string]$WorkingDirectory,
        [ValidatePattern('^[A-Za-z0-9._-]+$')][string]$Desktop = 'noactivate-private',
        [ValidateRange(1, 86400)][Alias('TimeoutSec')][int]$TimeoutSeconds = 600,
        [switch]$Mute,
        [switch]$AllowErrorDialogs
    )
    if (-not $WorkingDirectory) { $WorkingDirectory = Split-Path -Parent $Executable }
    $commandLine = ConvertTo-NoActCommandLine -Executable $Executable -ArgumentList $ArgumentList
    $errorMode = if ($AllowErrorDialogs) { 0 } else { 0x8003 }
    $variables = [ordered]@{}
    if ($Mute) { Add-NoActMuteVariables -Variables $variables }
    $saved = Push-NoActEnvironment -Variables $variables
    try {
        Start-NoActDesktopProcess -Executable $Executable -CommandLine $commandLine -WorkingDirectory $WorkingDirectory -Desktop $Desktop -TimeoutMilliseconds ($TimeoutSeconds * 1000) -ErrorMode $errorMode -Mute ([bool]$Mute)
    } finally {
        Pop-NoActEnvironment -Saved $saved
    }
}

function Get-NoActAudioSession {
    <#
    .SYNOPSIS
    Lists the Windows audio sessions of the given processes on every active playback device, with their mute state.
    .DESCRIPTION
    Read only, for proving that -Mute held. Returns ProcessId, Muted, State (Inactive, Active or Expired) and
    Device (the endpoint id), one object per session. A process that has not opened audio has no session.
    .EXAMPLE
    Get-NoActAudioSession -ProcessId $process.Id
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][int[]]$ProcessId)
    foreach ($session in @(Get-NoActAudioSessionList -ProcessId $ProcessId)) {
        [pscustomobject]@{
            ProcessId = [int]$session.ProcessId
            Muted     = [bool]$session.Muted
            State     = [string]$session.State
            Device    = [string]$session.Device
        }
    }
}

function Set-NoActDisplay {
    <#
    .SYNOPSIS
    Sets the display rectangle that Move-ToDisplay and Wait-Pinned use when none is passed, in physical pixels.
    .DESCRIPTION
    The module holds no screen layout. Set the rectangle once per session, or pass -Display each time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$X,
        [Parameter(Mandatory = $true)][int]$Y,
        [Parameter(Mandatory = $true)][ValidateRange(1, 100000)][int]$Width,
        [Parameter(Mandatory = $true)][ValidateRange(1, 100000)][int]$Height
    )
    $script:NoActDisplay = @{ x = $X; y = $Y; w = $Width; h = $Height }
}

function Get-NoActDisplay {
    <#
    .SYNOPSIS
    Returns the display rectangle from Set-NoActDisplay as a hashtable with x, y, w and h.
    #>
    [CmdletBinding()]
    param()
    if ($null -eq $script:NoActDisplay) {
        throw 'No display is set. Call Set-NoActDisplay -X -Y -Width -Height first, or pass -Display.'
    }
    @{ x = $script:NoActDisplay.x; y = $script:NoActDisplay.y; w = $script:NoActDisplay.w; h = $script:NoActDisplay.h }
}

function Get-NoActWindow {
    <#
    .SYNOPSIS
    Lists the visible top-level windows of a process, with their handle and screen rectangle.
    .DESCRIPTION
    Read only. Returns Handle, Left, Top, Right, Bottom, Width and Height in physical pixels, one object per window.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][int]$ProcessId)
    foreach ($window in @(Get-NoActWindowList -ProcessId $ProcessId)) {
        [pscustomobject]@{
            Handle = $window.Handle
            Left   = $window.Left
            Top    = $window.Top
            Right  = $window.Right
            Bottom = $window.Bottom
            Width  = $window.Right - $window.Left
            Height = $window.Bottom - $window.Top
        }
    }
}

function Move-ToDisplay {
    <#
    .SYNOPSIS
    Moves a process's visible windows that sit outside the display onto it, without activating them.
    .DESCRIPTION
    A window already inside the rectangle is left alone. One outside is moved to 20 pixels inside the
    rectangle's top left corner and cut down to the rectangle's size if it is larger. The move uses
    SWP_NOZORDER and SWP_NOACTIVATE, so it changes neither the stacking order nor the focus.
    .PARAMETER Display
    A hashtable with x, y, w and h. Defaults to the rectangle from Set-NoActDisplay.
    .PARAMETER PassThru
    Returns the number of windows that were moved. Without it the function returns nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][Alias('ProcId')][int]$ProcessId,
        [Parameter(Position = 1)][hashtable]$Display,
        [switch]$PassThru
    )
    if ($null -eq $Display) { $Display = Get-NoActDisplay }
    foreach ($key in 'x', 'y', 'w', 'h') {
        if (-not $Display.ContainsKey($key)) { throw "The display needs x, y, w and h. Missing '$key'." }
    }
    $moved = 0
    foreach ($window in @(Get-NoActWindowList -ProcessId $ProcessId)) {
        $width = [Math]::Min($window.Right - $window.Left, $Display.w)
        $height = [Math]::Min($window.Bottom - $window.Top, $Display.h)
        $inside = $window.Left -ge $Display.x -and $window.Top -ge $Display.y -and
            $window.Right -le ($Display.x + $Display.w) -and $window.Bottom -le ($Display.y + $Display.h)
        if ($inside) { continue }
        Set-NoActWindowPosition -Handle $window.Handle -X ($Display.x + 20) -Y ($Display.y + 20) -Width $width -Height $height
        $moved++
    }
    if ($PassThru) { $moved }
}

function Wait-Pinned {
    <#
    .SYNOPSIS
    Keeps a process's windows on the display until it exits or the time runs out.
    .DESCRIPTION
    Calls Move-ToDisplay every -IntervalMilliseconds. Returns $true when the process has exited and $false
    when -TimeoutSeconds passed first.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]$Process,
        [ValidateRange(0, 86400)][Alias('TimeoutSec')][int]$TimeoutSeconds = 20,
        [ValidateRange(1, 60000)][Alias('IntervalMs')][int]$IntervalMilliseconds = 100,
        [hashtable]$Display
    )
    if ($null -eq $Display) { $Display = Get-NoActDisplay }
    $end = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $end -and -not $Process.HasExited) {
        Move-ToDisplay -ProcessId $Process.Id -Display $Display
        Start-Sleep -Milliseconds $IntervalMilliseconds
    }
    [bool]$Process.HasExited
}

function Get-ForegroundPid {
    <#
    .SYNOPSIS
    The process id of the foreground window (read only), for proving a launch did not take focus.
    .DESCRIPTION
    Read it before and after a launch and compare. Returns 0 when there is no foreground window.
    #>
    [CmdletBinding()]
    param()
    Get-NoActForegroundProcessId
}

Export-ModuleMember -Function Start-NoActivate, Invoke-OnPrivateDesktop, Set-NoActDisplay, Get-NoActDisplay, Move-ToDisplay, Wait-Pinned, Get-NoActWindow, Get-ForegroundPid, Get-NoActAudioSession, ConvertTo-NoActCommandLine
