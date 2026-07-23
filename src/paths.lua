-- Path arithmetic and the human-readable formatting that goes with it.
--
-- The sandbox has no path type: every fs_* call takes a string like "shared/a/b" and
-- rejects any ".." component outright (core/src/fs.rs). So "go up one level" cannot be
-- expressed as a path -- it has to be computed lexically here, before the call.

local M = {}

-- The reserved prefix the sandbox maps to user/data/shared/, i.e. the user's home.
-- Nothing above it is reachable, which makes it the root of every path this app builds.
M.ROOT = "shared"

function M.join(dir, name)
    if dir == nil or dir == "" then return name end
    return dir .. "/" .. name
end

--- The containing directory, or nil at the root of the shared area.
function M.parent(path)
    if path == M.ROOT then return nil end
    return path:match("^(.*)/[^/]+$")
end

function M.basename(path)
    return path:match("[^/]+$") or path
end

--- Lower-cased extension without the dot, "" when there is none.
function M.ext(name)
    local dot = name:match("^.+%.([%w_]+)$")
    return dot and dot:lower() or ""
end

--- The name without its extension, used when generating "file (copy).txt".
function M.split_ext(name)
    local stem, ext = name:match("^(.+)(%.[%w_]+)$")
    if stem then return stem, ext end
    return name, ""
end

--- True when `ancestor` is `path` itself or one of its parents. Guards the paste of a
--- directory into its own subtree, which would otherwise recurse until the disk fills.
function M.contains(ancestor, path)
    return path == ancestor or path:sub(1, #ancestor + 1) == ancestor .. "/"
end

--- Breadcrumb pieces, outermost first: { { name, path }, ... }.
function M.segments(path)
    local out, acc = {}, nil
    for part in path:gmatch("[^/]+") do
        acc = acc and (acc .. "/" .. part) or part
        -- The root is the user's home; "shared" is an implementation detail of the
        -- sandbox and means nothing to the person reading the path bar.
        out[#out + 1] = { name = (acc == M.ROOT) and "Home" or part, path = acc }
    end
    return out
end

function M.human_size(bytes)
    if bytes < 1024 then return string.format("%d B", bytes) end
    local value, units = bytes / 1024, { "KB", "MB", "GB", "TB" }
    for i = 1, #units do
        if value < 1024 or i == #units then
            return string.format(value < 10 and "%.1f %s" or "%.0f %s", value, units[i])
        end
        value = value / 1024
    end
end

--- The widest string `M.date` can return, so a column can be sized from it instead of
--- from a guess that the ellipsis then eats.
M.DATE_SAMPLE = "0000-00-00 00:00"
M.DATE_SAMPLE_SHORT = "0000-00-00"

--- Format a Unix timestamp as "YYYY-MM-DD hh:mm", or as "YYYY-MM-DD" when `with_time` is
--- false -- a narrow column is better off dropping the clock than truncating the date.
---
--- Written out longhand because the Lua sandbox ships no `os` library (the whole thing
--- is stripped in runtime/lua_host.rs) and `retros` exposes no timestamp formatter --
--- only `now_iso8601`, which is always *now*. This is the civil-from-days algorithm with
--- the epoch shifted to 0000-03-01 so that the leap day lands at the end of the cycle.
function M.date(ts, with_time)
    -- fs.rs uses zero for "the platform would not say", not for 1970.
    if not ts or ts <= 0 then return "-" end

    local days, secs = ts // 86400, ts % 86400
    local z = days + 719468
    local era = (z >= 0 and z or z - 146096) // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153

    local day = doy - (153 * mp + 2) // 5 + 1
    local month = mp < 10 and mp + 3 or mp - 9
    local year = yoe + era * 400 + (month <= 2 and 1 or 0)

    if with_time == false then
        return string.format("%04d-%02d-%02d", year, month, day)
    end
    return string.format("%04d-%02d-%02d %02d:%02d", year, month, day, secs // 3600,
        (secs % 3600) // 60)
end

return M
