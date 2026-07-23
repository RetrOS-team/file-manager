-- Cut and copy through the one clipboard every package shares.
--
-- WIRE FORMAT -- a verb line, then one path per line, no trailing newline:
--
--     retros-files:copy
--     shared/Documents/notes.txt
--
--     retros-files:cut
--     shared/Documents/notes.txt
--     shared/Pictures/map.png
--
-- The first line is the verb; every line after it is a path. Nothing else is in the
-- buffer, so an app that knows nothing about this format still gets something useful:
-- `clip get` in the console prints the paths one per line, and pasting into the editor
-- drops a list you can read. That is the reason the paths are whole lines by themselves
-- rather than arguments on the header line, and the reason several of them are just more
-- lines rather than a separator character some path could contain.
--
-- One path is the same format with one line after the verb, so the shape did not change
-- when the views learned to select more than one item at a time -- an older reader that
-- takes the second line and stops still gets a path it can use.
--
-- The clipboard is a shared resource with no schema and no owner, so *anything* may be in
-- it -- a sentence, a URL, half a config file. Everything that is not this format is
-- plain text: `take` returns nil and a reason, and the caller is expected to say so
-- rather than guess at a path.

local paths = require("paths")

local M = {}

local PREFIX = "retros-files:"

--- Put `list` -- one path, or many -- on the clipboard under `mode` ("copy" or "cut").
function M.put(mode, list)
    if #list == 0 then return false end
    local ok = pcall(retros.clipboard_set,
        PREFIX .. mode .. "\n" .. table.concat(list, "\n"))
    return ok
end

--- What is on the clipboard, if it is one of ours.
---
--- Returns `{ mode, paths, name }` -- `name` being what to call the lot in one line of
--- status bar -- or nil plus a sentence for the status bar. The cut/copy distinction is
--- not resolved here: a cut is only a move once it has been pasted, and until then the
--- files are still where they were.
function M.take()
    local ok, text = pcall(retros.clipboard_get)
    if not ok or type(text) ~= "string" or text == "" then
        return nil, "the clipboard is empty"
    end

    -- Compared as a literal, not as a pattern: the prefix contains a dash, which a Lua
    -- pattern would read as a quantifier and quietly match nothing.
    if text:sub(1, #PREFIX) ~= PREFIX then
        return nil, "the clipboard holds text, not a file"
    end
    local mode, rest = text:sub(#PREFIX + 1):match("^(%a+)\n(.+)$")
    if not mode or (mode ~= "copy" and mode ~= "cut") then
        return nil, "the clipboard holds text, not a file"
    end

    local list = {}
    local outside = false
    for line in (rest .. "\n"):gmatch("(.-)\n") do
        if line ~= "" then
            -- A path outside the shared area cannot be read, let alone moved; dropping it
            -- here beats offering a Paste that can only half work.
            if paths.contains(paths.ROOT, line) then
                list[#list + 1] = line
            else
                outside = true
            end
        end
    end
    if #list == 0 then
        return nil, outside and "the copied path is outside Home"
            or "the clipboard holds text, not a file"
    end

    local name = #list == 1 and paths.basename(list[1]) or (#list .. " items")
    return { mode = mode, paths = list, name = name }
end

--- Empty the clipboard, which is how a completed cut stops being pastable a second time.
function M.clear()
    pcall(retros.clipboard_set, "")
end

return M
