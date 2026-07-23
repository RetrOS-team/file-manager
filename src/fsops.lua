-- Every call into the sandboxed filesystem, wrapped so a failure is a value.
--
-- The fs_* bindings raise on any error -- a missing directory, a name the sandbox
-- rejects, a full disk. An unhandled raise inside tick() takes the whole app down, and a
-- file manager that dies because the user clicked a folder that was deleted a second ago
-- is not a file manager. So nothing here calls retros.fs_* outside a pcall, and every
-- function returns `ok, message` for the status bar to show.

local paths = require("paths")

local M = {}

--- Strip the "src/foo.lua:12: " that Lua prepends to an error, leaving the sentence the
--- core actually wrote.
local function reason(err)
    local text = tostring(err)
    return (text:gsub("^.-%.lua:%d+:%s*", ""))
end

local function guard(fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then return true end
    return false, reason(err)
end

--- List `dir`, metadata included.
---
--- One call: `fs_list` rows carry the modification time, so the date column costs no
--- extra stat per row.
function M.list(dir, show_hidden)
    local ok, rows = pcall(retros.fs_list, dir)
    if not ok then return nil, reason(rows) end

    local out = {}
    for _, row in ipairs(rows) do
        if show_hidden or row.name:sub(1, 1) ~= "." then
            out[#out + 1] = {
                name = row.name,
                path = paths.join(dir, row.name),
                is_dir = row.is_dir,
                size = row.size,
                modified = row.modified or 0,
            }
        end
    end
    return out
end

function M.exists(path)
    local ok, found = pcall(retros.fs_exists, path)
    return ok and found
end

function M.is_dir(path)
    local ok, stat = pcall(retros.fs_stat, path)
    return ok and stat ~= nil and stat.is_dir
end

--- A name that is free in `dir`, derived from `name` by inserting " (copy)" before the
--- extension. Pasting into the source directory is a normal thing to do and must not be
--- allowed to silently overwrite the original.
function M.unique_name(dir, name)
    if not M.exists(paths.join(dir, name)) then return name end
    local stem, ext = paths.split_ext(name)
    for n = 1, 99 do
        local candidate = n == 1 and (stem .. " (copy)" .. ext)
            or string.format("%s (copy %d)%s", stem, n, ext)
        if not M.exists(paths.join(dir, candidate)) then return candidate end
    end
    return nil
end

--- The single judge of a name, for both "create this" and "rename to this".
---
--- Two reasons it is one function rather than a check at each call site: the sandbox
--- rejects a separator or a traversal component with an io error that names a path the
--- user never typed, and the host filesystem accepts names -- " x", "x." -- that it then
--- cannot reliably round-trip. Refusing early means the message is a sentence about the
--- name instead of a diagnostic about a syscall.
---
--- `dir` is optional; passing it folds the "already taken" case in here too, so a caller
--- never has to remember that a valid name can still be an impossible one. Note this
--- makes a leading dot illegal, so the app creates no hidden files: showing them is a
--- view option, but a name you cannot see afterwards is a name you cannot fix.
function M.validate_name(name, dir)
    if type(name) ~= "string" or name:match("^%s*$") then
        return false, "name cannot be empty"
    end
    if name:find("[/\\]") then return false, "names cannot contain / or \\" end
    if name:find("\0", 1, true) then return false, "names cannot contain a null byte" end
    if name == "." or name == ".." then return false, ". and .. are reserved" end
    if name:match("^[%s.]") then return false, "names cannot begin with a space or a dot" end
    if name:match("[%s.]$") then return false, "names cannot end with a space or a dot" end
    if dir and M.exists(paths.join(dir, name)) then
        return false, name .. " already exists here"
    end
    return true
end

--- Create an empty file. `fs_write` is the only way to make one: there is no fs_create,
--- and writing zero bytes is exactly what "new empty document" means.
function M.touch(path)
    return guard(retros.fs_write, path, "")
end

function M.mkdir(path)
    return guard(retros.fs_mkdir, path)
end

function M.rename(from, to)
    return guard(retros.fs_rename, from, to)
end

function M.copy(from, to)
    return guard(retros.fs_copy, from, to)
end

function M.delete(path)
    return guard(retros.fs_delete, path)
end

return M
