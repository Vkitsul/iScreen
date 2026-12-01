using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace IScreen.Host.Net;

/// <summary>
/// LAN discovery, so the Mac finds the PC even after the router hands the PC a new address (DHCP: on
/// 18/11 it went from .57 to .59 and the Mac kept knocking on the old one). The client broadcasts a
/// probe to the UDP video port, already open in the firewall; the host answers from that socket.
///   probe:  u8 0x82 · "iScreen" (7 ASCII bytes)
///   answer: u8 0x83 · "iScreen" · u16 protocol version · u16 control port · u8 n · n bytes PC name (UTF-8)
/// The answer's source address is the PC's address. Keep in sync with Discovery.swift.
/// </summary>
public static class Discovery
{
    static ReadOnlySpan<byte> Magic => "iScreen"u8;
    const int MaxName = 63;

    public static byte[] Probe() => [Protocol.UdpDiscover, .. Magic];

    public static bool IsProbe(ReadOnlySpan<byte> packet) =>
        packet.Length >= 1 + Magic.Length && packet[0] == Protocol.UdpDiscover && packet.Slice(1, Magic.Length).SequenceEqual(Magic);

    public static byte[] Answer(string name)
    {
        // Cut on a character boundary so the client never sees half a UTF-8 sequence.
        while (Encoding.UTF8.GetByteCount(name) > MaxName) name = name[..^1];
        byte[] utf8 = Encoding.UTF8.GetBytes(name);
        var a = new byte[1 + Magic.Length + 5 + utf8.Length];
        a[0] = Protocol.UdpDiscoverAnswer;
        Magic.CopyTo(a.AsSpan(1));
        int p = 1 + Magic.Length;
        BinaryPrimitives.WriteUInt16LittleEndian(a.AsSpan(p), Protocol.Version);
        BinaryPrimitives.WriteUInt16LittleEndian(a.AsSpan(p + 2), Protocol.ControlPort);
        a[p + 4] = (byte)utf8.Length;
        utf8.CopyTo(a, p + 5);
        return a;
    }

    public sealed record Found(IPAddress Address, string Name, ushort Version, ushort ControlPort)
    {
        public override string ToString() => $"{Name} at {Address} (protocol v{Version}, control port {ControlPort})";
    }

    public static Found? ParseAnswer(ReadOnlySpan<byte> a, IPAddress from)
    {
        int p = 1 + Magic.Length;
        if (a.Length < p + 5 || a[0] != Protocol.UdpDiscoverAnswer || !a.Slice(1, Magic.Length).SequenceEqual(Magic)) return null;
        int n = a[p + 4];
        if (a.Length < p + 5 + n) return null;
        return new Found(from, Encoding.UTF8.GetString(a.Slice(p + 5, n)),
            BinaryPrimitives.ReadUInt16LittleEndian(a[p..]), BinaryPrimitives.ReadUInt16LittleEndian(a[(p + 2)..]));
    }

    /// <summary>
    /// Asks who runs iScreen: every IPv4 network's broadcast address, or just <paramref name="target"/>.
    /// Probes go out three times (UDP may drop one); stops shortly after the first answer.
    /// </summary>
    public static List<Found> Find(TimeSpan timeout, IPAddress? target = null, int port = Protocol.VideoPort)
    {
        var found = new List<Found>();
        using var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        s.EnableBroadcast = true;
        s.IOControl(unchecked((int)0x9800000C), [0, 0, 0, 0], null); // ignore ICMP "port unreachable"
        s.Bind(new IPEndPoint(target is not null && IPAddress.IsLoopback(target) ? IPAddress.Loopback : IPAddress.Any, 0));
        s.ReceiveTimeout = 50;

        var targets = target is not null ? [target] : BroadcastAddresses().Append(IPAddress.Broadcast).Distinct().ToList();
        byte[] probe = Probe();
        double[] sendAt = [0, 0.3, 0.7];
        int sent = 0;
        var buffer = new byte[512];
        var clock = Stopwatch.StartNew();
        double deadline = timeout.TotalSeconds;
        while (clock.Elapsed.TotalSeconds < deadline)
        {
            if (sent < sendAt.Length && clock.Elapsed.TotalSeconds >= sendAt[sent])
            {
                foreach (var t in targets)
                {
                    try { s.SendTo(probe, new IPEndPoint(t, port)); }
                    catch (SocketException) { } // e.g. a network with no route right now
                }
                sent++;
            }
            EndPoint from = new IPEndPoint(IPAddress.Any, 0);
            int n;
            try { n = s.ReceiveFrom(buffer, ref from); }
            catch (SocketException) { continue; } // timeout
            if (ParseAnswer(buffer.AsSpan(0, n), ((IPEndPoint)from).Address) is { } pc &&
                !found.Exists(f => f.Address.Equals(pc.Address)))
            {
                found.Add(pc);
                deadline = Math.Min(deadline, clock.Elapsed.TotalSeconds + 0.15); // let other PCs answer too
            }
        }
        return found;
    }

    /// <summary>Directed broadcast (e.g. 192.168.1.255) of every IPv4 network that is up.</summary>
    static IEnumerable<IPAddress> BroadcastAddresses()
    {
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            foreach (var u in nic.GetIPProperties().UnicastAddresses)
            {
                if (u.Address.AddressFamily != AddressFamily.InterNetwork || u.PrefixLength is <= 0 or >= 31) continue;
                uint ip = BinaryPrimitives.ReadUInt32BigEndian(u.Address.GetAddressBytes());
                uint mask = uint.MaxValue << (32 - u.PrefixLength);
                var b = new byte[4];
                BinaryPrimitives.WriteUInt32BigEndian(b, ip | ~mask);
                yield return new IPAddress(b);
            }
        }
    }
}
