// Flat C bridge to WASAPI (shared mode, event-driven).
//
// Zig 0.17 has no @cImport, and translating the COM headers would drag in a
// large surface for a handful of calls. This C++ file owns the COM objects and
// exposes plain functions plus two callbacks:
//
//   capture: called with interleaved float32 samples on a worker thread
//   render:  called to fill an interleaved float32 buffer
//
// Shared mode uses the device mix format. Only 32-bit float is accepted; if a
// device reports something else the open call fails with a clear message
// instead of silently misinterpreting bytes.

#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <mmreg.h>
#include <propidl.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

// IIDs/CLSIDs are defined here so the build does not need uuid.lib.
static const CLSID CLSID_MMDeviceEnumerator_ = {
    0xBCDE0395, 0xE52F, 0x467C, { 0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E }
};
static const IID IID_IMMDeviceEnumerator_ = {
    0xA95664D2, 0x9614, 0x4F35, { 0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6 }
};
static const IID IID_IAudioClient_ = {
    0x1CB9AD4C, 0xDBFA, 0x4C32, { 0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2 }
};
static const IID IID_IAudioCaptureClient_ = {
    0xC8ADBD64, 0xE71E, 0x48A0, { 0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17 }
};
static const IID IID_IAudioRenderClient_ = {
    0xF294ACFC, 0x3146, 0x4483, { 0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2 }
};
static const IID IID_IPropertyStore_ = {
    0x886D8EEB, 0x8CF2, 0x4446, { 0x8D, 0x02, 0xCD, 0xBA, 0x1D, 0xBD, 0xCF, 0x99 }
};
static const GUID SUBTYPE_IEEE_FLOAT_ = {
    0x00000003, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71 }
};
static const PROPERTYKEY PKEY_FriendlyName_ = {
    { 0xA45C254E, 0xDF1C, 0x4EFD, { 0x80, 0x20, 0x67, 0xD1, 0x46, 0xA8, 0x50, 0xE0 } },
    14
};

static std::atomic<int> g_refs{ 0 };
static bool g_co_initialized = false;

static void set_error(char* buffer, int length, const char* what, long code)
{
    if (buffer != nullptr && length > 0) {
        if (code != 0) {
            snprintf(buffer, (size_t)length, "%s (0x%08lx)", what, (unsigned long)code);
        } else {
            snprintf(buffer, (size_t)length, "%s", what);
        }
    }
}

static std::string utf8_from_wide(const wchar_t* text)
{
    if (text == nullptr) {
        return std::string();
    }
    const int length = WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
    if (length <= 1) {
        return std::string();
    }
    std::string result((size_t)length, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text, -1, result.data(), length, nullptr, nullptr);
    result.resize((size_t)length - 1);
    return result;
}

static std::wstring wide_from_utf8(const char* text)
{
    if (text == nullptr) {
        return std::wstring();
    }
    const int length = MultiByteToWideChar(CP_UTF8, 0, text, -1, nullptr, 0);
    if (length <= 1) {
        return std::wstring();
    }
    std::wstring result((size_t)length, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text, -1, result.data(), length);
    result.resize((size_t)length - 1);
    return result;
}

static HRESULT create_enumerator(IMMDeviceEnumerator** out)
{
    return CoCreateInstance(
        CLSID_MMDeviceEnumerator_, nullptr, CLSCTX_ALL, IID_IMMDeviceEnumerator_, (void**)out);
}

static EDataFlow flow_to_wasapi(int flow)
{
    return flow == 0 ? eCapture : eRender;
}

extern "C" {

int rtc_audio_init(void)
{
    if (g_refs.fetch_add(1) == 0) {
        const HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) {
            g_refs.fetch_sub(1);
            return -1;
        }
        g_co_initialized = (hr != RPC_E_CHANGED_MODE);
    }
    return 0;
}

void rtc_audio_shutdown(void)
{
    if (g_refs.fetch_sub(1) == 1) {
        if (g_co_initialized) {
            CoUninitialize();
            g_co_initialized = false;
        }
    }
}

struct RtcAudioDeviceList {
    std::vector<std::string> names;
    std::vector<std::string> ids;
};

RtcAudioDeviceList* rtc_audio_list_devices(int flow)
{
    IMMDeviceEnumerator* enumerator = nullptr;
    if (FAILED(create_enumerator(&enumerator))) {
        return nullptr;
    }

    IMMDeviceCollection* collection = nullptr;
    if (FAILED(enumerator->EnumAudioEndpoints(flow_to_wasapi(flow), DEVICE_STATE_ACTIVE, &collection))) {
        enumerator->Release();
        return nullptr;
    }

    UINT count = 0;
    collection->GetCount(&count);

    RtcAudioDeviceList* list = new (std::nothrow) RtcAudioDeviceList();
    if (list == nullptr) {
        collection->Release();
        enumerator->Release();
        return nullptr;
    }

    for (UINT index = 0; index < count; ++index) {
        IMMDevice* device = nullptr;
        if (FAILED(collection->Item(index, &device))) {
            continue;
        }

        LPWSTR id = nullptr;
        if (SUCCEEDED(device->GetId(&id)) && id != nullptr) {
            list->ids.push_back(utf8_from_wide(id));
            CoTaskMemFree(id);
        } else {
            list->ids.push_back(std::string());
        }

        std::string name;
        IPropertyStore* properties = nullptr;
        if (SUCCEEDED(device->OpenPropertyStore(STGM_READ, &properties))) {
            PROPVARIANT value;
            PropVariantInit(&value);
            if (SUCCEEDED(properties->GetValue(PKEY_FriendlyName_, &value)) && value.vt == VT_LPWSTR) {
                name = utf8_from_wide(value.pwszVal);
            }
            PropVariantClear(&value);
            properties->Release();
        }
        list->names.push_back(name);
        device->Release();
    }

    collection->Release();
    enumerator->Release();
    return list;
}

int rtc_audio_device_count(RtcAudioDeviceList* list)
{
    return list == nullptr ? 0 : (int)list->names.size();
}

const char* rtc_audio_device_name(RtcAudioDeviceList* list, int index)
{
    if (list == nullptr || index < 0 || (size_t)index >= list->names.size()) {
        return "";
    }
    return list->names[(size_t)index].c_str();
}

const char* rtc_audio_device_id(RtcAudioDeviceList* list, int index)
{
    if (list == nullptr || index < 0 || (size_t)index >= list->ids.size()) {
        return "";
    }
    return list->ids[(size_t)index].c_str();
}

void rtc_audio_device_list_free(RtcAudioDeviceList* list)
{
    delete list;
}

char* rtc_audio_default_id(int flow)
{
    IMMDeviceEnumerator* enumerator = nullptr;
    if (FAILED(create_enumerator(&enumerator))) {
        return nullptr;
    }

    IMMDevice* device = nullptr;
    if (FAILED(enumerator->GetDefaultAudioEndpoint(flow_to_wasapi(flow), eConsole, &device))) {
        enumerator->Release();
        return nullptr;
    }

    LPWSTR id = nullptr;
    char* result = nullptr;
    if (SUCCEEDED(device->GetId(&id)) && id != nullptr) {
        const std::string text = utf8_from_wide(id);
        result = (char*)malloc(text.size() + 1);
        if (result != nullptr) {
            memcpy(result, text.c_str(), text.size() + 1);
        }
        CoTaskMemFree(id);
    }

    device->Release();
    enumerator->Release();
    return result;
}

void rtc_audio_free_string(char* text)
{
    free(text);
}

// --- Shared client setup ----------------------------------------------------

struct ClientParts {
    IMMDevice* device = nullptr;
    IAudioClient* client = nullptr;
    WAVEFORMATEX* mix = nullptr;
    int rate = 0;
    int channels = 0;
    int period_frames = 0;
    int buffer_frames = 0;
};

static void client_parts_free(ClientParts* parts)
{
    if (parts->mix != nullptr) {
        CoTaskMemFree(parts->mix);
    }
    if (parts->client != nullptr) {
        parts->client->Release();
    }
    if (parts->device != nullptr) {
        parts->device->Release();
    }
    *parts = ClientParts();
}

static HRESULT open_client(int flow, const char* device_id, int block_ms, ClientParts* parts)
{
    IMMDeviceEnumerator* enumerator = nullptr;
    HRESULT hr = create_enumerator(&enumerator);
    if (FAILED(hr)) {
        return hr;
    }

    if (device_id != nullptr && device_id[0] != '\0') {
        const std::wstring wide = wide_from_utf8(device_id);
        hr = enumerator->GetDevice(wide.c_str(), &parts->device);
    } else {
        hr = enumerator->GetDefaultAudioEndpoint(flow_to_wasapi(flow), eConsole, &parts->device);
    }
    enumerator->Release();
    if (FAILED(hr)) {
        return hr;
    }

    hr = parts->device->Activate(IID_IAudioClient_, CLSCTX_ALL, nullptr, (void**)&parts->client);
    if (FAILED(hr)) {
        return hr;
    }

    hr = parts->client->GetMixFormat(&parts->mix);
    if (FAILED(hr)) {
        return hr;
    }

    bool is_float = false;
    if (parts->mix->wFormatTag == WAVE_FORMAT_IEEE_FLOAT && parts->mix->wBitsPerSample == 32) {
        is_float = true;
    } else if (parts->mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
        const WAVEFORMATEXTENSIBLE* extended = (const WAVEFORMATEXTENSIBLE*)parts->mix;
        is_float = IsEqualGUID(extended->SubFormat, SUBTYPE_IEEE_FLOAT_)
                   && extended->Format.wBitsPerSample == 32;
    }
    if (!is_float) {
        return AUDCLNT_E_UNSUPPORTED_FORMAT;
    }

    parts->rate = (int)parts->mix->nSamplesPerSec;
    parts->channels = (int)parts->mix->nChannels;

    const REFERENCE_TIME duration = (REFERENCE_TIME)block_ms * 10000; // 100 ns units
    hr = parts->client->Initialize(
        AUDCLNT_SHAREMODE_SHARED,
        0,
        duration,
        0,
        parts->mix,
        nullptr);
    if (SUCCEEDED(hr)) {
        UINT32 frames = 0;
        if (SUCCEEDED(parts->client->GetBufferSize(&frames))) {
            parts->buffer_frames = (int)frames;
        }
        REFERENCE_TIME default_period = 0;
        if (SUCCEEDED(parts->client->GetDevicePeriod(&default_period, nullptr))) {
            parts->period_frames = (int)((default_period * parts->rate) / 10000000);
        }
        if (parts->period_frames <= 0) {
            parts->period_frames = parts->buffer_frames;
        }
    }
    return hr;
}

// --- Capture ----------------------------------------------------------------

typedef void (*RtcAudioCaptureCallback)(
    const float* samples,
    int frames,
    int channels,
    unsigned long long qpc_100ns,
    void* user);

struct RtcAudioCapture {
    ClientParts parts;
    IAudioCaptureClient* capture = nullptr;
    RtcAudioCaptureCallback callback = nullptr;
    void* user = nullptr;
    std::thread thread;
    std::atomic<bool> running{ false };
    std::atomic<unsigned long long> blocks{ 0 };
    std::vector<float> silence;

    void run()
    {
        CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        parts.client->Start();

        // Polling instead of AUDCLNT_STREAMFLAGS_EVENTCALLBACK: on this host
        // SetEventHandle returns E_ACCESSDENIED even for an unrestricted
        // event. A 1 ms poll is negligible next to a 10 ms block and keeps the
        // bridge free of another OS handle.
        while (running.load()) {
            UINT32 packet = 0;
            if (FAILED(capture->GetNextPacketSize(&packet))) {
                break;
            }
            if (packet == 0) {
                Sleep(1);
                continue;
            }

            while (running.load() && packet > 0) {
                BYTE* data = nullptr;
                UINT32 frames = 0;
                DWORD flags = 0;
                UINT64 qpc = 0;
                if (FAILED(capture->GetBuffer(&data, &frames, &flags, nullptr, &qpc))) {
                    break;
                }

                if (frames > 0 && callback != nullptr) {
                    if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0) {
                        silence.assign((size_t)frames * (size_t)parts.channels, 0.0f);
                        callback(silence.data(), (int)frames, parts.channels, qpc, user);
                    } else {
                        callback((const float*)data, (int)frames, parts.channels, qpc, user);
                    }
                    blocks.fetch_add(1);
                }
                capture->ReleaseBuffer(frames);
                if (FAILED(capture->GetNextPacketSize(&packet))) {
                    packet = 0;
                }
            }
        }

        parts.client->Stop();
        CoUninitialize();
    }
};

RtcAudioCapture* rtc_audio_capture_open(
    const char* device_id,
    int block_ms,
    int* out_rate,
    int* out_channels,
    int* out_period_frames,
    int* out_buffer_frames,
    char* error,
    int error_length)
{
    if (block_ms <= 0) {
        set_error(error, error_length, "block size must be positive", 0);
        return nullptr;
    }

    RtcAudioCapture* capture = new (std::nothrow) RtcAudioCapture();
    if (capture == nullptr) {
        set_error(error, error_length, "out of memory", 0);
        return nullptr;
    }

    const HRESULT hr = open_client(0, device_id, block_ms, &capture->parts);
    if (FAILED(hr)) {
        set_error(error, error_length, "cannot open capture device", (long)hr);
        client_parts_free(&capture->parts);
        delete capture;
        return nullptr;
    }

    const HRESULT service = capture->parts.client->GetService(
        IID_IAudioCaptureClient_, (void**)&capture->capture);
    if (FAILED(service)) {
        set_error(error, error_length, "GetService(capture) failed", (long)service);
        client_parts_free(&capture->parts);
        delete capture;
        return nullptr;
    }

    if (out_rate != nullptr) *out_rate = capture->parts.rate;
    if (out_channels != nullptr) *out_channels = capture->parts.channels;
    if (out_period_frames != nullptr) *out_period_frames = capture->parts.period_frames;
    if (out_buffer_frames != nullptr) *out_buffer_frames = capture->parts.buffer_frames;
    return capture;
}

int rtc_audio_capture_start(RtcAudioCapture* capture, RtcAudioCaptureCallback callback, void* user)
{
    if (capture == nullptr || callback == nullptr || capture->thread.joinable()) {
        return -1;
    }
    capture->callback = callback;
    capture->user = user;
    capture->running.store(true);
    capture->thread = std::thread(&RtcAudioCapture::run, capture);
    return 0;
}

void rtc_audio_capture_stop(RtcAudioCapture* capture)
{
    if (capture == nullptr) {
        return;
    }
    capture->running.store(false);
    if (capture->thread.joinable()) {
        capture->thread.join();
    }
}

void rtc_audio_capture_close(RtcAudioCapture* capture)
{
    if (capture == nullptr) {
        return;
    }
    rtc_audio_capture_stop(capture);
    if (capture->capture != nullptr) capture->capture->Release();
    client_parts_free(&capture->parts);
    delete capture;
}

unsigned long long rtc_audio_capture_blocks(RtcAudioCapture* capture)
{
    return capture == nullptr ? 0 : capture->blocks.load();
}

// --- Render -----------------------------------------------------------------

typedef void (*RtcAudioRenderCallback)(float* samples, int frames, int channels, void* user);

struct RtcAudioRender {
    ClientParts parts;
    IAudioRenderClient* render = nullptr;
    RtcAudioRenderCallback callback = nullptr;
    void* user = nullptr;
    std::thread thread;
    std::atomic<bool> running{ false };
    std::atomic<unsigned long long> blocks{ 0 };
    std::atomic<unsigned long long> frames{ 0 };
    std::atomic<unsigned long long> glitches{ 0 };
    int block_ms = 0;

    void run()
    {
        CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        parts.client->Start();

        auto last = std::chrono::steady_clock::now();
        const auto threshold = std::chrono::milliseconds(block_ms > 0 ? block_ms * 2 : 40);

        while (running.load()) {
            UINT32 padding = 0;
            UINT32 buffer_size = 0;
            if (FAILED(parts.client->GetCurrentPadding(&padding))
                || FAILED(parts.client->GetBufferSize(&buffer_size))) {
                break;
            }

            // Keep the engine fed with at least one period at a time. Filling
            // only when the buffer is completely empty underruns on drivers
            // that keep a small pre-roll in the buffer.
            const UINT32 minimum = parts.period_frames > 0 ? (UINT32)parts.period_frames : 1;
            const UINT32 available = buffer_size - padding;
            if (available < minimum) {
                Sleep(1);
                continue;
            }

            BYTE* data = nullptr;
            if (FAILED(render->GetBuffer(available, &data))) {
                break;
            }
            if (callback != nullptr) {
                callback((float*)data, (int)available, parts.channels, user);
            }
            render->ReleaseBuffer(available, 0);
            blocks.fetch_add(1);
            frames.fetch_add(available);

            const auto now = std::chrono::steady_clock::now();
            if (now - last > threshold) {
                glitches.fetch_add(1);
            }
            last = now;
        }

        parts.client->Stop();
        CoUninitialize();
    }
};

RtcAudioRender* rtc_audio_render_open(
    const char* device_id,
    int block_ms,
    int* out_rate,
    int* out_channels,
    int* out_period_frames,
    int* out_buffer_frames,
    char* error,
    int error_length)
{
    if (block_ms <= 0) {
        set_error(error, error_length, "block size must be positive", 0);
        return nullptr;
    }

    RtcAudioRender* render = new (std::nothrow) RtcAudioRender();
    if (render == nullptr) {
        set_error(error, error_length, "out of memory", 0);
        return nullptr;
    }

    const HRESULT hr = open_client(1, device_id, block_ms, &render->parts);
    if (FAILED(hr)) {
        set_error(error, error_length, "cannot open render device", (long)hr);
        client_parts_free(&render->parts);
        delete render;
        return nullptr;
    }

    const HRESULT service = render->parts.client->GetService(
        IID_IAudioRenderClient_, (void**)&render->render);
    if (FAILED(service)) {
        set_error(error, error_length, "GetService(render) failed", (long)service);
        client_parts_free(&render->parts);
        delete render;
        return nullptr;
    }

    if (out_rate != nullptr) *out_rate = render->parts.rate;
    if (out_channels != nullptr) *out_channels = render->parts.channels;
    if (out_period_frames != nullptr) *out_period_frames = render->parts.period_frames;
    if (out_buffer_frames != nullptr) *out_buffer_frames = render->parts.buffer_frames;
    // Render fills the whole capacity, so the gap that counts as a glitch is
    // based on the buffer duration, not on the requested block size.
    render->block_ms = render->parts.rate > 0
        ? (render->parts.buffer_frames * 1000) / render->parts.rate
        : block_ms;
    return render;
}

int rtc_audio_render_start(RtcAudioRender* render, RtcAudioRenderCallback callback, void* user)
{
    if (render == nullptr || callback == nullptr || render->thread.joinable()) {
        return -1;
    }
    render->callback = callback;
    render->user = user;
    render->running.store(true);
    render->thread = std::thread(&RtcAudioRender::run, render);
    return 0;
}

void rtc_audio_render_stop(RtcAudioRender* render)
{
    if (render == nullptr) {
        return;
    }
    render->running.store(false);
    if (render->thread.joinable()) {
        render->thread.join();
    }
}

void rtc_audio_render_close(RtcAudioRender* render)
{
    if (render == nullptr) {
        return;
    }
    rtc_audio_render_stop(render);
    if (render->render != nullptr) render->render->Release();
    client_parts_free(&render->parts);
    delete render;
}

unsigned long long rtc_audio_render_blocks(RtcAudioRender* render)
{
    return render == nullptr ? 0 : render->blocks.load();
}

unsigned long long rtc_audio_render_frames(RtcAudioRender* render)
{
    return render == nullptr ? 0 : render->frames.load();
}

unsigned long long rtc_audio_render_glitches(RtcAudioRender* render)
{
    return render == nullptr ? 0 : render->glitches.load();
}

} // extern "C"
