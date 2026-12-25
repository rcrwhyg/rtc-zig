// Live HelloRTC interop: upstream C++ client <-> Zig server.
//
// The upstream chapter 1 applications are WTL GUI programs, so they cannot run
// headless. This harness keeps the *upstream wire-format code* and replaces
// only the window with a console:
//
//   - request frames are built with the same `DGrowBuffer` call sequences as
//     `davidapp/rtcbook/Common/Protocol/DHelloClient.h`;
//   - every server frame is also fed to `DHelloClient::HandleRecvBuffer`, so
//     the upstream decoder has to accept what the Zig server sends;
//   - the transport is a real TCP socket, not a byte array.
//
// It exercises what the golden vectors cannot: framing across `recv` calls,
// server-side ID assignment, CNAME fan-out, GETINFO roster, PMSG/GMSG routing
// and LEAVE on disconnect.
//
// Usage:
//   hello_live <host> <port>
//
// All output is ASCII. Exit code is the number of failed checks.

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include <ws2tcpip.h>

#include "Base/DBuffer.h"
#include "Protocol/DHelloClient.h"
#include "Protocol/DHelloProtocol.h"

static int g_failures = 0;

static void check(bool ok, const char* what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok) {
        g_failures++;
    }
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

// Reads one length-prefixed frame. The returned DBuffer owns its payload.
static bool recvFrame(DSocket sock, DBuffer& frame)
{
    DByte lenBytes[4];
    if (!recvExact(sock, lenBytes, 4)) {
        return false;
    }
    DBuffer lenBuf(lenBytes, 4);
    DReadBuffer lenReader(lenBuf);
    DUInt32 size = lenReader.ReadUInt32(true);

    std::vector<DByte> payload(size > 0 ? size : 1);
    if (size > 0 && !recvExact(sock, payload.data(), size)) {
        return false;
    }
    frame = DBuffer(payload.data(), size);
    return true;
}

static bool sendFrame(DSocket sock, DBuffer& frame)
{
    DUInt32 sent = 0;
    DUInt32 size = frame.GetSize();
    while (sent < size) {
        int ret = send(sock, (const char*)frame.GetBuf() + sent, (int)(size - sent), 0);
        if (ret <= 0) {
            return false;
        }
        sent += (DUInt32)ret;
    }
    return true;
}

// --- Builders: same calls, same order as DHelloClient.h ---------------------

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

static DBuffer makeSendText(DUInt32 id, const std::string& value)
{
    std::string text = value;
    DGrowBuffer gb;
    gb.AddUInt32(1 + 4 + 4 + (DUInt32)text.size(), true);
    gb.AddUInt8(HELLO_CS_CMD_SENDTEXT);
    gb.AddUInt32(id, true);
    gb.AddStringA(text);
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

// --- Checks -----------------------------------------------------------------

// Both decodes each frame: first with our own reads so the fields can be
// asserted, then with the upstream dispatcher as an acceptance test.
static void upstreamAccept(DSocket sock, DBuffer frame, std::map<DUInt32, std::string>& roster)
{
    std::string text = DHelloClient::HandleRecvBuffer(NULL, sock, frame, roster);
    if (!text.empty()) {
        printf("upstream: %s\n", text.c_str());
    }
}

static bool expectReply(DSocket sock, const char* label, DUInt8 cmd, DUInt8 result,
                        std::map<DUInt32, std::string>& roster)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        check(false, label);
        return false;
    }
    DReadBuffer rb(frame);
    DUInt8 gotCmd = rb.ReadUInt8();
    DUInt8 gotResult = rb.ReadUInt8();
    bool ok = gotCmd == cmd && gotResult == result && rb.GetRemainLength() == 0;
    if (!ok) {
        printf("  cmd=%u result=%u remain=%u\n", (unsigned)gotCmd,
               (unsigned)gotResult, (unsigned)rb.GetRemainLength());
    }
    check(ok, label);
    upstreamAccept(sock, frame, roster);
    return ok;
}

static bool expectCName(DSocket sock, const char* label, const std::string& name, DUInt32* idOut,
                        std::map<DUInt32, std::string>& roster)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        check(false, label);
        return false;
    }
    DReadBuffer rb(frame);
    DUInt8 cmd = rb.ReadUInt8();
    DUInt32 id = rb.ReadUInt32(true);
    DUInt16 nameLen = rb.ReadUInt16(true);
    DBuffer nameBuf = rb.ReadFixBuffer((int)nameLen);
    std::string gotName((const char*)nameBuf.GetBuf(), nameBuf.GetSize());
    bool ok = cmd == HELLO_SC_CMD_CNAME && gotName == name && rb.GetRemainLength() == 0;
    if (!ok) {
        printf("  cmd=%u name=%s\n", (unsigned)cmd, gotName.c_str());
    }
    check(ok, label);
    if (ok && idOut) {
        *idOut = id;
    }
    upstreamAccept(sock, frame, roster);
    return ok;
}

static bool expectLeave(DSocket sock, const char* label, DUInt32 leaveId,
                        std::map<DUInt32, std::string>& roster)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        check(false, label);
        return false;
    }
    DReadBuffer rb(frame);
    DUInt8 cmd = rb.ReadUInt8();
    DUInt32 id = rb.ReadUInt32(true);
    check(cmd == HELLO_SC_CMD_LEAVE && id == leaveId, label);
    upstreamAccept(sock, frame, roster);
    return cmd == HELLO_SC_CMD_LEAVE && id == leaveId;
}

static bool expectChat(DSocket sock, const char* label, DUInt8 cmd, DUInt32 fromId,
                       const std::string& text, std::map<DUInt32, std::string>& roster)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        check(false, label);
        return false;
    }
    DReadBuffer rb(frame);
    DUInt8 gotCmd = rb.ReadUInt8();
    DUInt32 gotFrom = rb.ReadUInt32(true);
    std::string gotText = rb.ReadStringA();
    bool ok = gotCmd == cmd && gotFrom == fromId && gotText == text && rb.GetRemainLength() == 0;
    if (!ok) {
        printf("  cmd=%u from=%u text=%s\n", (unsigned)gotCmd, (unsigned)gotFrom,
               gotText.c_str());
    }
    check(ok, label);
    upstreamAccept(sock, frame, roster);
    return ok;
}

static int expectGetInfo(DSocket sock, const char* label, DUInt32 idA, DUInt32 idB,
                         std::map<DUInt32, std::string>& roster)
{
    DBuffer frame;
    if (!recvFrame(sock, frame)) {
        check(false, label);
        return 0;
    }
    DReadBuffer rb(frame);
    DUInt8 cmd = rb.ReadUInt8();
    DUInt8 result = rb.ReadUInt8();
    DUInt16 count = rb.ReadUInt16(true);

    bool sawA = false;
    bool sawB = false;
    for (DUInt16 i = 0; i < count; i++) {
        DUInt32 id = rb.ReadUInt32(true);
        DUInt16 nameLen = rb.ReadUInt16(true);
        DBuffer nameBuf = rb.ReadFixBuffer((int)nameLen);
        std::string name((const char*)nameBuf.GetBuf(), nameBuf.GetSize());
        if (id == idA && name == "cpp-a") {
            sawA = true;
        }
        if (id == idB && name == "cpp-b") {
            sawB = true;
        }
    }
    bool ok = cmd == HELLO_CS_CMD_GETINFO && result == HELLO_RESULT_SUCCESS && count == 2
              && sawA && sawB && rb.GetRemainLength() == 0;
    if (!ok) {
        printf("  cmd=%u result=%u count=%u sawA=%d sawB=%d\n", (unsigned)cmd,
               (unsigned)result, (unsigned)count, (int)sawA, (int)sawB);
    }
    check(ok, label);
    upstreamAccept(sock, frame, roster);
    return ok ? 1 : 0;
}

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
    return sock;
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

    DSocket a = connectTo(host, port);
    check(a != INVALID_SOCKET, "connect client A");
    if (a == INVALID_SOCKET) {
        WSACleanup();
        return g_failures;
    }

    std::map<DUInt32, std::string> rosterA;
    std::map<DUInt32, std::string> rosterB;

    // A joins.
    DBuffer setNameA = makeSetName("cpp-a");
    check(sendFrame(a, setNameA), "A sends SETNAME");
    DUInt32 idA = 0;
    expectReply(a, "A receives SETNAME reply", HELLO_CS_CMD_SETNAME, HELLO_RESULT_SUCCESS, rosterA);
    expectCName(a, "A receives CNAME for itself", "cpp-a", &idA, rosterA);
    printf("client A id=%u\n", (unsigned)idA);

    // B joins while A stays connected.
    DSocket b = connectTo(host, port);
    check(b != INVALID_SOCKET, "connect client B");
    if (b == INVALID_SOCKET) {
        closesocket(a);
        WSACleanup();
        return g_failures;
    }

    DBuffer setNameB = makeSetName("cpp-b");
    check(sendFrame(b, setNameB), "B sends SETNAME");
    DUInt32 idB = 0;
    expectReply(b, "B receives SETNAME reply", HELLO_CS_CMD_SETNAME, HELLO_RESULT_SUCCESS, rosterB);
    expectCName(b, "B receives CNAME for itself", "cpp-b", &idB, rosterB);
    expectCName(a, "A receives CNAME for B", "cpp-b", NULL, rosterA);
    printf("client B id=%u\n", (unsigned)idB);

    // Roster has both clients.
    DBuffer getInfo = makeGetInfo();
    check(sendFrame(a, getInfo), "A sends GETINFO");
    expectGetInfo(a, "A receives GETINFO with both clients", idA, idB, rosterA);

    // B -> A direct message.
    DBuffer direct = makeSendText(idA, "direct");
    check(sendFrame(b, direct), "B sends SENDTEXT to A");
    expectChat(a, "A receives PMSG", HELLO_SC_CMD_PMSG, idB, "direct", rosterA);
    expectReply(b, "B receives SENDTEXT reply", HELLO_CS_CMD_SENDTEXT, HELLO_RESULT_SUCCESS, rosterB);

    // A broadcasts; the server sends GMSG first, including to A, then the reply.
    DBuffer broadcast = makeBroadcast("to-all");
    check(sendFrame(a, broadcast), "A sends BROADCAST");
    expectChat(a, "A receives its own GMSG", HELLO_SC_CMD_GMSG, idA, "to-all", rosterA);
    expectChat(b, "B receives GMSG", HELLO_SC_CMD_GMSG, idA, "to-all", rosterB);
    expectReply(a, "A receives BROADCAST reply", HELLO_CS_CMD_BROADCAST, HELLO_RESULT_SUCCESS, rosterA);

    // Heartbeat is a plain request/response.
    DBuffer heartbeat = makeHeartbeat();
    check(sendFrame(b, heartbeat), "B sends HEARTBEAT");
    expectReply(b, "B receives HEARTBEAT reply", HELLO_CS_CMD_HEARTBEAT, HELLO_RESULT_SUCCESS, rosterB);

    // Closing A must produce LEAVE for B, but not for A.
    closesocket(a);
    expectLeave(b, "B receives LEAVE for A", idA, rosterB);

    closesocket(b);
    WSACleanup();

    printf("failures=%d\n", g_failures);
    return g_failures;
}
