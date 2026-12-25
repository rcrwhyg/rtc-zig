// Live HelloRTC interop, reverse direction: upstream C++ server <-> Zig client.
//
// This runs the real `DTCPServer` from `davidapp/rtcbook/Common/Net/DTCPServer.cpp`
// with `DHelloServer::Process` as its receive sink. The GUI is replaced by a
// console that runs for a fixed number of seconds; everything below the sink
// is the upstream reference code.
//
// Usage:
//   hello_server <port> <seconds>
//
// The Zig client is expected to run in another process:
//   rtc-zig run ch01/04_hello_rtc_client --port <port> --name zig --to 1

#include <cstdio>
#include <cstdlib>
#include <chrono>
#include <thread>

#include "Base/DBuffer.h"
#include "Net/DNet.h"
#include "Net/DTCPServer.h"
#include "Protocol/DHelloServer.h"

static const char* cmdName(DUInt8 cmd)
{
    switch (cmd) {
    case HELLO_CS_CMD_HEARTBEAT: return "HEARTBEAT";
    case HELLO_CS_CMD_SETNAME: return "SETNAME";
    case HELLO_CS_CMD_GETINFO: return "GETINFO";
    case HELLO_CS_CMD_SENDTEXT: return "SENDTEXT";
    case HELLO_CS_CMD_BROADCAST: return "BROADCAST";
    default: return "UNKNOWN";
    }
}

class Sink : public DTCPServerSink
{
public:
    explicit Sink(DTCPServer* server) : m_server(server) {}

    DVoid OnListening(DSocket sock, DUInt16 port) override
    {
        printf("listening port=%u\n", (unsigned)port);
        fflush(stdout);
    }

    DVoid OnListenError(DSocket sock, DUInt32 code, std::string reason) override
    {
        printf("listen error code=%u reason=%s\n", (unsigned)code, reason.c_str());
        fflush(stdout);
    }

    DVoid OnNewConn(DSocket sock, DSocket newsock) override
    {
        printf("new connection\n");
        fflush(stdout);
    }

    DVoid OnClose(DSocket sock) override
    {
        printf("connection closed\n");
        fflush(stdout);
    }

    DVoid OnBroken(DSocket sock, DUInt32 code, std::string reason) override
    {
        printf("connection broken code=%u reason=%s\n", (unsigned)code, reason.c_str());
        fflush(stdout);
    }

    DVoid OnRecvBuf(DSocket sock, DBuffer buf) override
    {
        DReadBuffer rb(buf);
        DUInt8 cmd = rb.ReadUInt8();
        printf("recv %s (%u bytes)\n", cmdName(cmd), (unsigned)buf.GetSize());
        fflush(stdout);
        DHelloServer::Process(m_server, sock, buf);
    }

private:
    DTCPServer* m_server;
};

int main(int argc, char** argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s <port> <seconds>\n", argv[0]);
        return 2;
    }
    DUInt16 port = (DUInt16)atoi(argv[1]);
    int seconds = atoi(argv[2]);
    if (seconds <= 0) {
        seconds = 5;
    }

    if (!DNet::Init()) {
        fprintf(stderr, "DNet::Init failed\n");
        return 2;
    }

    DTCPServer server;
    // `DTCPServer` never initialises `m_gCounter`, so the first id would be
    // whatever was on the stack. Pin it for a deterministic test.
    server.m_gCounter = 1;
    Sink sink(&server);
    server.SetSink(&sink);

    if (!server.Start(port)) {
        fprintf(stderr, "server.Start failed\n");
        DNet::UnInit();
        return 2;
    }
    printf("ready port=%u\n", (unsigned)port);
    fflush(stdout);

    std::this_thread::sleep_for(std::chrono::seconds(seconds));

    printf("stopping\n");
    fflush(stdout);
    server.Stop();
    DNet::UnInit();
    return 0;
}
