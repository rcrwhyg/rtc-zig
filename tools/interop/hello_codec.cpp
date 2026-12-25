// HelloRTC wire-format reference harness.
//
// This program builds and parses HelloRTC messages using the *upstream*
// encoding primitives (`DGrowBuffer` / `DReadBuffer` from
// `davidapp/rtcbook/Common/Base/DBuffer.cpp`), so the Zig port can be compared against
// the original implementation instead of against its own assumptions.
//
// The message builders mirror, call for call:
//   davidapp/rtcbook/Common/Protocol/DHelloClient.h   SendHeartBeat, SendGetInfo,
//                                             SendSetName, SendIDText, SendAll
//   davidapp/rtcbook/Common/Protocol/DHelloServer.h   Process (GETINFO reply),
//                                             ReplyOK
//   davidapp/rtcbook/Common/Net/DTCPServer.cpp        SendOneCNameMsg, SendOneLeaveMsg,
//                                             SendOneMsg, SendGroupMsg
//
// The parsers mirror `DHelloClient::HandleRecvBuffer`.
//
// No MSVC is required. Build with Zig's bundled clang:
//
//   zig c++ -std=c++17 \
//       -include tools/interop/compat/prelude.h \
//       -I tools/interop/compat -I davidapp/rtcbook/Common \
//       tools/interop/hello_codec.cpp \
//       davidapp/rtcbook/Common/Base/DBuffer.cpp \
//       davidapp/rtcbook/Common/Base/DXP.cpp \
//       davidapp/rtcbook/Common/Base/DUtil.cpp \
//       -o zig-out/bin/hello_codec
//
// Usage:
//   hello_codec emit             name=HEX lines, one per message
//   hello_codec parse cs <hex>   decode a client-to-server frame
//   hello_codec parse sc <hex>   decode a server-to-client frame
//
// The direction must be given explicitly: commands 0..4 travel in both
// directions, and a reply to `cmd` has the same command byte as the request.
//
// All output is ASCII: names and text are printed as hex.

#include <cstdio>
#include <cstring>
#include <string>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

#include "Base/DBuffer.h"
#include "Protocol/DHelloProtocol.h"

static void emit(const char* name, DBuffer& buf)
{
    printf("%s=%s\n", name, buf.ToHexString().c_str());
}

static void printBytes(const char* label, const std::string& s)
{
    printf("%s=", label);
    for (size_t i = 0; i < s.size(); i++) {
        printf("%02X", (unsigned char)s[i]);
    }
    printf("\n");
}

static void emitClientMessages()
{
    {
        DGrowBuffer gb;
        gb.AddUInt32(1, true);
        gb.AddUInt8(HELLO_CS_CMD_HEARTBEAT);
        DBuffer b = gb.Finish();
        emit("cs_heartbeat", b);
    }
    {
        DGrowBuffer gb;
        gb.AddUInt32(1, true);
        gb.AddUInt8(HELLO_CS_CMD_GETINFO);
        DBuffer b = gb.Finish();
        emit("cs_getinfo", b);
    }
    {
        std::string name = "alice";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 2 + (DUInt32)name.size(), true);
        gb.AddUInt8(HELLO_CS_CMD_SETNAME);
        gb.AddUInt16((DUInt16)name.size(), true);
        DBuffer bufname((DByte*)name.c_str(), (DUInt32)name.size());
        gb.AddFixBuffer(bufname);
        DBuffer b = gb.Finish();
        emit("cs_setname", b);
    }
    {
        // U+4F60, three UTF-8 bytes: the length field counts bytes, not chars.
        std::string name = "\xE4\xBD\xA0";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 2 + (DUInt32)name.size(), true);
        gb.AddUInt8(HELLO_CS_CMD_SETNAME);
        gb.AddUInt16((DUInt16)name.size(), true);
        DBuffer bufname((DByte*)name.c_str(), (DUInt32)name.size());
        gb.AddFixBuffer(bufname);
        DBuffer b = gb.Finish();
        emit("cs_setname_utf8", b);
    }
    {
        DUInt32 to_id = 0x01020304;
        std::string text = "hi";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4 + 4 + (DUInt32)text.size(), true);
        gb.AddUInt8(HELLO_CS_CMD_SENDTEXT);
        gb.AddUInt32(to_id, true);
        gb.AddStringA(text);
        DBuffer b = gb.Finish();
        emit("cs_sendtext", b);
    }
    {
        std::string text = "hello";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4 + (DUInt32)text.size(), true);
        gb.AddUInt8(HELLO_CS_CMD_BROADCAST);
        gb.AddStringA(text);
        DBuffer b = gb.Finish();
        emit("cs_broadcast", b);
    }
    {
        std::string text = "";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4 + (DUInt32)text.size(), true);
        gb.AddUInt8(HELLO_CS_CMD_BROADCAST);
        gb.AddStringA(text);
        DBuffer b = gb.Finish();
        emit("cs_broadcast_empty", b);
    }
}

static void emitServerMessages()
{
    {
        // `ReplyOK` as used for SETNAME.
        DGrowBuffer gb;
        gb.AddUInt32(2, true);
        gb.AddUInt8(HELLO_CS_CMD_SETNAME);
        gb.AddUInt8(HELLO_RESULT_SUCCESS);
        DBuffer b = gb.Finish();
        emit("sc_reply_setname_ok", b);
    }
    {
        DGrowBuffer gb;
        gb.AddUInt32(2, true);
        gb.AddUInt8(HELLO_CS_CMD_SENDTEXT);
        gb.AddUInt8(HELLO_RESULT_FAIL);
        DBuffer b = gb.Finish();
        emit("sc_reply_sendtext_fail", b);
    }
    {
        DUInt32 id = 0x01020304;
        std::string name = "bob";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4 + 2 + (DUInt32)name.size(), true);
        gb.AddUInt8(HELLO_SC_CMD_CNAME);
        gb.AddUInt32(id, true);
        DBuffer bufName((DByte*)name.c_str(), (DUInt32)name.size());
        gb.AddUInt16((DUInt16)name.size(), true);
        gb.AddFixBuffer(bufName);
        DBuffer b = gb.Finish();
        emit("sc_cname", b);
    }
    {
        DUInt32 id = 0x01020304;
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4, true);
        gb.AddUInt8(HELLO_SC_CMD_LEAVE);
        gb.AddUInt32(id, true);
        DBuffer b = gb.Finish();
        emit("sc_leave", b);
    }
    {
        DUInt32 from_id = 0x01020304;
        std::string text = "hi";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4 + 4 + (DUInt32)text.size(), true);
        gb.AddUInt8(HELLO_SC_CMD_PMSG);
        gb.AddUInt32(from_id, true);
        gb.AddStringA(text);
        DBuffer b = gb.Finish();
        emit("sc_pmsg", b);
    }
    {
        DUInt32 from_id = 0x01020304;
        std::string text = "hello";
        DGrowBuffer gb;
        gb.AddUInt32(1 + 4 + 4 + (DUInt32)text.size(), true);
        gb.AddUInt8(HELLO_SC_CMD_GMSG);
        gb.AddUInt32(from_id, true);
        gb.AddStringA(text);
        DBuffer b = gb.Finish();
        emit("sc_gmsg", b);
    }
    {
        // DHelloServer::Process, HELLO_CS_CMD_GETINFO branch.
        DGrowBuffer bufData;
        bufData.AddUInt8(HELLO_CS_CMD_GETINFO);
        bufData.AddUInt8(HELLO_RESULT_SUCCESS);
        bufData.AddUInt16(2, true);

        std::string first = "alice";
        bufData.AddUInt32(1, true);
        bufData.AddUInt16((DUInt16)first.size(), true);
        DBuffer firstName((DByte*)first.c_str(), (DUInt32)first.size());
        bufData.AddFixBuffer(firstName);

        std::string second = "bob";
        bufData.AddUInt32(0x01020304, true);
        bufData.AddUInt16((DUInt16)second.size(), true);
        DBuffer secondName((DByte*)second.c_str(), (DUInt32)second.size());
        bufData.AddFixBuffer(secondName);

        DBuffer payload = bufData.Finish();
        DGrowBuffer all;
        all.AddUInt32(payload.GetSize(), true);
        all.AddFixBuffer(payload);
        DBuffer b = all.Finish();
        emit("sc_getinfo_reply", b);
    }
}

static std::string readText(DReadBuffer& rb, const char* lengthLabel)
{
    DUInt32 len = rb.ReadUInt32();
    printf("%s=%u\n", lengthLabel, len);
    DBuffer body = rb.ReadFixBuffer((int)len);
    return std::string((const char*)body.GetBuf(), body.GetSize());
}

static int parse(const char* direction, const char* hex)
{
    const bool from_client = strcmp(direction, "cs") == 0;
    if (!from_client && strcmp(direction, "sc") != 0) {
        fprintf(stderr, "direction must be 'cs' or 'sc'\n");
        return 2;
    }

    DBuffer buf;
    if (!buf.InitWithHexString(hex)) {
        fprintf(stderr, "invalid hex input\n");
        return 1;
    }
    if (buf.GetSize() < 4) {
        fprintf(stderr, "frame shorter than its length prefix\n");
        return 1;
    }

    DReadBuffer rb(buf);
    DUInt32 frameLen = rb.ReadUInt32(true);
    printf("frame_len=%u\n", frameLen);
    printf("actual_len=%u\n", buf.GetSize() - 4);

    DUInt8 cmd = rb.ReadUInt8();
    printf("cmd=%u\n", (unsigned)cmd);

    if (from_client) {
        if (cmd == HELLO_CS_CMD_HEARTBEAT || cmd == HELLO_CS_CMD_GETINFO) {
            // no payload
        } else if (cmd == HELLO_CS_CMD_SETNAME) {
            DUInt16 nameLen = rb.ReadUInt16(true);
            printf("name_len=%u\n", (unsigned)nameLen);
            DBuffer name = rb.ReadFixBuffer((int)nameLen);
            printBytes("name_hex", std::string((const char*)name.GetBuf(), name.GetSize()));
        } else if (cmd == HELLO_CS_CMD_SENDTEXT) {
            DUInt32 toId = rb.ReadUInt32(true);
            printf("to_id=%u\n", toId);
            printBytes("text_hex", readText(rb, "text_len"));
        } else if (cmd == HELLO_CS_CMD_BROADCAST) {
            printBytes("text_hex", readText(rb, "text_len"));
        } else {
            printf("unknown_cs_cmd=1\n");
        }
    } else {
        if (cmd <= HELLO_CS_CMD_BROADCAST) {
            // A reply: one result byte, plus the client list for GETINFO.
            DUInt8 result = rb.ReadUInt8();
            printf("result=%u\n", (unsigned)result);
            if (cmd == HELLO_CS_CMD_GETINFO && result == HELLO_RESULT_SUCCESS
                && rb.GetRemainLength() >= 2) {
                DUInt16 count = rb.ReadUInt16(true);
                printf("count=%u\n", (unsigned)count);
                for (DUInt16 i = 0; i < count; i++) {
                    DUInt32 id = rb.ReadUInt32(true);
                    DUInt16 nameLen = rb.ReadUInt16(true);
                    DBuffer name = rb.ReadFixBuffer((int)nameLen);
                    printf("client%d_id=%u\n", (int)i, id);
                    char label[32];
                    snprintf(label, sizeof(label), "client%d_name_hex", (int)i);
                    printBytes(label, std::string((const char*)name.GetBuf(), name.GetSize()));
                }
            }
        } else if (cmd == HELLO_SC_CMD_CNAME) {
            DUInt32 id = rb.ReadUInt32(true);
            printf("id=%u\n", id);
            DUInt16 nameLen = rb.ReadUInt16(true);
            printf("name_len=%u\n", (unsigned)nameLen);
            DBuffer name = rb.ReadFixBuffer((int)nameLen);
            printBytes("name_hex", std::string((const char*)name.GetBuf(), name.GetSize()));
        } else if (cmd == HELLO_SC_CMD_LEAVE) {
            DUInt32 id = rb.ReadUInt32(true);
            printf("id=%u\n", id);
        } else if (cmd == HELLO_SC_CMD_PMSG || cmd == HELLO_SC_CMD_GMSG) {
            DUInt32 fromId = rb.ReadUInt32(true);
            printf("from_id=%u\n", fromId);
            printBytes("text_hex", readText(rb, "text_len"));
        } else {
            printf("unknown_sc_cmd=1\n");
        }
    }

    printf("remain=%u\n", rb.GetRemainLength());
    return 0;
}

int main(int argc, char** argv)
{
#ifdef _WIN32
    // Keep the generated file identical on every platform: without this, the
    // CRT converts '\n' to "\r\n" when stdout is redirected to a file.
    _setmode(_fileno(stdout), _O_BINARY);
#endif
    if (argc >= 2 && strcmp(argv[1], "emit") == 0) {
        printf("# generated by tools/interop/hello_codec.cpp from "
               "davidapp/rtcbook/Common/Base/DBuffer.cpp\n");
        emitClientMessages();
        emitServerMessages();
        return 0;
    }
    if (argc >= 4 && strcmp(argv[1], "parse") == 0) {
        return parse(argv[2], argv[3]);
    }
    fprintf(stderr, "usage: %s emit | parse <cs|sc> <hex>\n", argv[0]);
    return 2;
}
