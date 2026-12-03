#import "GeneratedPluginRegistrant.h"

#import "bridge_generated.h"

#include <stddef.h>
#include <stdint.h>

typedef int32_t (*LumeIosDecodeFn)(
    uintptr_t surface_handle,
    int32_t codec_type,
    const uint8_t * _Nullable data,
    size_t len,
    int32_t * _Nullable out_width,
    int32_t * _Nullable out_height
);

typedef int32_t (*LumeIosPresentRgbaFn)(
    uintptr_t surface_handle,
    const uint8_t * _Nullable data,
    size_t len,
    int32_t width,
    int32_t height,
    int32_t bytes_per_row
);

typedef void (*LumeIosResetDecoderFn)(uintptr_t surface_handle);

void lume_ios_register_video_callbacks(
    LumeIosDecodeFn _Nullable decode_fn,
    LumeIosPresentRgbaFn _Nullable present_rgba_fn,
    LumeIosResetDecoderFn _Nullable reset_fn
);
