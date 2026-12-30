using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// DDC/CI access to the Philips Evnia 49M2C8900 (EDID id PHLC310) through NVAPI I2C.
// Works even when the monitor is connected but not part of the Windows desktop.
public sealed class EvniaDdc
{
    [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr Query(uint id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DInit();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DGpus([Out] IntPtr[] gpus, out int count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DIds(IntPtr gpu, IntPtr ids, ref int count, uint flags);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DEdid(IntPtr gpu, uint display, IntPtr edid);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DI2c(IntPtr gpu, ref I2cInfo info);

    [StructLayout(LayoutKind.Sequential)]
    struct I2cInfo
    {
        public uint Version, DisplayMask;
        public byte IsDdcPort, DevAddress;
        public IntPtr RegAddress; public uint RegSize;
        public IntPtr Data; public uint DataSize;
        public uint Speed, SpeedKhz;
        public byte PortId; public uint IsPortIdSet;
    }

    static T Fn<T>(uint id) where T : class
    {
        IntPtr p = Query(id);
        if (p == IntPtr.Zero) throw new InvalidOperationException("NVAPI function missing: " + id.ToString("X8"));
        return (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
    }
    static void Check(int rc, string what) { if (rc != 0) throw new InvalidOperationException(what + " failed, NVAPI rc=" + rc); }

    readonly IntPtr gpu; readonly uint display;
    readonly DI2c write = Fn<DI2c>(0xE812EB07), read = Fn<DI2c>(0x2FDE12C5);
    EvniaDdc(IntPtr g, uint d) { gpu = g; display = d; }

    public static EvniaDdc Open()
    {
        Check(Fn<DInit>(0x0150E828)(), "Initialize");
        var gpus = new IntPtr[64]; int n;
        Check(Fn<DGpus>(0xE5AC921F)(gpus, out n), "EnumPhysicalGPUs");
        var otherPhilips = new List<EvniaDdc>();
        var getIds = Fn<DIds>(0x0078DBA2); var getEdid = Fn<DEdid>(0x37D32E69);
        for (int g = 0; g < n; g++)
        {
            int c = 0;
            Check(getIds(gpus[g], IntPtr.Zero, ref c, 0), "GetConnectedDisplayIds");
            if (c == 0) continue;
            IntPtr ids = Marshal.AllocHGlobal(16 * c), e = Marshal.AllocHGlobal(272);
            try
            {
                for (int i = 0; i < 16 * c; i += 4) Marshal.WriteInt32(ids, i, 0);
                for (int i = 0; i < c; i++) Marshal.WriteInt32(ids, 16 * i, 16 | 3 << 16);
                Check(getIds(gpus[g], ids, ref c, 0), "GetConnectedDisplayIds");
                for (int i = 0; i < c; i++)
                {
                    uint id = (uint)Marshal.ReadInt32(ids, 16 * i + 8);
                    for (int k = 0; k < 272; k += 4) Marshal.WriteInt32(e, k, 0);
                    Marshal.WriteInt32(e, 0, 272 | 3 << 16);
                    if (getEdid(gpus[g], id, e) != 0) continue;
                    if (Marshal.ReadByte(e, 12) != 0x41 || Marshal.ReadByte(e, 13) != 0x0C) continue; // not Philips
                    var m = new EvniaDdc(gpus[g], id);
                    if (Marshal.ReadByte(e, 14) == 0x10 && Marshal.ReadByte(e, 15) == 0xC3) return m;
                    otherPhilips.Add(m);
                }
            }
            finally { Marshal.FreeHGlobal(ids); Marshal.FreeHGlobal(e); }
        }
        // The monitor may present another EDID product code in PBP, so ask it for its model.
        foreach (var m in otherPhilips) if (m.IsSupportedModel()) return m;
        throw new InvalidOperationException("Evnia 49M2C8900 not found on the NVIDIA GPU");
    }

    // Reads the start of the capability string, which contains the model.
    public bool IsSupportedModel()
    {
        string text = "";
        while (text.Length < 200)
        {
            string part = null;
            for (int attempt = 0; attempt < 4 && part == null; attempt++)
            {
                if (Transfer(write, 0x6E, true, Frame(0xF3, 0, (byte)text.Length)) != 0) return false;
                Thread.Sleep(80);
                var r = new byte[38];
                if (Transfer(read, 0x6F, false, r) == 0) part = CapabilityPart(r, text.Length);
                Thread.Sleep(80);
            }
            if (string.IsNullOrEmpty(part)) return false;
            text += part;
            int start = text.IndexOf("model("), end = start < 0 ? -1 : text.IndexOf(')', start);
            if (end > 0) return text.Substring(start, end - start) == "model(49M2C8900";
        }
        return false;
    }

    static string CapabilityPart(byte[] r, int offset)
    {
        int length = r[1] & 0x7F;
        if (r[0] != 0x6E || (r[1] & 0x80) == 0 || length < 3 || length + 3 > r.Length) return null;
        if (r[2] != 0xE3 || (r[3] << 8 | r[4]) != offset) return null;
        byte ck = 0x50;
        for (int i = 0; i < length + 3; i++) ck ^= r[i];
        return ck == 0 ? Encoding.ASCII.GetString(r, 5, length - 3) : null;
    }

    int Transfer(DI2c fn, byte address, bool withRegister, byte[] data)
    {
        IntPtr reg = Marshal.AllocHGlobal(1), buf = Marshal.AllocHGlobal(data.Length);
        try
        {
            Marshal.WriteByte(reg, 0x51); Marshal.Copy(data, 0, buf, data.Length);
            var i = new I2cInfo();
            i.Version = (uint)(Marshal.SizeOf(typeof(I2cInfo)) | 3 << 16);
            i.DisplayMask = display; i.IsDdcPort = 1; i.DevAddress = address;
            if (withRegister) { i.RegAddress = reg; i.RegSize = 1; }
            i.Data = buf; i.DataSize = (uint)data.Length; i.Speed = 0xFFFF;
            int rc = fn(gpu, ref i);
            Marshal.Copy(buf, data, 0, data.Length);
            return rc;
        }
        finally { Marshal.FreeHGlobal(reg); Marshal.FreeHGlobal(buf); }
    }

    public static byte[] Frame(params byte[] payload)
    {
        var f = new byte[payload.Length + 2];
        f[0] = (byte)(0x80 | payload.Length);
        payload.CopyTo(f, 1);
        byte ck = 0x6E ^ 0x51;
        for (int i = 0; i < f.Length - 1; i++) ck ^= f[i];
        f[f.Length - 1] = ck;
        return f;
    }

    void Send(byte[] frame) { Check(Transfer(write, 0x6E, true, frame), "I2CWrite"); }

    // Returns the raw 11-byte reply after validating header, result code, echoed opcode and checksum.
    public byte[] Get(params byte[] code)
    {
        var p = new byte[code.Length + 1]; p[0] = 1; code.CopyTo(p, 1);
        string last = "";
        for (int attempt = 0; attempt < 3; attempt++)
        {
            Send(Frame(p)); Thread.Sleep(80);
            var r = new byte[11];
            Check(Transfer(read, 0x6F, false, r), "I2CRead");
            byte ck = 0x50; foreach (byte b in r) ck ^= b;
            last = BitConverter.ToString(r);
            if (r[0] == 0x6E && r[1] == 0x88 && r[2] == 2 && r[3] == 0 && r[4] == code[0] && ck == 0) return r;
            Thread.Sleep(80);
        }
        throw new InvalidOperationException("Bad DDC reply: " + last);
    }

    // The current value as 16 bits. Input and PBP mode use both bytes.
    public int Value(params byte[] code) { var r = Get(code); return r[8] << 8 | r[9]; }

    public void Set(int value, params byte[] code)
    {
        var p = new byte[code.Length + 3]; p[0] = 3; code.CopyTo(p, 1);
        p[p.Length - 2] = (byte)(value >> 8); p[p.Length - 1] = (byte)value;
        Send(Frame(p));
    }
}
