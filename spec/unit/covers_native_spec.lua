local CoverCodec = require("kovelia.core.infra.cover_codec")
local ImageProbe = require("kovelia.core.infra.image_probe")
local ZstdBB = require("kovelia.core.infra.zstd_bb")

local function word(n)
    return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end
-- Structural PNG header for limit checks.
local function png(w, h, payload)
    local function chunk(kind, data) return word(#data) .. kind .. data .. "\0\0\0\0" end
    return "\137PNG\13\10\26\10" .. chunk("IHDR", word(w) .. word(h) .. "\8\2\0\0\0")
        .. chunk("IDAT", payload or "synthetic") .. chunk("IEND", "")
end
local function webp(w, h)
    local function le16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
    return "RIFF\0\0\0\0WEBPVP8 \0\0\0\0\0\0\0\157\1\42" .. le16(w) .. le16(h) .. "payload"
end

return function(t)
    t.test("A GIF: size read from its header and decoded", function()
        local gif = "GIF89a\1\0\1\0\128\0\0\0\0\0\255\255\255!\249\4\1\0\0\0\0,\0\0\0\0\1\0\1\0\0\2\2D\1\0;"
        local w, h = ImageProbe.check(gif, "image/gif"); t.eq(w, 1); t.eq(h, 1)
        local packed = CoverCodec.encode(gif, "image/gif")
        t.ok(packed and packed.w >= 1, "decoded")
    end)

    t.test("Cover size, format, animation and pixel limits are checked from the header", function()
        local cases = {
            {string.rep("x", 16 * 1024 * 1024 + 1), "image/png", "COVER_TOO_LARGE"},
            {png(8193, 1), "image/png", "COVER_TOO_LARGE"},
            {png(4097, 4096), "image/png", "COVER_TOO_LARGE"},
            {png(1, 1), "image/jpeg", "COVER_FORMAT"},
            {"GIF89a\1\0\1\0", "image/gif", "COVER_FORMAT"},
            {"GIF89a\160\15\160\15\128\0\0", "image/gif", "COVER_TOO_LARGE"},
            {(png(1, 1):gsub("IDAT", "acTL")), "image/png", "COVER_FORMAT"},
        }
        for _, case in ipairs(cases) do
            local w, _, code = ImageProbe.check(case[1], case[2]); t.eq(w, nil); t.eq(code, case[3])
            local enc, e = CoverCodec.encode(case[1], case[2]); t.eq(enc, nil); t.eq(e.code, case[3])
        end
        local w, h = ImageProbe.check(webp(2400, 3400), "image/webp"); t.eq(w, 2400); t.eq(h, 3400)
        local _, _, webp_big = ImageProbe.check(webp(2900, 4215), "image/webp"); t.eq(webp_big, "COVER_TOO_LARGE")
        local _, _, png_big = ImageProbe.check(png(3000, 3000), "image/png"); t.eq(png_big, "COVER_TOO_LARGE")
        local function le24(n) return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256) end
        local function vp8x(flags) return "RIFF\0\0\0\0WEBPVP8X\10\0\0\0" .. string.char(flags) .. "\0\0\0" .. le24(399) .. le24(599) .. "payload" end
        t.eq(ImageProbe.check(vp8x(0), "image/webp"), 400)
        local _, _, anim = ImageProbe.check(vp8x(2), "image/webp"); t.eq(anim, "COVER_FORMAT")
        local tw, th = ImageProbe.check(png(1728, 2304) .. "\0\0\0\12trailing-meta", "image/png"); t.eq(tw, 1728); t.eq(th, 2304)
        local _, _, big = ImageProbe.check(webp(4200, 4200), "image/webp"); t.eq(big, "COVER_TOO_LARGE")
    end)

    -- A real Novelia (Amazon) cover goes through probe -> gray downscale -> BB8+ZSTD -> decode.
    t.test("A real wenku JPEG cover round-trips through BB8+ZSTD at grid size", function()
        local sample = os.getenv("KOVELIA_COVER_SAMPLE")
        if not ZstdBB.available() then t.skip("libzstd unavailable", true) end
        if not sample then t.skip("KOVELIA_COVER_SAMPLE not set") end
        local f = assert(io.open(sample, "rb")); local bytes = f:read("*a"); f:close()
        local packed = assert(CoverCodec.encode(bytes, "image/jpeg"))
        t.ok(packed.w <= CoverCodec.MAX_W and packed.h <= CoverCodec.MAX_H)
        t.ok(#packed.bytes < packed.decoded_bytes, "ZSTD must shrink the BB8 block")
        local bb = assert(CoverCodec.decode(packed, packed.bytes))
        t.eq(bb:getWidth(), packed.w); t.eq(bb:getHeight(), packed.h)
        bb:free()
        local _, corrupt = CoverCodec.decode(packed, packed.bytes:sub(1, 16))
        t.ok(corrupt and corrupt.corrupt)
    end)
end
