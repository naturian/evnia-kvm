using System;
using System.IO;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

// Encrypted and authenticated records over TCP, based on a key that only the two computers know.
// Both sides send 16 random bytes. From these and the shared key, HMAC-SHA256 derives four keys for this connection
// (encryption and authentication for each direction). A record is: length (2 bytes), AES-256-CTR data, and the first
// 16 bytes of an HMAC-SHA256 over record number, length and data. Wrong, repeated or reordered records are refused.
public sealed class SecureLink
{
    readonly Stream stream;
    readonly Direction send, receive;

    sealed class Direction
    {
        readonly ICryptoTransform block; readonly HMACSHA256 mac; ulong number;

        public Direction(byte[] key, string name, byte[] nonces)
        {
            var aes = new AesCryptoServiceProvider(); aes.Mode = CipherMode.ECB; aes.Padding = PaddingMode.None; aes.KeySize = 256;
            aes.Key = Derive(key, name + " encrypt", nonces);
            block = aes.CreateEncryptor();
            mac = new HMACSHA256(Derive(key, name + " authenticate", nonces));
        }

        static byte[] Derive(byte[] key, string label, byte[] nonces)
        {
            byte[] text = Encoding.ASCII.GetBytes(label), all = new byte[text.Length + nonces.Length];
            text.CopyTo(all, 0); nonces.CopyTo(all, text.Length);
            using (var h = new HMACSHA256(key)) return h.ComputeHash(all);
        }

        // Counter block: record number and block number, both big endian. Never repeats within a connection.
        public void Crypt(byte[] data)
        {
            var counter = new byte[16]; var pad = new byte[16];
            Put(counter, 0, number);
            for (int i = 0; i < data.Length; i++)
            {
                if (i % 16 == 0) { Put(counter, 8, (ulong)(i / 16)); block.TransformBlock(counter, 0, 16, pad, 0); }
                data[i] ^= pad[i % 16];
            }
        }

        public byte[] Tag(byte[] data)
        {
            var all = new byte[10 + data.Length];
            Put(all, 0, number); all[8] = (byte)(data.Length >> 8); all[9] = (byte)data.Length;
            data.CopyTo(all, 10);
            return mac.ComputeHash(all);
        }

        public void Next() { number++; }
        static void Put(byte[] target, int at, ulong value) { for (int i = 7; i >= 0; i--) { target[at + i] = (byte)value; value >>= 8; } }
    }

    public SecureLink(Stream stream, byte[] key, bool client)
    {
        this.stream = stream;
        var mine = new byte[16];
        using (var random = new RNGCryptoServiceProvider()) random.GetBytes(mine);
        stream.Write(mine, 0, 16);
        byte[] other = ReadExactly(16), nonces = new byte[32];
        (client ? mine : other).CopyTo(nonces, 0); (client ? other : mine).CopyTo(nonces, 16);
        var toServer = new Direction(key, "client to server", nonces); var toClient = new Direction(key, "server to client", nonces);
        send = client ? toServer : toClient; receive = client ? toClient : toServer;
    }

    public void Send(byte[] plain)
    {
        var data = (byte[])plain.Clone();
        send.Crypt(data);
        byte[] tag = send.Tag(data), record = new byte[2 + data.Length + 16];
        send.Next();
        record[0] = (byte)(data.Length >> 8); record[1] = (byte)data.Length;
        data.CopyTo(record, 2); Array.Copy(tag, 0, record, 2 + data.Length, 16);
        stream.Write(record, 0, record.Length);
    }

    public byte[] Receive()
    {
        byte[] head = ReadExactly(2); int length = head[0] << 8 | head[1];
        if (length == 0 || length > 4096) throw new IOException("Bad record length");
        byte[] data = ReadExactly(length), tag = ReadExactly(16), expected = receive.Tag(data);
        int different = 0;
        for (int i = 0; i < 16; i++) different |= tag[i] ^ expected[i];
        if (different != 0) throw new IOException("Record refused. Do both computers have the same key?");
        receive.Crypt(data);
        receive.Next();
        return data;
    }

    byte[] ReadExactly(int count)
    {
        var buffer = new byte[count];
        for (int have = 0; have < count; )
        {
            int n = stream.Read(buffer, have, count - have);
            if (n == 0) throw new IOException("Connection closed");
            have += n;
        }
        return buffer;
    }

    // The key file contains 64 hexadecimal digits.
    public static byte[] LoadKey(string path)
    {
        string text = File.ReadAllText(path).Trim();
        if (text.Length != 64) throw new IOException("The key must have 64 hexadecimal digits: " + path);
        var key = new byte[32];
        for (int i = 0; i < 32; i++) key[i] = Convert.ToByte(text.Substring(2 * i, 2), 16);
        return key;
    }

    public static string NewKey()
    {
        var key = new byte[32];
        using (var random = new RNGCryptoServiceProvider()) random.GetBytes(key);
        return BitConverter.ToString(key).Replace("-", "").ToLowerInvariant();
    }
}
