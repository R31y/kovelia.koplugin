-- Cover images as stored: grayscale (BB8) thumbnails, ZSTD-compressed, at most MAX_W x MAX_H.
-- encode() decodes untrusted bytes with KOReader's native decoders (MuPDF; libwebp for WebP; both
-- decode the full source raster, bounded by ImageProbe.PIXEL_LIMIT), scales once, flattens onto
-- white (honouring each decoder's alpha convention) and compresses. It runs in the resident worker (no UI) or,
-- for EPUB packaging, in a forked task. decode() rebuilds a BB8 in about 0.1 ms.
local ImageProbe = require("kovelia.core.infra.image_probe")
local ZstdBB = require("kovelia.core.infra.zstd_bb")
local Hash = require("kovelia.core.infra.hash")

local CoverCodec = {}
CoverCodec.MAX_W, CoverCodec.MAX_H = 300, 450
CoverCodec.VARIANT = "grid"
CoverCodec.VERSION = 1

local function fail(code) return nil, {code = code, message = code, retryable = false} end

-- Stable cache key of a cover URL; nil for a missing or unacceptable URL.
function CoverCodec.key(url)
    if type(url) ~= "string" or url == "" then return nil, {code = "COVER_MISSING", message = "COVER_MISSING"} end
    if #url > 4096 or not url:match("^https://[%w%.%-]+/") or url:find("[%z\1-\32\127\\]") then
        return fail("COVER_METADATA")
    end
    return Hash.sha256(url)
end

local function fit(w, h, max_w, max_h)
    local ratio = math.min(1, max_w / w, max_h / h)
    return math.max(1, math.floor(w * ratio)), math.max(1, math.floor(h * ratio))
end

-- Still WebP decodes with libwebp's one-shot decoder into a single RGBA buffer (about half the
-- peak memory of the animation decoder, which keeps its own canvas and copies each frame).
local webp_lib
local function decode_webp_gray(bytes, stats)
    local ffi = require("ffi")
    if not webp_lib then
        pcall(ffi.cdef, "uint8_t* WebPDecodeRGBA(const uint8_t* data, size_t data_size, int* width, int* height);")
        pcall(ffi.cdef, "void WebPFree(void* ptr);")
        webp_lib = ffi.loadlib("webp", "7")
    end
    local w, h = ffi.new("int[1]"), ffi.new("int[1]")
    stats.decode_attempts = stats.decode_attempts + 1
    local rgba = webp_lib.WebPDecodeRGBA(ffi.cast("const uint8_t*", bytes), #bytes, w, h)
    if rgba == nil then return nil end -- e.g. animated: handled by the animation decoder
    stats.decode_successes = stats.decode_successes + 1
    local Blitbuffer = require("ffi/blitbuffer")
    local ok, gray = pcall(function()
        -- Borrowed view of libwebp's buffer (straight alpha, RGBA byte order = BBRGB32).
        local view = Blitbuffer.new(w[0], h[0], Blitbuffer.TYPE_BBRGB32, rgba, w[0] * 4)
        return assert(ZstdBB.flattenToBB8(view, {max_side = ImageProbe.SIDE_LIMIT}))
    end)
    webp_lib.WebPFree(rgba)
    if not ok then error(gray, 0) end
    return gray
end

-- JPEG straight to grayscale at the largest DCT scale (1/8, 1/4, 1/2, 1) not below the target, so a
-- 1737x2456 cover is decoded as 434x614 gray (0.27 MB) instead of a full RGB raster (12.8 MB).
-- nil when turbojpeg cannot (CMYK, damaged data): the MuPDF path below takes it.
local tj
local function turbojpeg()
    if tj ~= nil then return tj or nil end
    tj = false
    local ffi = require("ffi")
    local ok = pcall(function()
        require("ffi/turbojpeg_h")
        pcall(ffi.cdef, "typedef struct { int num; int denom; } kvl_tjscalingfactor;")
        pcall(ffi.cdef, "int kvl_tj3SetScalingFactor(void *handle, kvl_tjscalingfactor sf) __asm__(\"tj3SetScalingFactor\");")
        local lib = ffi.loadlib("turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg")
        local _ = lib.kvl_tj3SetScalingFactor
        tj = lib
    end)
    return ok and tj or nil
end

local SCALES = {8, 4, 2, 1}
local function decode_jpeg_gray(bytes, w, h, tw, th, stats)
    local lib = turbojpeg()
    if not lib then return nil end
    local ffi = require("ffi")
    local Blitbuffer = require("ffi/blitbuffer")
    -- From turbojpeg 3.2 tj3Init is a macro over tj3InitVersion (as in KOReader's ffi/jpeg.lua).
    local init = pcall(function() return lib.tj3Init ~= nil end) and lib.tj3Init
        or function(t) return lib.tj3InitVersion(t, lib.TURBOJPEG_VERSION_NUMBER) end
    local handle = init(lib.TJINIT_DECOMPRESS)
    if handle == nil then return nil end
    stats.decode_attempts = stats.decode_attempts + 1
    local gray
    local ok = pcall(function()
        local data = ffi.cast("const unsigned char*", bytes)
        assert(lib.tj3DecompressHeader(handle, data, #bytes) >= 0)
        local denom = 1
        for _, d in ipairs(SCALES) do
            if math.ceil(w / d) >= tw and math.ceil(h / d) >= th then denom = d; break end
        end
        assert(lib.kvl_tj3SetScalingFactor(handle, ffi.new("kvl_tjscalingfactor", {1, denom})) == 0)
        local sw, sh = math.ceil(w / denom), math.ceil(h / denom)
        gray = Blitbuffer.new(sw, sh, Blitbuffer.TYPE_BB8)
        assert(lib.tj3Decompress8(handle, data, #bytes, ffi.cast("unsigned char*", gray.data), gray.stride, lib.TJPF_GRAY) >= 0)
    end)
    lib.tj3Destroy(handle)
    if not ok then
        if gray then pcall(gray.free, gray) end
        return nil
    end
    stats.decode_successes = stats.decode_successes + 1
    return gray
end

-- A BB8 of tw x th, owned by the caller.
local function render_gray(bytes, mime, tw, th, w, h, stats)
    stats = stats or {decode_attempts = 0, decode_successes = 0}
    local Mupdf = require("ffi/mupdf")
    if mime == "image/jpeg" and w and h then
        local gray = decode_jpeg_gray(bytes, w, h, tw, th, stats)
        if gray then
            if gray:getWidth() == tw and gray:getHeight() == th then return gray end
            local ok, scaled = pcall(Mupdf.scaleBlitBuffer, gray, tw, th)
            if not ok or scaled ~= gray then pcall(gray.free, gray) end
            if ok then return scaled end
        end
    end
    if mime == "image/webp" then
        local gray = decode_webp_gray(bytes, stats)
        if not gray then
            -- libwebp yields straight alpha: flatten the (borrowed) frame first, then scale the gray copy.
            stats.decode_attempts = stats.decode_attempts + 1
            local doc = require("ffi/webp").fromData(bytes, #bytes)
            local ok, err = pcall(function()
                local frame = assert(doc:getFrameImage(1, true))
                stats.decode_successes = stats.decode_successes + 1
                gray = assert(ZstdBB.flattenToBB8(frame, {max_side = ImageProbe.SIDE_LIMIT}))
            end)
            pcall(doc.close, doc)
            if not ok then
                if gray then pcall(gray.free, gray) end
                error(err, 0)
            end
        end
        local ok, scaled = pcall(Mupdf.scaleBlitBuffer, gray, tw, th)
        if not ok or scaled ~= gray then pcall(gray.free, gray) end
        if not ok then error(scaled, 0) end
        return scaled
    end
    -- MuPDF decodes the full raster (up to four channels) before scaling: a JPEG the gray DCT decoder
    -- could not take goes there only within the full-raster limit of PNG.
    if mime == "image/jpeg" and w and h and w * h > ImageProbe.FORMAT_PIXEL_LIMIT["image/png"] then
        error("COVER_TOO_LARGE", 0)
    end
    -- MuPDF yields premultiplied alpha.
    stats.decode_attempts = stats.decode_attempts + 1
    local image = assert(Mupdf.renderImage(bytes, #bytes, tw, th))
    stats.decode_successes = stats.decode_successes + 1
    local ok, gray = pcall(ZstdBB.flattenToBB8, image, {premultiplied = true})
    pcall(image.free, image)
    if not ok or not gray then error("flatten", 0) end
    return gray
end

-- {w, h, bb_type, stride, decoded_bytes, bytes = zstd string} or nil, err.
function CoverCodec.encode(bytes, mime, opts)
    opts = opts or {}
    local w, h, code = ImageProbe.check(bytes, mime)
    if not w then return fail(code) end
    local tw, th = fit(w, h, opts.max_w or CoverCodec.MAX_W, opts.max_h or CoverCodec.MAX_H)
    local gray
    local ok, packed = pcall(function()
        gray = render_gray(bytes, mime, tw, th, w, h, opts.stats)
        return assert(ZstdBB.compressToString(gray))
    end)
    if gray then pcall(gray.free, gray) end
    if not ok and packed == "COVER_TOO_LARGE" then return fail("COVER_TOO_LARGE") end
    if not ok or type(packed) ~= "table" or type(packed.bytes) ~= "string" then return fail("COVER_DECODE") end
    return {w = packed.w, h = packed.h, bb_type = packed.bb_type, stride = packed.stride,
        decoded_bytes = packed.decoded_bytes, bytes = packed.bytes}
end

-- Illustration larger than max_w x max_h: decoded once, scaled to fit and written as an 8-bit grayscale
-- PNG at `path` (e-ink shows gray anyway). Returns {w, h} or nil, err.
function CoverCodec.illustration(bytes, mime, max_w, max_h, path)
    local w, h, code = ImageProbe.check(bytes, mime)
    if not w then return fail(code) end
    local tw, th = fit(w, h, max_w, max_h)
    local gray
    local ok, written = pcall(function()
        gray = render_gray(bytes, mime, tw, th, w, h)
        return CoverCodec.writePng(gray, path)
    end)
    if gray then pcall(gray.free, gray) end
    if not ok or not written then os.remove(path); return fail("ILLUSTRATION_DECODE") end
    return {w = tw, h = th}
end

-- A fresh BB8 owned by the caller, or nil and an error. err.corrupt is true only when the stored
-- data itself is bad (not for transient conditions such as memory or a missing native library).
local TRANSIENT = {OOM = true, ZSTD_UNAVAILABLE = true, BLITBUFFER_UNAVAILABLE = true}
function CoverCodec.decode(meta, bytes)
    if type(meta) ~= "table" or type(bytes) ~= "string" then return nil, {code = "INVALID_BLOB", corrupt = true} end
    local bb, e = ZstdBB.decompress(meta, bytes, #bytes)
    if bb then return bb end
    e = type(e) == "table" and e or {code = "COVER_DECODE"}
    e.corrupt = not TRANSIENT[e.code]
    return nil, e
end

-- Write a BB8 as an 8-bit grayscale PNG; true only when the encoder reports success.
function CoverCodec.writePng(bb, path)
    local ffi = require("ffi")
    if bb:getType() ~= require("ffi/blitbuffer").TYPE_BB8 or bb.stride ~= bb:getWidth() then return false end
    local ok, done = pcall(require("ffi/png").encodeToFile, path, ffi.cast("const unsigned char*", bb.data),
        bb:getWidth(), bb:getHeight(), 1)
    return ok and done == true
end

return CoverCodec
