#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "cohere.h"
#include "cohere_v2.h"
#include "core/gpu_backend_pref.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <fcntl.h>
#include <memory>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {
constexpr size_t maxRequest = 8'192;  // includes LF
constexpr off_t maxWAV = 24'000'000;
constexpr size_t maxResponse = 1'000'000;
constexpr int sampleRate = 16'000;

enum class Backend { legacy, v2 };

struct Model {
    NSString* const identifier;
    const off_t bytes;
    const Backend backend;
};

// CMake binds each exact ID to its backend and pinned file size. Never infer
// the model from a supplied path or fall back to a different model.
const Model* allowedModel(id identifier) {
    static const Model models[] = {
#include "cohere_models.inc"
    };
    for (const Model& model : models) {
        if ([model.identifier isEqual:identifier]) return &model;
    }
    return nullptr;
}

struct File {
    int fd;
    explicit File(const char* path) : fd(open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) {}
    ~File() {
        if (fd >= 0) close(fd);
    }
    File(const File&) = delete;
    File& operator=(const File&) = delete;

    off_t size() const {
        struct stat info{};
        return fd >= 0 && fstat(fd, &info) == 0 && S_ISREG(info.st_mode) ? info.st_size : -1;
    }
};

const char* localPath(id value, NSUInteger limit) {
    if (![value isKindOfClass:NSString.class]) return nullptr;
    NSString* path = value;
    if (![path hasPrefix:@"/"] || [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > limit ||
        [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
        return nullptr;
    }
    return path.fileSystemRepresentation;
}

NSString* languageCode(id value) {
    if (!value) return @"auto";
    if (![value isKindOfClass:NSString.class] || [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 64) {
        return nil;
    }
    NSString* tag = [[value lowercaseString] stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    NSArray<NSString*>* parts = [tag componentsSeparatedByString:@"-"];
    NSString* base = parts.firstObject;
    NSCharacterSet* invalidTagCharacters =
        [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789"].invertedSet;
    for (NSString* part in parts) {
        if (!part.length || part.length > 8 ||
            [part rangeOfCharacterFromSet:invalidTagCharacters].location != NSNotFound) {
            return nil;
        }
    }
    if ([base isEqualToString:@"auto"]) return parts.count == 1 ? base : nil;
    NSArray* supported = @[
        @"ar", @"de", @"el", @"en", @"es", @"fr", @"it", @"ja", @"ko", @"nl", @"pl", @"pt", @"vi", @"zh"
    ];
    return [supported containsObject:base] ? base : nil;
}

NSDictionary* readFrame(int protocolVersion, bool final) {
    std::array<uint8_t, maxRequest> bytes;
    for (size_t n = 0; n < bytes.size(); ++n) {
        const int byte = getchar();
        if (byte <= 0) return nil;
        if (byte != '\n') {
            bytes[n] = static_cast<uint8_t>(byte);
            continue;
        }
        if (final && (getchar() != EOF || ferror(stdin))) return nil;
        // Foundation also accepts UTF-16/32 JSON; the wire only accepts UTF-8.
        NSData* data = [NSData dataWithBytes:bytes.data() length:n];
        if (![[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) return nil;
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![object isKindOfClass:NSDictionary.class]) return nil;
        NSDictionary* request = object;
        NSNumber* version = request[@"version"];
        if (![version isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)version) == CFBooleanGetTypeID() ||
            ![version isEqualToNumber:@(protocolVersion)]) return nil;
        return request;
    }
    return nil;
}

uint16_t le16(const uint8_t* p) { return uint16_t(p[0]) | (uint16_t(p[1]) << 8); }
uint32_t le32(const uint8_t* p) { return uint32_t(le16(p)) | (uint32_t(le16(p + 2)) << 16); }

bool pcmFormat(const uint8_t* fmt, size_t size) {
    if (size < 16 || le16(fmt + 2) != 1 || le32(fmt + 4) != sampleRate || le32(fmt + 8) != sampleRate * 2 ||
        le16(fmt + 12) != 2 || le16(fmt + 14) != 16) {
        return false;
    }
    if (le16(fmt) == 1) return true;
    // WAVE_FORMAT_EXTENSIBLE with PCM subtype and 16 valid bits.
    constexpr uint8_t pcmSubtype[] = {1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71};
    return le16(fmt) == 0xfffe && size >= 40 && le16(fmt + 16) >= 22 && le16(fmt + 16) <= size - 18 &&
           le16(fmt + 18) == 16 && memcmp(fmt + 24, pcmSubtype, sizeof(pcmSubtype)) == 0;
}

bool readWAV(const char* path, std::vector<float>& samples, bool& silent) {
    File file(path);
    const off_t size = file.size();
    if (size < 12 || size > maxWAV) return false;
    std::vector<uint8_t> bytes(size);
    for (size_t offset = 0; offset < bytes.size();) {
        const ssize_t n = read(file.fd, bytes.data() + offset, bytes.size() - offset);
        if (n <= 0) return false;
        offset += n;
    }
    if (memcmp(bytes.data(), "RIFF", 4) || memcmp(bytes.data() + 8, "WAVE", 4) ||
        le32(bytes.data() + 4) != bytes.size() - 8) {
        return false;
    }
    bool format = false;
    const uint8_t* audio = nullptr;
    size_t audioSize = 0;
    for (size_t offset = 12; offset < bytes.size();) {
        if (bytes.size() - offset < 8) return false;
        const uint8_t* chunk = bytes.data() + offset;
        const size_t bodySize = le32(chunk + 4);
        const size_t padded = bodySize + (bodySize & 1);
        if (padded > bytes.size() - offset - 8) return false;
        if (memcmp(chunk, "fmt ", 4) == 0) {
            if (format || !pcmFormat(chunk + 8, bodySize)) return false;
            format = true;
        } else if (memcmp(chunk, "data", 4) == 0) {
            if (!format || audio || bodySize == 0 || bodySize % 2) return false;
            audio = chunk + 8;
            audioSize = bodySize;
        }
        offset += 8 + padded;
    }
    if (!audio) return false;
    silent = true;
    samples.resize(audioSize / 2);
    for (size_t i = 0; i < samples.size(); ++i) {
        const int16_t pcm = static_cast<int16_t>(le16(audio + 2 * i));
        samples[i] = static_cast<float>(pcm) / 32768.0f;
        silent = silent && pcm == 0;
    }
    return true;
}

struct LoadedModel {
    std::unique_ptr<cohere_context, decltype(&cohere_free)> legacy{nullptr, cohere_free};
    std::unique_ptr<cohere_v2_context, decltype(&cohere_v2_free)> v2{nullptr, cohere_v2_free};

    bool load(Backend backend, const char* model, const char* language);
    NSString* transcribe(const std::vector<float>& samples, const char* language) const;
};

bool LoadedModel::load(Backend backend, const char* model, const char* language) {
    // No plugin cache writes or ggml debugger subprocess, even on an internal abort.
    if (setenv("GGML_METAL_PIPELINE_CACHE_DISABLE", "1", 1) != 0 ||
        setenv("GGML_NO_BACKTRACE", "1", 1) != 0) return false;
    crispasr_set_gpu_backend_pref("metal");
    if (backend == Backend::v2) {
        auto params = cohere_v2_context_default_params();
        params.verbosity = 0;
        v2.reset(cohere_v2_init_from_file(model, params));
        return bool(v2);
    }
    auto params = cohere_context_default_params();
    params.verbosity = 0;
    // Match ggml's reduction capability check. Without reductions, the legacy
    // graph's tensor views can lose their Metal buffers across CPU/GPU splits.
    // Use the same model on the CPU instead of attempting partial GPU offload.
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    params.use_gpu = [device supportsFamily:MTLGPUFamilyApple7] || [device supportsFamily:MTLGPUFamilyMetal3];
    legacy.reset(cohere_init_from_file(model, params));
    if (!legacy) return false;
    // Refuse a language mismatch instead of letting the backend substitute one.
    const int count = cohere_n_supported_languages(legacy.get());
    for (int i = 0; i < count; ++i) {
        const char* supported = cohere_supported_language(legacy.get(), i);
        if (supported && strcmp(supported, language) == 0) return true;
    }
    return count <= 0;
}

NSString* LoadedModel::transcribe(const std::vector<float>& samples, const char* language) const {
    if (legacy) {
        std::unique_ptr<char, decltype(&free)> text(
            cohere_transcribe(legacy.get(), samples.data(), static_cast<int>(samples.size()), language), free);
        return text ? [NSString stringWithUTF8String:text.get()] : nil;
    }
    auto* transcript = cohere_v2_transcribe_with_timestamps(
        v2.get(), samples.data(), static_cast<int>(samples.size()), language, "verbatim", false);
    std::unique_ptr<cohere_v2_result, decltype(&cohere_v2_result_free)> result(transcript, cohere_v2_result_free);
    return result && result->text ? [NSString stringWithUTF8String:result->text] : nil;
}

bool validModelFile(const char* path, off_t bytes) {
    if (!path) return false;
    // Only the host downloads/hashes the approved file in managed storage.
    File file(path);
    char magic[4];
    return file.size() == bytes && pread(file.fd, magic, sizeof(magic), 0) == sizeof(magic) &&
           memcmp(magic, "GGUF", sizeof(magic)) == 0;
}

NSString* transcribe(int version) {
    const bool preparing = version == 2;
    NSDictionary* request = readFrame(version, !preparing);
    if (request.count != (request[@"language"] ? 5 : 4) - (preparing ? 1 : 0)) return nil;
    const Model* choice = allowedModel(request[@"model"]);
    NSString* language = languageCode(request[@"language"]);
    if (!choice || !language || (choice->backend == Backend::legacy && [language isEqualToString:@"auto"])) return nil;
    id modelPath;
    if (preparing) {
        // A setup frame has no audio. Any extra field fails the count check above.
        modelPath = request[@"modelPath"];
    } else {
        id settings = request[@"settings"];
        if (![settings isKindOfClass:NSDictionary.class] || [settings count] != 1) return nil;
        modelPath = settings[@"modelPath"];
    }
    const char* model = localPath(modelPath, 512);
    if (!validModelFile(model, choice->bytes)) return nil;

    LoadedModel loaded;
    NSDictionary* audioFrame = request;
    if (preparing) {
        if (!loaded.load(choice->backend, model, language.UTF8String)) return nil;
        if (fputs("{\"version\":2,\"ready\":true}\n", stdout) == EOF || fflush(stdout) != 0) return nil;
        audioFrame = readFrame(2, true);
        if (audioFrame.count != 2) return nil;
    }
    const char* audio = localPath(audioFrame[@"audioPath"], PATH_MAX - 1);
    bool silent;
    std::vector<float> samples;
    if (!audio || !readWAV(audio, samples, silent)) return nil;
    if (silent) return @"";
    if (!preparing && !loaded.load(choice->backend, model, language.UTF8String)) return nil;
    return loaded.transcribe(samples, language.UTF8String);
}

int reply(NSString* text, int version) {
    if (text) {
        NSData* json = [NSJSONSerialization dataWithJSONObject:@{@"version": @(version), @"text": text} options:0 error:nil];
        if (json && json.length < maxResponse && !memchr(json.bytes, '\n', json.length)) {
            return fwrite(json.bytes, 1, json.length, stdout) == json.length && fputc('\n', stdout) != EOF ? 0 : 1;
        }
    }
    return fprintf(stdout, "{\"version\":%d,\"error\":\"transcription_failed\"}\n", version) >= 0 ? 0 : 1;
}
} // namespace

int main(int argc, char** argv) {
    if (argc != 1 && (argc != 2 || strcmp(argv[1], "--prepare-take") != 0)) return 1;
    const int version = argc == 2 ? 2 : 1;
    @autoreleasepool {
        NSString* text = nil;
        try {
            text = transcribe(version);
        } catch (const std::exception&) {
            // Keep implementation details out of the protocol response.
        }
        return reply(text, version);
    }
}
