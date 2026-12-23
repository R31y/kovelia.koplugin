-- User-facing messages by code only: never show raw HTTP responses, credentials or stack traces.
local M = {}
M.BY_CODE = {
    AUTH_REQUIRED = "需要登录 Novelia", NETWORK_OFFLINE = "当前离线，已显示缓存内容",
    ACCOUNT_CHANGED = "账号已切换，请重新打开", ACCOUNT_MISMATCH = "账号与本机数据不匹配",
    CAPABILITY_UNVERIFIED = "写入能力尚未验证", VERIFYING = "正在验证登录，请稍候",
    CREDENTIALS_REQUIRED = "请输入账号和密码", FORBIDDEN = "没有访问权限", CHALLENGE_REQUIRED = "请先在网站完成验证",
    NOT_CACHED = "本机没有缓存", NO_CONFLICT = "没有续读冲突", FOLDER_MISSING = "收藏夹已不存在",
    NO_CHAPTER_TRANSLATION = "本话没有所选译源的译文", NO_TRANSLATION = "暂无译文",
    NO_SELECTED_TRANSLATION = "本作没有所选译源的译文", NO_VOLUME_TRANSLATION = "该卷暂无所选译源的译文",
    WENKU_BAIDU_ONLY = "文库不支持百度译文", WENKU_JA_UNSUPPORTED = "文库不支持日文原文下载",
    EMPTY_TRANSLATORS = "请至少选择一个译源", INVALID_LANGUAGE = "阅读语言设置无效",
    COVER_TOO_LARGE = "封面过大，已跳过", DISK_FULL = "存储空间不足", RATE_LIMITED = "请求过于频繁，请稍后重试",
    HTTP_ERROR = "网站请求失败，请稍后重试", TIMEOUT = "请求超时，请重试", INTERNAL_ERROR = "内部错误，请重试",
    PAUSED_UNKNOWN = "无法确认网站阅读记录开关", WRITE_UNCERTAIN = "尚未确认写入结果，将先核对网站记录",
    NOT_FOUND = "找不到所需内容", INVALID_REQUEST = "请求参数无效", INVALID_RESPONSE = "网站返回的数据格式有误",
    SUSPENDED = "设备已休眠，任务已暂停", CANCELLED = "操作已取消", SERVER_ERROR = "网站暂时不可用，请稍后重试",
    INVALID_URL = "网址无效", REDIRECT_REJECTED = "已拦截不受信任的跳转", UNSAFE_ASSET_URL = "已拦截不安全的图片地址",
    TLS_UNAVAILABLE = "无法建立安全连接", TLS_VERIFY_FAILED = "网站证书校验失败，请检查系统时间",
    UNSUPPORTED_PROXY = "不支持当前代理设置", UNSUPPORTED_ENCODING = "网站返回的编码不受支持",
    RESPONSE_TOO_LARGE = "网站返回的数据过大", JSON_TOO_LARGE = "网站返回的数据过大",
    NO_CHAPTER = "没有可用章节", EMPTY_CHAPTER = "本话正文为空", CHAPTER_TOO_LARGE = "章节内容过大",
    BOOK_TOO_LARGE = "电子书过大", PUBLICATION_EXISTS = "离线文件已存在", INVALID_FILE = "文件格式或校验有误",
    EPUB_BUILD_FAILED = "制作电子书失败", DOWNLOAD_FAILED = "下载失败，请重试", ASSET_FAILED = "插图下载失败",
    SCHEMA_UNSUPPORTED = "本机数据库版本不受支持", STORAGE_BUSY = "数据库正忙，请稍后重试",
    STORAGE_READ = "读取本机数据失败", STORAGE_WRITE = "保存本机数据失败", CACHE_CORRUPT = "缓存损坏，请重新获取",
    IPC_BACKPRESSURE = "后台任务繁忙，请稍后重试", WORKER_RESTARTED = "后台进程已重启，请重试",
    OOM = "内存不足", FAILED = "操作失败，请重试",
}
local function group(message, codes)
    for code in codes:gmatch("%S+") do M.BY_CODE[code] = message end
end
group("无法加载图片", "BB_TOO_LARGE BLITBUFFER_UNAVAILABLE COVER_DECODE COVER_FORMAT COVER_METADATA COVER_MISSING ILLUSTRATION_DECODE INVALID_ASSET INVALID_BB NONCANONICAL_BB UNSUPPORTED_BB_TYPE")
group("数据库不可用", "DB_BUSY DB_CORRUPT DB_EXEC_FAILED DB_INIT_FAILED DB_JOURNAL_FAILED DB_OPEN_FAILED DB_READONLY DB_READ_FAILED DB_TX_FAILED DB_WRITE_FAILED SQLITE_UNAVAILABLE")
group("本机存储异常", "BLOB_CONSUMED CLOSE_FAILED FILESYSTEM_UNAVAILABLE FSYNC_FAILED INVALID_BIND INVALID_BLOB INVALID_META INVALID_PATH SINK_FAILED STORAGE_CORRUPT STORAGE_DURABILITY STORAGE_INVALID STORAGE_UNAVAILABLE WRITE_ZERO")
group("无法读取内容", "ARCHIVE_UNAVAILABLE INVALID_CHAPTER INVALID_PUBLICATION INVALID_LEVEL INVALID_LIMIT")
group("网站返回的数据格式有误", "INVALID_HEADER HTTP_PROTOCOL_ERROR INVALID_JSON JSON_INVALID")
group("后台通信异常，请重试", "IPC_BROKEN IPC_FRAME_TOO_LARGE IPC_INVALID IPC_IO IPC_VERSION STAGED_RESULT_INVALID UNKNOWN_OP")
group("后台服务暂不可用", "CLOCK_UNAVAILABLE WORKER_FAILED WORKER_NOT_RUNNING WORKER_SPAWN_FAILED WORKER_UNAVAILABLE UNAVAILABLE")
group("数据压缩或解压失败", "ZLIB_CLOSED ZLIB_COMPRESS_FAILED ZLIB_DATA_ERROR ZLIB_INIT_FAILED ZLIB_INPUT ZLIB_TRAILING_DATA ZLIB_TRUNCATED ZLIB_UNAVAILABLE ZSTD_COMPRESS_FAILED ZSTD_CORRUPT ZSTD_UNAVAILABLE")

function M.text(err)
    local code = type(err) == "table" and err.code or err
    return M.BY_CODE[code] or M.BY_CODE.FAILED
end
-- True for transient failures where the screen keeps its previous content and offers a retry.
function M.retryable(err)
    if type(err) ~= "table" then return false end
    if err.retryable ~= nil then return err.retryable == true end
    local c = err.code
    return c == "TIMEOUT" or c == "NETWORK_OFFLINE" or c == "RATE_LIMITED" or c == "STORAGE_BUSY" or c == "SERVER_ERROR"
end

-- "离线 · 显示缓存内容 · 更新于 3 小时前": the age of cached data shown while offline.
function M.age(fetched_at, now)
    if type(fetched_at) ~= "number" then return nil end
    local seconds = (now or os.time()) - fetched_at
    if seconds < 0 then return nil end
    if seconds < 60 then return "刚刚" end
    if seconds < 3600 then return math.floor(seconds / 60) .. " 分钟前" end
    if seconds < 86400 then return math.floor(seconds / 3600) .. " 小时前" end
    return math.floor(seconds / 86400) .. " 天前"
end
-- When something was written: an age while that says more than a date.
function M.when(at, now)
    if type(at) ~= "number" then return "" end
    if (now or os.time()) - at < 30 * 86400 then return M.age(at, now) or "刚刚" end
    return os.date("%Y-%m-%d", at)
end
function M.offline(fetched_at, now)
    local age = M.age(fetched_at, now)
    return age and ("离线 · 显示缓存内容 · 更新于 " .. age) or "离线 · 显示缓存内容"
end
return M
