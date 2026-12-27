local logger = require("logger")
local millennium = require("millennium")

local ffi = require("ffi")
local json = require("json")

ffi.cdef[[
typedef int BOOL;
typedef unsigned long DWORD;
typedef long LONG;
typedef unsigned long ULONG;
typedef void* HANDLE;
typedef void* HWND;
typedef const wchar_t* LPCWSTR;
typedef wchar_t WCHAR;
// Pointer-sized on x64 (LLP64) — must NOT be `unsigned long` (4 bytes) or the Win32 structs misalign.
typedef uintptr_t ULONG_PTR;
typedef intptr_t LONG_PTR;
typedef LONG_PTR LPARAM;
typedef unsigned int UINT;
typedef long HRESULT;
typedef int INT;
// Pointer-sized too (8 bytes on x64) — keeps WINDOWCOMPOSITIONATTRIBDATA correctly sized.
typedef uintptr_t SIZE_T;
typedef char CHAR;
typedef CHAR *LPSTR;

HANDLE CreateToolhelp32Snapshot(DWORD dwFlags, DWORD th32ProcessID);
BOOL Process32FirstW(HANDLE hSnapshot, void* lppe);
BOOL Process32NextW(HANDLE hSnapshot, void* lppe);
BOOL CloseHandle(HANDLE hObject);

typedef struct {
    DWORD dwSize;
    DWORD cntUsage;
    DWORD th32ProcessID;
    ULONG_PTR th32DefaultHeapID;
    DWORD th32ModuleID;
    DWORD cntThreads;
    DWORD th32ParentProcessID;
    LONG pcPriClassBase;
    DWORD dwFlags;
    WCHAR szExeFile[260];
} PROCESSENTRY32W;

static const int TH32CS_SNAPPROCESS = 0x00000002;

// Walk windows with GetTopWindow/GetWindow (pure loop) — never EnumWindows with an FFI callback,
// which crashes the Millennium Lua VM.
HWND GetTopWindow(HWND hWndParent);
HWND GetWindow(HWND hWnd, UINT uCmd);
DWORD GetWindowThreadProcessId(HWND hWnd, DWORD* lpdwProcessId);
BOOL IsWindow(HWND hWnd);
BOOL IsWindowVisible(HWND hWnd);
int WideCharToMultiByte(UINT CodePage, DWORD dwFlags, const WCHAR *lpWideCharStr, int cchWideChar, char *lpMultiByteStr, int cbMultiByte, const char *lpDefaultChar, int *lpUsedDefaultChar);
HRESULT DwmSetWindowAttribute(HWND hwnd, DWORD dwAttribute, void* pvAttribute, DWORD cbAttribute);
typedef struct { int cxLeftWidth; int cxRightWidth; int cyTopHeight; int cyBottomHeight; } MARGINS;
HRESULT DwmExtendFrameIntoClientArea(HWND hWnd, const MARGINS* pMarInset);

typedef enum _WINDOWCOMPOSITIONATTRIB {
    WCA_ACCENT_POLICY = 19
} WINDOWCOMPOSITIONATTRIB;

typedef struct _ACCENTPOLICY {
    INT nAccentState;
    INT nFlags;
    DWORD nColor;
    INT nAnimationId;
} ACCENTPOLICY;

typedef struct _WINDOWCOMPOSITIONATTRIBDATA {
    WINDOWCOMPOSITIONATTRIB nAttribute;
    void* pData;
    SIZE_T ulDataSize;
} WINDOWCOMPOSITIONATTRIBDATA;

BOOL SetWindowCompositionAttribute(HWND hWnd, WINDOWCOMPOSITIONATTRIBDATA* data);
typedef struct { LONG left; LONG top; LONG right; LONG bottom; } RECT;
BOOL GetWindowRect(HWND hWnd, RECT* lpRect);
int GetWindowTextW(HWND hWnd, WCHAR* lpString, int nMaxCount);
unsigned long long GetTickCount64(void);
]]

local C = ffi.C
local user32 = ffi.load("user32")
local dwmapi = ffi.load("dwmapi")

local CP_UTF8 = 65001
local TH32CS_SNAPPROCESS = 0x00000002
local WCA_ACCENT_POLICY = 19
local ACCENT_ENABLE_BLURBEHIND = 3
local ACCENT_FLAG_ENABLE_BLURBEHIND = 0x20
local DWMWA_WINDOW_CORNER_PREFERENCE = 33
local DWMWCP_ROUND = 2

local IS_CORNER_PREFERENCE_COMPATIBLE = true
local IS_BLUR_BEHIND_COMPATIBLE = true

local GW_HWNDNEXT = 2

-- Throttle: never run PatchAllWindows more than once every PATCH_THROTTLE_MS.
local last_patch_time = 0
local PATCH_THROTTLE_MS = 3000

-- Hard cap on window iteration. Desktop Z-order is typically <1k top-level windows;
-- 10k is a safety net against any future Win11 weirdness producing a cyclic list.
local MAX_WINDOW_ITER = 10000

-- Skip short windows (notification toasts are ~50-250px tall). They are transient and get
-- moved around by other plugins, so patching them races and can crash; they don't need a
-- backdrop anyway. Real windows (main client, dialogs) are taller than this.
local MIN_PATCH_HEIGHT = 320
local g_rect = ffi.new("RECT")
-- Only visible windows count: Steam's menus (and the Supernav popups) are also short, but they
-- sit hidden until opened and nothing moves them, so they are patched and keep their blur.
local function is_toast_sized(hwnd)
    if user32.IsWindowVisible(hwnd) == 0 then return false end
    if user32.GetWindowRect(hwnd, g_rect) == 0 then return false end  -- can't measure: don't skip
    local h = g_rect.bottom - g_rect.top
    return h > 0 and h < MIN_PATCH_HEIGHT
end

-- Reused cdata buffers for the window walk. Per-call ffi.new (esp. in pid_of, which runs for EVERY
-- window) piles up GC pressure, and that is what tickles the Millennium Lua-VM bug (NULL+0x91)
-- during bursts of windows. These are NOT in the blur path, so reusing them can't affect the blur.
local g_pid_out     = ffi.new("DWORD[1]")
local g_name_buf    = ffi.new("char[260]")
local g_corner_pref = ffi.new("int[1]", DWMWCP_ROUND)
local g_no_margins  = ffi.new("MARGINS", {0, 0, 0, 0})
local g_full_frame  = ffi.new("MARGINS", {-1, -1, -1, -1})

-- "Same glass with or without focus" (on by default). Off restores the previous look:
-- acrylic over Steam's own extended frame, which turns darker while the window is active.
local g_steady_glass = true

local function settings_path()
    return millennium.get_install_path() .. "/plugins/kitsune-mica/settings.json"
end

local function load_settings()
    local f = io.open(settings_path(), "r")
    if not f then return end
    local data = f:read("*a")
    f:close()
    local ok, parsed = pcall(json.decode, data)
    if ok and type(parsed) == "table" and type(parsed.steady_glass) == "boolean" then
        g_steady_glass = parsed.steady_glass
    end
end
pcall(load_settings)

-- cast wchar to utf8 string. 
-- 260 == MAX_PATH, we assume steam is not running from a path longer than that.
-- that is likely a safe assumption (I hope).
local function wchar_to_utf8(wstr)
    local res = C.WideCharToMultiByte(CP_UTF8, 0, wstr, -1, g_name_buf, 260, nil, nil)
    if res == 0 then return nil end
    return ffi.string(g_name_buf)
end

-- Toast windows ("notificationtoasts_<id>", plus the "monitoridentifier" overlay) are skipped
-- by title, since toast plugins can make them taller than MIN_PATCH_HEIGHT. A toast plugin that
-- wants the glass opts in by putting MICA_MARKER in the window's title (document.title in the
-- toast) and then calling PatchMarkedWindows; marked windows are patched whatever their size.
local MICA_MARKER = "[mica]"
local g_title_buf = ffi.new("WCHAR[128]")
local SKIP_TITLE_PREFIXES = { "notificationtoasts", "monitoridentifier" }

local function window_title(hwnd)
    local n = user32.GetWindowTextW(hwnd, g_title_buf, 128)
    if n <= 0 then return nil end
    return wchar_to_utf8(g_title_buf)
end

local function is_marked_title(title)
    return title ~= nil and title:find(MICA_MARKER, 1, true) ~= nil
end

local function is_skipped_title(title)
    if not title then return false end
    for _, prefix in ipairs(SKIP_TITLE_PREFIXES) do
        if title:sub(1, #prefix) == prefix then return true end
    end
    return false
end

-- true when the window gets the glass.
local function should_patch(hwnd, marked_only)
    local title = window_title(hwnd)
    if is_marked_title(title) then return true end
    if marked_only then return false end
    if is_skipped_title(title) then return false end
    return not is_toast_sized(hwnd)
end

-- find all process IDs matching the given executable name (case insensitive)
local function find_pids_by_name(exe_name)
    local pids = {}
    local snap = C.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if snap == ffi.cast("HANDLE", -1) then
        logger:error("CreateToolhelp32Snapshot failed")
        return pids
    end
    local success, result = pcall(function()
        local entry = ffi.new("PROCESSENTRY32W")
        entry.dwSize = ffi.sizeof(entry)

        local ok = C.Process32FirstW(snap, entry)
        while ok ~= 0 do
            local name = wchar_to_utf8(entry.szExeFile)
            if name then
                if name:lower() == exe_name:lower() then
                    table.insert(pids, tonumber(entry.th32ProcessID))
                end
            end
            ok = C.Process32NextW(snap, entry)
        end
        return pids
    end)
    C.CloseHandle(snap) -- Always cleanup handle
    if not success then
        logger:error("Error during process enumeration: " .. tostring(result))
        return {}
    end
    return result
end

local function EnableBlurBehind(hwnd)
    local policy = ffi.new("ACCENTPOLICY")
    -- Plain blur-behind (3), not acrylic (4): Windows darkens acrylic while the window is active,
    -- so Steam turned darker on every click and lighter again when it lost focus.
    policy.nAccentState = g_steady_glass and ACCENT_ENABLE_BLURBEHIND or 4
    policy.nFlags = ACCENT_FLAG_ENABLE_BLURBEHIND
    policy.nColor = 0x00000000
    policy.nAnimationId = 0

    local data = ffi.new("WINDOWCOMPOSITIONATTRIBDATA")
    data.nAttribute = WCA_ACCENT_POLICY
    data.pData = ffi.cast("void*", ffi.cast("ACCENTPOLICY*", policy))
    data.ulDataSize = ffi.sizeof(policy)

    local ok
    local s, fn = pcall(function() return user32.SetWindowCompositionAttribute end)
    if s and fn ~= nil then
        ok = fn(hwnd, data)
    else
        ok = C.SetWindowCompositionAttribute(hwnd, data)
    end
    return ok ~= 0
end

local function EnableRoundedCorners(hwnd)
    local hr = dwmapi.DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, g_corner_pref, ffi.sizeof(g_corner_pref))
    return hr == 0
end

local function PatchWindowContext(hwnd)
    -- Skip if the window died since the PID lookup; a DWM call on a freed HWND access-violates.
    if user32.IsWindow(hwnd) == 0 then return end
    if IS_CORNER_PREFERENCE_COMPATIBLE then
        local ok = EnableRoundedCorners(hwnd)
        if not ok then logger:error("EnableRoundedCorners failed") end
    end

    -- Steam extends the window frame over the whole client area. That frame is drawn with
    -- Windows' active/inactive caption material, so the window turned darker and greyer every
    -- time it gained focus (and lighter when a menu or the taskbar took it). With no extended
    -- frame only the blur below shows, the same in both states.
    if user32.IsWindow(hwnd) == 0 then return end
    dwmapi.DwmExtendFrameIntoClientArea(hwnd, g_steady_glass and g_no_margins or g_full_frame)

    if user32.IsWindow(hwnd) == 0 then return end
    if IS_BLUR_BEHIND_COMPATIBLE then
        local ok = EnableBlurBehind(hwnd)
        if not ok then logger:error("EnableBlurBehind failed") end
    end
end

-- Get the PID owning a given top-level window. Returns 0 on error/invalid.
local function pid_of(hwnd)
    if hwnd == nil then return 0 end
    -- IsWindow returns BOOL; treat 0 as invalid.
    if user32.IsWindow(hwnd) == 0 then return 0 end
    local tid = C.GetWindowThreadProcessId(hwnd, g_pid_out)
    if tid == 0 then return 0 end
    return tonumber(g_pid_out[0]) or 0
end

local function patch_windows(marked_only)
    local targets = find_pids_by_name("steamwebhelper.exe")
    if #targets == 0 then
        logger:info("[PatchAllWindows] No steamwebhelper.exe processes found.")
        return false
    end

    -- Build a O(1) PID lookup table.
    local target_set = {}
    for _, pid in ipairs(targets) do target_set[pid] = true end

    -- Walk top-level windows in Z-order (pure loop, no FFI callback).
    local hwnd = user32.GetTopWindow(nil)
    local visited = 0
    local patched = 0

    while hwnd ~= nil and visited < MAX_WINDOW_ITER do
        visited = visited + 1
        local pid = pid_of(hwnd)
        if pid ~= 0 and target_set[pid] and should_patch(hwnd, marked_only) then
            local ok, err = pcall(PatchWindowContext, hwnd)
            if ok then
                patched = patched + 1
            else
                logger:error(string.format("[PatchAllWindows] Patch failed: %s", tostring(err)))
            end
        end
        hwnd = user32.GetWindow(hwnd, GW_HWNDNEXT)
    end

    if visited >= MAX_WINDOW_ITER then
        logger:error(string.format("[PatchAllWindows] Hit MAX_WINDOW_ITER (%d) — Z-order walk truncated.", MAX_WINDOW_ITER))
    end

    return true
end

function PatchAllWindows()
    -- Wall-clock milliseconds. os.clock() is CPU time: with Steam mostly idle it advances far slower
    -- than real time, so "3 s" could block patches for minutes and new windows stayed unblurred.
    local now = tonumber(C.GetTickCount64())
    if (now - last_patch_time) < PATCH_THROTTLE_MS then return false end
    last_patch_time = now
    return patch_windows(false)
end

-- For toast plugins: patch only windows whose title carries MICA_MARKER. Its own short throttle,
-- so a toast is not left waiting behind PatchAllWindows' 3 s one.
local last_marked_time = 0
local MARKED_THROTTLE_MS = 250
function PatchMarkedWindows()
    local now = tonumber(C.GetTickCount64())
    if (now - last_marked_time) < MARKED_THROTTLE_MS then return false end
    last_marked_time = now
    return patch_windows(true)
end

function GetSteadyGlass()
    return g_steady_glass and "true" or "false"
end

function SetSteadyGlass(enabled)
    g_steady_glass = (enabled == true or enabled == "true")
    local f = io.open(settings_path(), "w")
    if f then
        f:write(json.encode({ steady_glass = g_steady_glass }))
        f:close()
    end
    last_patch_time = 0  -- apply right away, past the throttle
    PatchAllWindows()
    return GetSteadyGlass()
end

local function on_load()
    logger:info("Kitsune Mica loaded with Millennium " .. millennium.version())
    millennium.ready()
end

local function on_unload()
    logger:info("Plugin unloaded")
end

local function on_frontend_loaded()
    logger:info("Frontend loaded")
    -- Patch existing windows (incl. the main one, created before the JS hook installs).
    PatchAllWindows()
end

-- Steam shows its window seconds before any plugin frontend runs (Millennium#1039), so the default
-- look flashes at startup. This patch goes into Steam's own CreatePopup and puts the stylesheets
-- that frontend/earlyTheme.ts remembered into the main window while it is being created.
-- Keep the storage key, attribute, suffix and class names in step with that file. If a Steam update
-- changes CreatePopup the pattern stops matching, Steam runs unpatched and the frontend copy
-- still applies. No backslashes in the code: the patch engine reads them as group references.
local EARLY_THEME_JS = [[(w=>{try{
if(w.name==="SP Desktop_uid0"){
const s=JSON.parse(localStorage.getItem("kitsune-mica.early-theme")||"null"),d=w.document;
if(s&&s.links.length){
const n=s.styles.map(x=>Object.assign(d.createElement("style"),{textContent:x.css})).concat(
s.links.map(h=>Object.assign(d.createElement("link"),{rel:"stylesheet",href:h+"#kitsune-early"})));
n.forEach(e=>e.setAttribute("data-kitsune-early",""));
d.documentElement.classList.add("MillenniumWindow_MainSteamWindow","kitsune-mica");
d.head.append(...n)}}
}catch(e){}return w})]]

local PATCHES = {
    {
        file = "chunk~[0-9a-f]+[.]js",
        find = "[{]popup:[A-Za-z_]+,element:[A-Za-z_]+[.]document[.]getElementById[(]`popup_target`[)][}]",
        transforms = {
            { match = "popup:([A-Za-z_]+),", replace = "popup:" .. EARLY_THEME_JS .. "(\\1)," },
        },
    },
}

return {
    patches = PATCHES,
    on_frontend_loaded = on_frontend_loaded,
    on_load = on_load,
    on_unload = on_unload
}