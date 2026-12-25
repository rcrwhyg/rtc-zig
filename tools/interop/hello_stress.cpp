// Robustness checks for the Zig HelloRTC server, driven by raw TCP.
//
// The live test (`hello_live`) covers the happy path. This one covers what the
// byte-level vectors cannot:
//
//   A. a frame delivered one byte at a time (half a length prefix, etc.)
//   B. two frames coalesced into one `send`
//   C. unknown command: no reply, connection stays usable
//   D. length prefix above the 64 KiB limit: connection is closed, server lives
//   E. truncated frame followed by an abrupt close: server cleans up
//   F. eight concurrent clients: CNAME fan-out, GETINFO, GMSG
//
// Frames are still built with the upstream `DGrowBuffer` call sequences.
//
// Usage:
//   hello_stress <host> <port>
//
// Exit code is the number of failed checks.

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include <ws2tcpip.h>

#include "Base/DBuffer.h"
#include "Protocol/DHelloProtocol.h"

static int g_failures = 0;

static void check(bool ok, const char* what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok) {
        g_failures++;
    }
}

static void setTimeouts(DSocket sock, int milliseconds)
{
    DWORD value = (DWORD)milliseconds;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, (const char*)&value, sizeof(value));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, (const char*)&value, sizeof(value));
}

static bool sendRaw(DSocket sock, const DByte* data, DUInt32 size)
{
    DUInt32 sent = 0;
    while (sent < size) {
        int ret = send(sock, (const char*)data + sent, (int)(size - sent), 0);
        if (ret <= 0) {
            return false;
        }
        sent += (DUInt32)ret;
    }
    return true;
}

static bool sendFrame(DSocket sock, DBuffer& frame)
{
    return sendRaw(sock, frame.GetBuf(), frame.GetSize());
}

static bool recvExact(DSocket sock, DByte* dst, DUInt32 size)
{
    DUInt32 got = 0;
    while (got < size) {
        int ret = recv(sock, (char*)dst + got, (int)(size - got), 0);
        if (ret <= 0) {
            return false;
        }
        got += (DUInt32)ret;
    }
    return true;
}

static bool recvFrame(DSocket sock, DBuffer& frame)
{
    DByte lenBytes[4];
    if (!recvExact(sock, lenBytes, 4)) {
        return false;
    }
    DBuffer lenBuf(lenBytes, 4);
    DReadBuffer lenReader(lenBuf);
    DUInt32 size = lenReader.ReadUInt32(true);
    if (size > 1u << 20) {
        return false;
    }
    std::vector<DByte> payload(size > 0 ? size : 1);
    if (size > 0 && !recvExact(sock, payload.data(), size)) {
        return false;
    }
    frame = DBuffer(payload.data(), size);
    return true;
}

// --- Builders: same calls as DHelloClient.h --------------------------------

static DBuffer makeHeartbeat()
{
    DGrowBuffer gb;
    gb.AddUInt32(1, true);
    gb.AddUInt8(HELLO_CS_CMD_HEARTBEAT);
    return gb.Finish();
}

static DBuffer makeGetInfo()
{
    DGrowBuffer gb;
    gb.AddUInt32(1, true);
    gb.AddUInt8(HELLO_CS_CMD_GETINFO);
    return gb.Finish();
}

static DBuffer makeSetName(const std::string& value)
{
    DGrowBuffer gb;
    gb.AddUInt32(1 + 2 + (DUInt32)value.size(), true);
    gb.AddUInt8(HELLO_CS_CMD_SETNAME);
    gb.AddUInt16((DUInt16)value.size(), true);
    DBuffer name((DByte*)value.data(), (DUInt32)value.size());
    gb.AddFixBuffer(name);
    return gb.Finish();
}

static DBuffer makeBroadcast(const std::string& value)
{
    std::string text = value;
    DGrowBuffer gb;
    gb.AddUInt32(1 + 4 + (DUInt32)text.size(), true);
    gb.AddUInt8(HELLO_CS_CMD_BROADCAST);
    gb.AddStringA(text);
    return gb.Finish();
}

// --- Shared helpers ---------------------------------------------------------

static DSocket connectTo(const char* host, DUInt16 port)
{
    DSocket sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (sock == INVALID_SOCKET) {
        return INVALID_SOCKET;
    }
    sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        closesocket(sock);
        return INVALID_SOCKET;
    }
    if (connect(sock, (sockaddr*)&addr, sizeof(addr)) == SOCKET_ERROR) {
        closesocket(sock);
        return INVALID_SOCKET;
    }
    setTimeouts(sock, 3000);
    return sock;
}

static bool readReply(DSocket sock, DUInt8 expectedCmd, bool allowPayload = false)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        return false;
    }
    DReadBuffer rb(frame);
    DUInt8 cmd = rb.ReadUInt8();
    DUInt8 result = rb.ReadUInt8();
    return cmd == expectedCmd && result == HELLO_RESULT_SUCCESS
           && (allowPayload || rb.GetRemainLength() == 0);
}

static bool readCName(DSocket sock, DUInt32* idOut, std::string* nameOut)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        return false;
    }
    DReadBuffer rb(frame);
    if (rb.GetRemainLength() < 1 || rb.ReadUInt8() != HELLO_SC_CMD_CNAME) {
        return false;
    }
    if (rb.GetRemainLength() < 6) {
        return false;
    }
    DUInt32 id = rb.ReadUInt32(true);
    DUInt16 nameLen = rb.ReadUInt16(true);
    if (rb.GetRemainLength() < nameLen) {
        return false;
    }
    DBuffer nameBuf = rb.ReadFixBuffer((int)nameLen);
    if (idOut) {
        *idOut = id;
    }
    if (nameOut) {
        *nameOut = std::string((const char*)nameBuf.GetBuf(), nameBuf.GetSize());
    }
    return rb.GetRemainLength() == 0;
}

// A. One byte at a time.
static void testFragmented(const char* host, DUInt16 port)
{
    printf("-- A: fragmented frame --\n");
    DSocket sock = connectTo(host, port);
    check(sock != INVALID_SOCKET, "A connects");
    if (sock == INVALID_SOCKET) {
        return;
    }

    DBuffer frame = makeSetName("frag");
    DUInt32 size = frame.GetSize();
    bool sent = true;
    for (DUInt32 i = 0; i < size; i++) {
        if (!sendRaw(sock, frame.GetBuf() + i, 1)) {
            sent = false;
            break;
        }
        Sleep(1);
    }
    check(sent, "A sends SETNAME one byte at a time");
    check(readReply(sock, HELLO_CS_CMD_SETNAME), "A gets SETNAME reply");
    std::string name;
    check(readCName(sock, NULL, &name) && name == "frag", "A gets its CNAME");

    closesocket(sock);
}

// B. Two frames in one write.
static void testCoalesced(const char* host, DUInt16 port)
{
    printf("-- B: coalesced frames --\n");
    DSocket sock = connectTo(host, port);
    check(sock != INVALID_SOCKET, "B connects");
    if (sock == INVALID_SOCKET) {
        return;
    }

    DBuffer setName = makeSetName("coalesce");
    check(sendFrame(sock, setName), "B sends SETNAME");
    check(readReply(sock, HELLO_CS_CMD_SETNAME), "B gets SETNAME reply");
    check(readCName(sock, NULL, NULL), "B gets its CNAME");

    DBuffer first = makeGetInfo();
    DBuffer second = makeHeartbeat();
    std::vector<DByte> joined;
    joined.insert(joined.end(), first.GetBuf(), first.GetBuf() + first.GetSize());
    joined.insert(joined.end(), second.GetBuf(), second.GetBuf() + second.GetSize());
    check(sendRaw(sock, joined.data(), (DUInt32)joined.size()), "B sends GETINFO+HEARTBEAT in one write");

    check(readReply(sock, HELLO_CS_CMD_GETINFO, true), "B gets GETINFO reply");
    check(readReply(sock, HELLO_CS_CMD_HEARTBEAT), "B gets HEARTBEAT reply");

    closesocket(sock);
}

// C. Unknown command must be ignored, not answered.
static void testUnknownCommand(const char* host, DUInt16 port)
{
    printf("-- C: unknown command --\n");
    DSocket sock = connectTo(host, port);
    check(sock != INVALID_SOCKET, "C connects");
    if (sock == INVALID_SOCKET) {
        return;
    }

    const DByte unknown[5] = { 0, 0, 0, 1, 99 };
    check(sendRaw(sock, unknown, 5), "C sends command 99");

    DBuffer heartbeat = makeHeartbeat();
    check(sendFrame(sock, heartbeat), "C sends HEARTBEAT");
    check(readReply(sock, HELLO_CS_CMD_HEARTBEAT), "C gets HEARTBEAT reply, so the connection survived");

    // Nothing else may arrive. Shorten the timeout for this probe.
    setTimeouts(sock, 300);
    DBuffer extra;
    check(!recvFrame(sock, extra), "C receives no reply for the unknown command");

    closesocket(sock);
}

// D. Length prefix over the server limit.
static void testOversized(const char* host, DUInt16 port)
{
    printf("-- D: oversized frame --\n");
    DSocket sock = connectTo(host, port);
    check(sock != INVALID_SOCKET, "D connects");
    if (sock == INVALID_SOCKET) {
        return;
    }

    // 100000 > hello.max_frame_bytes (64 KiB). Only one payload byte is sent;
    // the server must reject on the header and close.
    const DByte oversized[5] = { 0, 1, 0x86, 0xA0, 'x' };
    check(sendRaw(sock, oversized, 5), "D sends an oversized length prefix");

    DByte byte = 0;
    int ret = recv(sock, (char*)&byte, 1, 0);
    check(ret <= 0, "D server closes the connection");
    closesocket(sock);

    DSocket probe = connectTo(host, port);
    check(probe != INVALID_SOCKET, "D server still accepts connections");
    if (probe != INVALID_SOCKET) {
        DBuffer heartbeat = makeHeartbeat();
        check(sendFrame(probe, heartbeat), "D probe sends HEARTBEAT");
        check(readReply(probe, HELLO_CS_CMD_HEARTBEAT), "D probe gets HEARTBEAT reply");
        closesocket(probe);
    }
}

// E. Truncated frame, then an abrupt close.
static void testTruncated(const char* host, DUInt16 port)
{
    printf("-- E: truncated frame --\n");
    DSocket sock = connectTo(host, port);
    check(sock != INVALID_SOCKET, "E connects");
    if (sock == INVALID_SOCKET) {
        return;
    }

    // Claims 100 bytes, supplies 5, then disappears.
    const DByte truncated[9] = { 0, 0, 0, 100, 'h', 'e', 'l', 'l', 'o' };
    check(sendRaw(sock, truncated, 9), "E sends a truncated frame");
    closesocket(sock);

    DSocket probe = connectTo(host, port);
    check(probe != INVALID_SOCKET, "E server still accepts connections");
    if (probe != INVALID_SOCKET) {
        DBuffer heartbeat = makeHeartbeat();
        check(sendFrame(probe, heartbeat), "E probe sends HEARTBEAT");
        check(readReply(probe, HELLO_CS_CMD_HEARTBEAT), "E probe gets HEARTBEAT reply");
        closesocket(probe);
    }
}

// F. Eight clients that all join before reading.
static void testConcurrent(const char* host, DUInt16 port)
{
    printf("-- F: concurrent clients --\n");
    enum { COUNT = 8 };
    DSocket socks[COUNT];
    int connected = 0;

    for (int i = 0; i < COUNT; i++) {
        socks[i] = connectTo(host, port);
        if (socks[i] == INVALID_SOCKET) {
            break;
        }
        connected++;
    }
    check(connected == COUNT, "F connects eight clients");
    if (connected != COUNT) {
        for (int i = 0; i < connected; i++) {
            closesocket(socks[i]);
        }
        return;
    }

    // `connect` returns before the server's accept loop registers the socket,
    // so wait until GETINFO reports all eight. Without this the first SETNAME
    // can fan out to fewer than eight clients.
    int accepted = 0;
    for (int attempt = 0; attempt < 100; attempt++) {
        DBuffer probe = makeGetInfo();
        if (!sendFrame(socks[0], probe) || !recvFrame(socks[0], probe)) {
            break;
        }
        DReadBuffer rb(probe);
        if (rb.GetRemainLength() < 4) {
            break;
        }
        DUInt8 cmd = rb.ReadUInt8();
        rb.ReadUInt8();
        DUInt16 count = rb.ReadUInt16(true);
        if (cmd == HELLO_CS_CMD_GETINFO) {
            accepted = (int)count;
        }
        if (accepted == COUNT) {
            break;
        }
        Sleep(10);
    }
    check(accepted == COUNT, "F server accepted eight clients");
    if (accepted != COUNT) {
        for (int i = 0; i < COUNT; i++) {
            closesocket(socks[i]);
        }
        return;
    }

    for (int i = 0; i < COUNT; i++) {
        char name[16];
        snprintf(name, sizeof(name), "c%d", i);
        DBuffer frame = makeSetName(name);
        if (!sendFrame(socks[i], frame)) {
            check(false, "F sends all SETNAME");
            return;
        }
    }
    check(true, "F sends all SETNAME");

    // Each client gets exactly one reply and one CNAME per member.
    bool allOk = true;
    std::map<DUInt32, std::string> ids;
    for (int i = 0; i < COUNT; i++) {
        int replies = 0;
        int cnames = 0;
        for (int frameIndex = 0; frameIndex < COUNT + 1; frameIndex++) {
            DBuffer frame;
            if (!recvFrame(socks[i], frame)) {
                allOk = false;
                break;
            }
            DReadBuffer rb(frame);
            DUInt8 cmd = rb.ReadUInt8();
            if (cmd == HELLO_CS_CMD_SETNAME) {
                DUInt8 result = rb.ReadUInt8();
                if (result == HELLO_RESULT_SUCCESS) {
                    replies++;
                }
            } else if (cmd == HELLO_SC_CMD_CNAME) {
                if (rb.GetRemainLength() < 6) {
                    allOk = false;
                    break;
                }
                DUInt32 id = rb.ReadUInt32(true);
                DUInt16 nameLen = rb.ReadUInt16(true);
                if (rb.GetRemainLength() < nameLen) {
                    allOk = false;
                    break;
                }
                DBuffer nameBuf = rb.ReadFixBuffer((int)nameLen);
                ids[id] = std::string((const char*)nameBuf.GetBuf(), nameBuf.GetSize());
                cnames++;
            }
        }
        if (replies != 1 || cnames != COUNT) {
            printf("  client %d: replies=%d cnames=%d\n", i, replies, cnames);
            allOk = false;
        }
    }
    check(allOk, "F every client sees one reply and eight CNAMEs");
    check((int)ids.size() == COUNT, "F server assigned eight distinct ids");

    DBuffer getInfo = makeGetInfo();
    check(sendFrame(socks[0], getInfo), "F sends GETINFO");
    DBuffer infoFrame;
    bool infoOk = false;
    if (recvFrame(socks[0], infoFrame)) {
        DReadBuffer rb(infoFrame);
        if (rb.GetRemainLength() >= 4) {
            DUInt8 cmd = rb.ReadUInt8();
            DUInt8 result = rb.ReadUInt8();
            DUInt16 count = rb.ReadUInt16(true);
            infoOk = cmd == HELLO_CS_CMD_GETINFO && result == HELLO_RESULT_SUCCESS && count == COUNT;
            printf("  getinfo count=%u\n", (unsigned)count);
        }
    }
    check(infoOk, "F GETINFO returns eight clients");

    DBuffer broadcast = makeBroadcast("concurrent");
    check(sendFrame(socks[0], broadcast), "F client 0 broadcasts");

    bool gmsgOk = true;
    for (int i = 0; i < COUNT; i++) {
        DBuffer frame;
        if (!recvFrame(socks[i], frame)) {
            gmsgOk = false;
            break;
        }
        DReadBuffer rb(frame);
        if (rb.GetRemainLength() < 5) {
            gmsgOk = false;
            break;
        }
        DUInt8 cmd = rb.ReadUInt8();
        DUInt32 fromId = rb.ReadUInt32(true);
        std::string text = rb.ReadStringA();
        if (cmd != HELLO_SC_CMD_GMSG || text != "concurrent") {
            gmsgOk = false;
        }
        if (i == 0) {
            // The sender also gets the BROADCAST reply, after its own GMSG.
            if (!readReply(socks[0], HELLO_CS_CMD_BROADCAST)) {
                gmsgOk = false;
            }
        }
        (void)fromId;
    }
    check(gmsgOk, "F every client receives the GMSG");

    for (int i = 0; i < COUNT; i++) {
        closesocket(socks[i]);
    }
}

int main(int argc, char** argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s <host> <port>\n", argv[0]);
        return 2;
    }
    const char* host = argv[1];
    DUInt16 port = (DUInt16)atoi(argv[2]);

    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        fprintf(stderr, "WSAStartup failed\n");
        return 2;
    }
    setvbuf(stdout, NULL, _IONBF, 0);

    testFragmented(host, port);
    testCoalesced(host, port);
    testUnknownCommand(host, port);
    testOversized(host, port);
    testTruncated(host, port);
    testConcurrent(host, port);

    WSACleanup();
    printf("failures=%d\n", g_failures);
    return g_failures;
}
