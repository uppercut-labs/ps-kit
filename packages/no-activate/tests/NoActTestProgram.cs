// A small console program for NoActivate's integration tests, built with the .NET Framework compiler that ships
// with Windows. Every mode writes what it saw to a file in the report folder given as its second argument.
//
//   tone <dir> [child]  Opens a WASAPI stream on the default playback device and waits until its own session
//                       reports muted, without starting the stream. Only then does it play a quiet tone for
//                       three seconds, checking the mute every 10 ms and stopping at once if it ever reads
//                       unmuted. It never plays into an unmuted session: if no mute arrives within 10 seconds
//                       it exits 3 without playing. With "child" it first starts a second copy in tone mode.
//   probe <dir>         Opens a stream without starting it and reports whether its session starts muted.
//   hang <dir>          Starts a child copy in sleep mode, reports both ids and sleeps for ever.
//   orphan <dir>        Starts a child copy in sleep mode, reports both ids and exits 0 at once.
//   sleep               Sleeps for ever.
//   fault <dir>         Reports its error mode, then crashes with an unhandled exception. If the mode does not
//                       hold all of SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX and SEM_NOOPENFILEERRORBOX it
//                       exits 5 instead, so a test run can never raise a crash dialog.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator {
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}
[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice {
    [PreserveSig] int Activate(ref Guid iid, int context, IntPtr parameters, [MarshalAs(UnmanagedType.IUnknown)] out object instance);
}
[ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioClient {
    [PreserveSig] int Initialize(int shareMode, uint flags, long bufferDuration, long periodicity, IntPtr format, IntPtr session);
    [PreserveSig] int GetBufferSize(out uint frames);
    [PreserveSig] int GetStreamLatency(out long latency);
    [PreserveSig] int GetCurrentPadding(out uint frames);
    [PreserveSig] int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
    [PreserveSig] int GetMixFormat(out IntPtr format);
    [PreserveSig] int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
    [PreserveSig] int Start();
    [PreserveSig] int Stop();
    [PreserveSig] int Reset();
    [PreserveSig] int SetEventHandle(IntPtr handle);
    [PreserveSig] int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
}
[ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioRenderClient {
    [PreserveSig] int GetBuffer(uint frames, out IntPtr data);
    [PreserveSig] int ReleaseBuffer(uint frames, uint flags);
}
[ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ISimpleAudioVolume {
    [PreserveSig] int SetMasterVolume(float level, ref Guid context);
    [PreserveSig] int GetMasterVolume(out float level);
    [PreserveSig] int SetMute(int mute, ref Guid context);
    [PreserveSig] int GetMute(out int mute);
}

static class Program {
    [DllImport("kernel32.dll")] static extern uint GetErrorMode();

    static string dir;
    static int pid = Process.GetCurrentProcess().Id;

    static void Report(string name, string text) { File.WriteAllText(Path.Combine(dir, name), text); }

    static Process StartCopy(string arguments) {
        ProcessStartInfo info = new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName, arguments);
        info.UseShellExecute = false; info.CreateNoWindow = true;
        return Process.Start(info);
    }

    static int Main(string[] args) {
        string mode = args[0];
        if (mode == "sleep") { Thread.Sleep(Timeout.Infinite); return 0; }
        dir = args[1];
        if (mode == "hang" || mode == "orphan") {
            Process child = StartCopy("sleep");
            Report(mode + ".txt", pid + " " + child.Id);
            if (mode == "orphan") return 0;
            Thread.Sleep(Timeout.Infinite);
        }
        if (mode == "fault") {
            uint errorMode = GetErrorMode();
            Report("fault.txt", errorMode.ToString());
            if ((errorMode & 0x8003) != 0x8003) return 5;
            object nothing = null;
            return nothing.GetHashCode();
        }
        if (mode == "probe") return Probe();
        if (mode == "tone") return Tone(args.Length > 2 && args[2] == "child");
        return 2;
    }

    static IAudioClient OpenStream(out IntPtr format) {
        IMMDeviceEnumerator devices = (IMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")));
        IMMDevice device;
        Check(devices.GetDefaultAudioEndpoint(0, 0, out device), "default playback device");
        Guid iid = new Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"); object instance;
        Check(device.Activate(ref iid, 23, IntPtr.Zero, out instance), "activate");
        IAudioClient client = (IAudioClient)instance;
        Check(client.GetMixFormat(out format), "mix format");
        Check(client.Initialize(0, 0, 2000000, 0, format, IntPtr.Zero), "initialize");   // shared, 200 ms buffer
        return client;
    }

    static ISimpleAudioVolume SessionVolume(IAudioClient client) {
        Guid iid = new Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"); object service;
        Check(client.GetService(ref iid, out service), "session volume");
        return (ISimpleAudioVolume)service;
    }

    static void Check(int hr, string what) { if (hr < 0) throw new Exception(what + " failed: 0x" + hr.ToString("X8")); }

    static bool IsMuted(ISimpleAudioVolume volume) { int mute; volume.GetMute(out mute); return mute != 0; }

    static int Probe() {
        IntPtr format;
        IAudioClient client = OpenStream(out format);
        Report("probe-" + pid + ".txt", IsMuted(SessionVolume(client)) ? "muted" : "unmuted");
        return 0;
    }

    static int Tone(bool withChild) {
        Process child = withChild ? StartCopy("tone \"" + dir + "\"") : null;
        IntPtr format;
        IAudioClient client = OpenStream(out format);
        ISimpleAudioVolume volume = SessionVolume(client);
        Stopwatch clock = Stopwatch.StartNew();
        while (!IsMuted(volume)) {
            if (clock.ElapsedMilliseconds > 10000) { Report("tone-" + pid + ".txt", "never-muted"); return 3; }
            Thread.Sleep(2);
        }
        long mutedAfter = clock.ElapsedMilliseconds;

        short channels = Marshal.ReadInt16(format, 2);
        int rate = Marshal.ReadInt32(format, 4);
        short bits = Marshal.ReadInt16(format, 14);
        short tag = Marshal.ReadInt16(format, 0);
        bool isFloat = tag == 3 || (tag == unchecked((short)0xFFFE) && bits == 32 && Marshal.ReadInt32(format, 24) == 3);
        uint bufferFrames; client.GetBufferSize(out bufferFrames);
        Guid renderIid = new Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"); object renderObject;
        Check(client.GetService(ref renderIid, out renderObject), "render client");
        IAudioRenderClient render = (IAudioRenderClient)renderObject;
        double phase = 0, step = 2 * Math.PI * 440 / rate;

        int checks = 0, unmuted = 0;
        Fill(client, render, bufferFrames, channels, isFloat, bits, ref phase, step);
        Check(client.Start(), "start");
        Report("playing-" + pid + ".txt", "playing");
        clock.Restart();
        while (clock.ElapsedMilliseconds < 3000) {
            Thread.Sleep(10);
            checks++;
            if (!IsMuted(volume)) { client.Stop(); unmuted++; break; }
            Fill(client, render, bufferFrames, channels, isFloat, bits, ref phase, step);
        }
        client.Stop();
        Report("tone-" + pid + ".txt", "mutedAfterMs=" + mutedAfter + " checks=" + checks + " unmuted=" + unmuted);
        if (child != null) child.WaitForExit(20000);
        return unmuted == 0 ? 0 : 4;
    }

    // Tops the buffer up with a quiet 440 Hz tone (about -34 dBFS), or with silence for an unusual format.
    static void Fill(IAudioClient client, IAudioRenderClient render, uint bufferFrames, short channels, bool isFloat, short bits, ref double phase, double step) {
        uint padding; client.GetCurrentPadding(out padding);
        uint frames = bufferFrames - padding;
        if (frames == 0) return;
        IntPtr data; Check(render.GetBuffer(frames, out data), "get buffer");
        if (isFloat || bits == 16) {
            int count = (int)frames * channels;
            float[] samples = new float[count];
            for (int f = 0; f < frames; f++) {
                float value = (float)(0.02 * Math.Sin(phase)); phase += step;
                for (int c = 0; c < channels; c++) samples[f * channels + c] = value;
            }
            if (isFloat) Marshal.Copy(samples, 0, data, count);
            else {
                short[] pcm = new short[count];
                for (int i = 0; i < count; i++) pcm[i] = (short)(samples[i] * 32767);
                Marshal.Copy(pcm, 0, data, count);
            }
            render.ReleaseBuffer(frames, 0);
        } else {
            render.ReleaseBuffer(frames, 2);   // AUDCLNT_BUFFERFLAGS_SILENT
        }
    }
}
