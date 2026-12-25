// Flat C bridge to the OpenH264 decoder.
//
// The DLL is loaded at run time, so the rest of the CLI keeps working when the
// codec is absent and the lesson can report a clear error.
//
// The header has a C-compatible view of the decoder: `ISVCDecoder` is a pointer
// to a table of function pointers. This matters because the shipped DLL is
// built with MSVC; calling its C++ interfaces from MinGW-compiled code would
// depend on class/vtable ABI details. The C view is the same COM-like layout
// on both toolchains.

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "wels/codec_api.h"
#include "wels/codec_app_def.h"

#ifdef _WIN32
#include <windows.h>
#endif

// The C view in codec_api.h types the decoder as a pointer to the vtable, but
// `WelsCreateDecoder` actually returns the object: its first field is the vptr.
// Read the vptr explicitly, then pass the object as `this`.
static const ISVCDecoderVtbl* vtable_of(void* object)
{
    return *(const ISVCDecoderVtbl* const*)object;
}

typedef long (*CreateFn)(void**);
typedef void (*DestroyFn)(void*);

// The C header's `This` parameter is typed as `ISVCDecoder*` (pointer to a
// pointer). The ABI only cares that it is a pointer, so declare the calls we
// use with `void*`.
typedef long (*InitializeFn)(void*, const SDecodingParam*);
typedef long (*UninitializeFn)(void*);
typedef DECODING_STATE (*DecodeNoDelayFn)(void*, const unsigned char*, const int,
                                         unsigned char**, SBufferInfo*);
typedef DECODING_STATE (*FlushFrameFn)(void*, unsigned char**, SBufferInfo*);

static CreateFn g_create = NULL;
static DestroyFn g_destroy = NULL;
static char g_error[256];

static void set_error(const char* what, unsigned long code)
{
    snprintf(g_error, sizeof(g_error), "%s (code %lu)", what, code);
}

int rtc_h264_load(const char* path)
{
    if (g_create != NULL) {
        return 0;
    }
#ifdef _WIN32
    if (path == NULL || path[0] == '\0') {
        set_error("explicit OpenH264 DLL path required", ERROR_INVALID_PARAMETER);
        return -1;
    }
#ifndef LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR
#define LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR 0x00000100
#endif
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
    HMODULE module = LoadLibraryExA(
        path,
        NULL,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (module == NULL) {
        set_error("LoadLibrary failed", (unsigned long)GetLastError());
        return -1;
    }
    g_create = (CreateFn)(void*)GetProcAddress(module, "WelsCreateDecoder");
    g_destroy = (DestroyFn)(void*)GetProcAddress(module, "WelsDestroyDecoder");
    if (g_create == NULL || g_destroy == NULL) {
        FreeLibrary(module);
        g_create = NULL;
        g_destroy = NULL;
        set_error("WelsCreateDecoder/WelsDestroyDecoder missing", 0);
        return -1;
    }
    return 0;
#else
    (void)path;
    set_error("OpenH264 bridge is Windows-only", 0);
    return -1;
#endif
}

const char* rtc_h264_last_error(void)
{
    return g_error;
}

void* rtc_h264_create(void)
{
    if (g_create == NULL) {
        set_error("decoder library is not loaded", 0);
        return NULL;
    }

    void* object = NULL;
    if (g_create(&object) != 0 || object == NULL) {
        set_error("WelsCreateDecoder failed", 0);
        return NULL;
    }

    SDecodingParam param;
    memset(&param, 0, sizeof(param));
    param.eEcActiveIdc = ERROR_CON_SLICE_COPY;
    param.sVideoProperty.eVideoBsType = VIDEO_BITSTREAM_AVC;

    const ISVCDecoderVtbl* vtbl = vtable_of(object);
    if (((InitializeFn)vtbl->Initialize)(object, &param) != 0) {
        g_destroy(object);
        set_error("Initialize failed", 0);
        return NULL;
    }
    return object;
}

void rtc_h264_destroy(void* handle)
{
    if (handle == NULL || g_destroy == NULL) {
        return;
    }
    const ISVCDecoderVtbl* vtbl = vtable_of(handle);
    ((UninitializeFn)vtbl->Uninitialize)(handle);
    g_destroy(handle);
}

// Copies the three planes with the caller's strides.
static int copy_frame(SBufferInfo* info, unsigned char** dst,
                      uint8_t* y, uint8_t* u, uint8_t* v,
                      int stride_y, int stride_u, int stride_v,
                      int max_w, int max_h, int* out_w, int* out_h)
{
    const SSysMEMBuffer* mem = &info->UsrData.sSystemBuffer;
    const int w = mem->iWidth;
    const int h = mem->iHeight;
    if (w <= 0 || h <= 0 || dst[0] == NULL || dst[1] == NULL || dst[2] == NULL) {
        return 0;
    }
    if (w > max_w || h > max_h) {
        return -2;
    }

    const int stride_src_y = mem->iStride[0];
    const int stride_src_uv = mem->iStride[1];
    const int cw = (w + 1) / 2;
    const int ch = (h + 1) / 2;

    for (int row = 0; row < h; ++row) {
        memcpy(y + (size_t)row * stride_y, dst[0] + (size_t)row * stride_src_y, (size_t)w);
    }
    for (int row = 0; row < ch; ++row) {
        memcpy(u + (size_t)row * stride_u, dst[1] + (size_t)row * stride_src_uv, (size_t)cw);
        memcpy(v + (size_t)row * stride_v, dst[2] + (size_t)row * stride_src_uv, (size_t)cw);
    }

    *out_w = w;
    *out_h = h;
    return 1;
}

// Returns 1 = frame, 0 = no output yet, -1 = decode error, -2 = frame larger
// than the caller's buffer.
int rtc_h264_decode(void* handle,
                    const uint8_t* data, int size,
                    uint8_t* y, uint8_t* u, uint8_t* v,
                    int stride_y, int stride_u, int stride_v,
                    int max_w, int max_h,
                    int* out_w, int* out_h)
{
    if (handle == NULL) {
        return -1;
    }
    const ISVCDecoderVtbl* vtbl = vtable_of(handle);

    unsigned char* dst[3] = { NULL, NULL, NULL };
    SBufferInfo info;
    memset(&info, 0, sizeof(info));

    DECODING_STATE state = ((DecodeNoDelayFn)vtbl->DecodeFrameNoDelay)(
        handle, data, size, dst, &info);
    if (state != dsErrorFree && state != dsFramePending) {
        set_error("DecodeFrameNoDelay rejected the bitstream", (unsigned long)state);
        return -1;
    }
    if (info.iBufferStatus != 1) {
        return 0;
    }
    return copy_frame(&info, dst, y, u, v, stride_y, stride_u, stride_v, max_w, max_h, out_w, out_h);
}

int rtc_h264_flush(void* handle,
                   uint8_t* y, uint8_t* u, uint8_t* v,
                   int stride_y, int stride_u, int stride_v,
                   int max_w, int max_h,
                   int* out_w, int* out_h)
{
    if (handle == NULL) {
        return -1;
    }
    const ISVCDecoderVtbl* vtbl = vtable_of(handle);

    unsigned char* dst[3] = { NULL, NULL, NULL };
    SBufferInfo info;
    memset(&info, 0, sizeof(info));

    DECODING_STATE state = ((FlushFrameFn)vtbl->FlushFrame)(handle, dst, &info);
    if (state != dsErrorFree && state != dsFramePending) {
        return -1;
    }
    if (info.iBufferStatus != 1) {
        return 0;
    }
    return copy_frame(&info, dst, y, u, v, stride_y, stride_u, stride_v, max_w, max_h, out_w, out_h);
}
