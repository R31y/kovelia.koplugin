-- Logical sizes (scale with Screen:scaleBySize); the column count follows physical width.
local T = {
    FONT = {title = 26, section = 18, book_title = 16, body = 14, meta = 12, min = 12},
    SPACE = {xs = 4, s = 8, m = 12, l = 16, xl = 24}, MARGIN = 18,
    HIT_MIN = 44, HIT = 48, HIT_PRIMARY = 52, ICON = 24,
}

function T.gridColumns(width_px, height_px, dpi, density)
    local short = math.min(width_px, height_px)
    local inches = short / (dpi and dpi > 0 and dpi or 160)
    local cols = inches >= 5.5 and 4 or 3
    cols = math.floor(cols * width_px / short + 0.5)
    if density == "compact" then cols = cols + 1 elseif density == "comfortable" then cols = cols - 1 end
    local available = width_px * 600 / short - 2 * T.MARGIN
    return math.max(1, math.min(cols, math.floor(available / T.HIT_MIN)))
end

return T
