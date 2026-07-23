-- Files -- a file manager for the user's home, in the shape of Dolphin.
--
-- Everything the app can see lives under the sandbox's "shared/" prefix, which maps to
-- user/data/shared/ (core/src/fs.rs). There is no path above it and no absolute path
-- anywhere, so "Home" and "shared" are the same directory wearing different labels.
--
-- The whole UI is drawn with the shared widget toolkit rather than with bare rectangles,
-- so a retheme of the system rethemes this window too, and the chrome matches every other
-- package. Layout is recomputed from window_size() every frame: the window is resizable
-- and maximizable, so there is no such thing as a cached rectangle here.
--
-- Files:
--   paths.lua      -- path arithmetic and formatting (no I/O)
--   fsops.lua      -- every retros.fs_* call, each one wrapped so failure is a value
--   clipboard.lua  -- cut/copy/paste over the system clipboard, and its wire format
--   selection.lua  -- which items are picked out, and the gestures that change that
--   view.lua       -- the detail list and the icon grid
--   main.lua       -- state, layout, input, and the file operations themselves

local ui = require("widgets")
local paths = require("paths")
local fsops = require("fsops")
local clipboard = require("clipboard")
local sel = require("selection")
local view = require("view")

-- Which package opens which kind of file. Today almost everything lands on the text
-- editor because it is the only package that accepts a path, but the mapping is the thing
-- that has to exist: adding an image viewer should be one line here, not a rewrite of
-- open_entry().
local OPENERS = {
    txt = "text-editor",
    md = "text-editor",
    lua = "text-editor",
    toml = "text-editor",
    json = "text-editor",
    ini = "text-editor",
    cfg = "text-editor",
    conf = "text-editor",
    log = "text-editor",
    csv = "text-editor",
    desktop = "text-editor",
}
local DEFAULT_OPENER = "text-editor"

-- What "Open With" can offer. No manifest field says "this package takes a file", and
-- guessing from the package list would put services and the desktop shell in the menu, so
-- the handlers are named here. Each one shapes the argument its own way, which is why
-- this is a table of intents rather than a list of package ids.
local FILE_HANDLERS = {
    { package = "text-editor", label = "Text Editor", args = function(path) return path end },
    {
        package = "console",
        label = "Console (cat)",
        args = function(path) return "cat " .. path end,
    },
}

local st = {
    cwd = paths.ROOT,
    entries = {},
    count = 0,
    -- The picked-out items, as a set of indices; see selection.lua. `cursor` is where the
    -- keyboard is and `anchor` is where a Shift range sweeps from, neither of which the
    -- set can express on its own.
    selected = { [1] = true },
    cursor = 1,
    anchor = 1,
    top = 0,
    reveal = false,
    rows_visible = 1,
    cols = 1,
    mode = "details",
    sort_key = "name",
    sort_asc = true,
    show_hidden = false,
    back = {},
    forward = {},
    places = {},
    -- What the system clipboard holds, sampled once per frame: the toolbar, the menu and
    -- the status bar all ask, and each answer is a call across the kernel boundary.
    clip = nil,
    clip_why = "",
    -- Where the left button went down (set by the views), and the drag it turned into.
    press = nil,
    -- The rubber band being swept out over empty space, { x0, y0, x1, y1 }.
    band = nil,
    -- { items = { entry, ... }, label } while a drag is in flight; drop is the target
    -- under it.
    drag = nil,
    drop = nil,
    -- { kind = "mkdir"|"newfile"|"rename"|"delete"|"properties", title, field, and either
    -- `target` for the kinds that act on one item or `targets` for delete, which does not }
    dialog = nil,
    message = "",
    message_until = 0,
    published = nil,
}

local PLACES = {
    { name = "Home", path = paths.ROOT },
    { name = "Documents", path = paths.ROOT .. "/Documents" },
    { name = "Pictures", path = paths.ROOT .. "/Pictures" },
    { name = "Downloads", path = paths.ROOT .. "/Downloads" },
    { name = "Desktop", path = paths.ROOT .. "/Desktop" },
}

-- ------------------------------------------------------------------- model ----

local function set_message(text)
    st.message = text or ""
    st.message_until = retros.uptime_ms() + 4000
end

local function display_path(path)
    return "Home" .. path:sub(#paths.ROOT + 1)
end

--- The one item the cursor is on, for the operations that only make sense on one: rename,
--- properties, "open". Nil on "..", which is a direction rather than a file.
local function current()
    local entry = st.entries[st.cursor]
    if entry and not entry.parent then return entry end
    return nil
end

--- Tell the rest of the system what is selected. The editor watches this key, so a
--- running editor follows the file manager without being relaunched.
local function publish()
    local entry = current()
    local path = entry and entry.path or st.cwd
    if path == st.published then return end
    st.published = path
    pcall(retros.mem_set_shared, "file-manager.selected", path)
end

--- Directories always sort above files whichever column is active, because a folder's
--- size and date say nothing about where it belongs in a list you are navigating.
local function compare(a, b)
    if a.is_dir ~= b.is_dir then return a.is_dir end
    local ka, kb
    if st.sort_key == "size" then
        ka, kb = a.size, b.size
    elseif st.sort_key == "date" then
        ka, kb = a.modified, b.modified
    else
        ka, kb = a.name:lower(), b.name:lower()
    end
    -- Ties fall back to the name so the comparator stays a strict order; table.sort
    -- raises on one that is not.
    if ka == kb then return a.name:lower() < b.name:lower() end
    if st.sort_asc then return ka < kb end
    return ka > kb
end

--- Which of the standard places actually exist. The first-boot directories are a
--- convention, not a guarantee, and a sidebar entry that leads to an error is worse than
--- no entry -- but this costs one fs_exists each, so it is recomputed per navigation
--- rather than per frame.
local function rescan_places()
    st.places = {}
    for _, place in ipairs(PLACES) do
        if place.path == paths.ROOT or fsops.exists(place.path) then
            st.places[#st.places + 1] = place
        end
    end
end

--- Re-read the current directory. `keep` is a file name to re-select afterwards, which is
--- what makes "rename, then the renamed file is still selected" work.
local function refresh(keep)
    local rows, err = fsops.list(st.cwd, st.show_hidden)
    if not rows then
        rows = {}
        set_message(err)
    end
    st.count = #rows
    table.sort(rows, compare)

    st.entries = {}
    -- A ".." row, except at the top of the shared area: there is nothing above it this
    -- package is allowed to see. It is prepended after sorting so it never drifts into
    -- the middle of the list.
    local up = paths.parent(st.cwd)
    if up then
        st.entries[1] = { name = "..", path = up, is_dir = true, size = 0, modified = 0, parent = true }
    end
    for _, row in ipairs(rows) do
        st.entries[#st.entries + 1] = row
    end

    sel.only(st, 1)
    if keep then
        for i, entry in ipairs(st.entries) do
            if entry.name == keep then sel.only(st, i) end
        end
    end
    st.top = 0
    st.reveal = true
    rescan_places()
    retros.set_title("Files - " .. display_path(st.cwd))
    publish()
end

--- Keyboard navigation: one item, and only that item. Every arrow key collapses whatever
--- the pointer swept up, which is what keeps a rubber band from leaving the keyboard
--- acting on a set the user can no longer see the ends of.
local function set_selected(index)
    sel.only(st, math.max(1, math.min(#st.entries, index)))
end

-- -------------------------------------------------------------- navigation ----

local function navigate(path, record)
    if path == st.cwd then return end
    if record ~= false then
        st.back[#st.back + 1] = st.cwd
        st.forward = {}
    end
    st.cwd = path
    refresh()
end

local function go_back()
    if #st.back == 0 then return end
    st.forward[#st.forward + 1] = st.cwd
    st.cwd = table.remove(st.back)
    refresh()
end

local function go_forward()
    if #st.forward == 0 then return end
    st.back[#st.back + 1] = st.cwd
    st.cwd = table.remove(st.forward)
    refresh()
end

local function go_up()
    local up = paths.parent(st.cwd)
    if not up then return end
    -- Coming up, land on the directory just left rather than on the first row.
    local leaving = paths.basename(st.cwd)
    navigate(up)
    for i, entry in ipairs(st.entries) do
        if entry.name == leaving then set_selected(i) end
    end
end

local function is_installed(id)
    local ok, packages = pcall(retros.list_packages)
    if not ok then return false end
    for _, package in ipairs(packages) do
        if package.id == id then return true end
    end
    return false
end

local function opener_for(name)
    local wanted = OPENERS[paths.ext(name)] or DEFAULT_OPENER
    -- A mapping to a package the user never installed should still open the file, so
    -- check before launching rather than failing at the launch.
    if is_installed(wanted) then return wanted end
    return DEFAULT_OPENER
end

local function launch(package, args, name)
    local ok, err = pcall(retros.launch_package, package, args)
    set_message(ok and ("opening " .. name) or tostring(err))
end

local function open_entry(entry)
    if not entry then return end
    if entry.is_dir then
        navigate(entry.path)
        return
    end
    publish()
    launch(opener_for(entry.name), entry.path, entry.name)
end

--- Point the app at a path handed over on the command line or by a second launch.
local function reveal_path(target)
    target = (target or ""):gsub("%s+$", "")
    -- Anything outside the shared area is not addressable here, and the sandbox would
    -- reject it anyway; ignoring it beats opening on an error message.
    if target == "" or not paths.contains(paths.ROOT, target) then return end
    if fsops.is_dir(target) then
        navigate(target)
        return
    end
    local dir = paths.parent(target)
    if not dir then return end
    navigate(dir)
    for i, entry in ipairs(st.entries) do
        if entry.name == paths.basename(target) then set_selected(i) end
    end
end

-- --------------------------------------------------------------- operations ---

local function prompt(kind, title, initial, target)
    st.dialog = {
        kind = kind,
        title = title,
        target = target,
        field = { text = initial or "", cursor = #(initial or ""), focused = true },
    }
end

local function ask_new_folder()
    -- Deliberately empty rather than pre-filled with "New folder": the text field has no
    -- selection, so a suggested name would be *appended to* by the first keystroke rather
    -- than replaced. Accepting an empty name falls back to the suggestion instead.
    prompt("mkdir", "New folder (Enter for a default):", "")
end

--- One prompt, and the user types the whole name including the extension.
---
--- A submenu of file kinds was two clicks deep to reach ".txt" and still could not make
--- a ".csv"; a text field can make anything and is one step shorter.
local function ask_new_file()
    prompt("newfile", "New file name (with extension):", "")
end

local function ask_properties()
    local entry = current()
    if not entry then return end
    st.dialog = { kind = "properties", title = "Properties", target = entry }
end

local function ask_rename()
    local entry = current()
    if not entry then return end
    prompt("rename", "Rename to:", entry.name, entry)
end

local function ask_delete()
    local items = sel.entries(st)
    if #items == 0 then return end
    local title
    if #items == 1 then
        title = items[1].is_dir and "Delete folder and contents?" or "Delete this file?"
    else
        title = string.format("Delete these %d items?", #items)
    end
    st.dialog = { kind = "delete", title = title, targets = items, summary = sel.label(st) }
end

local function commit_dialog()
    local dialog = st.dialog
    st.dialog = nil
    if not dialog then return end

    -- Properties reports; there is nothing to commit.
    if dialog.kind == "properties" then return end

    if dialog.kind == "delete" then
        -- Each item is deleted on its own and the first failure is only reported at the
        -- end: stopping halfway would leave the user with a selection that is partly gone
        -- and no way to tell which half.
        local done, why = 0, nil
        for _, item in ipairs(dialog.targets) do
            local ok, err = fsops.delete(item.path)
            if ok then done = done + 1 else why = why or err end
        end
        if done == 1 and #dialog.targets == 1 then
            set_message("deleted " .. dialog.targets[1].name)
        elseif done > 0 then
            set_message(string.format("deleted %d items", done))
        else
            set_message(why or "nothing was deleted")
        end
        refresh()
        return
    end

    local name = (dialog.field.text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if dialog.kind == "mkdir" and name == "" then
        name = fsops.unique_name(st.cwd, "New folder") or "New folder"
    elseif dialog.kind == "newfile" and name == "" then
        -- An empty name is a request for a default rather than an error, matching the
        -- folder case. No extension is guessed: a file the user did not name should not
        -- silently become a text file either.
        name = fsops.unique_name(st.cwd, "New file.txt") or "New file.txt"
    end

    -- Renaming something to what it is already called is a cancel, and has to be caught
    -- before the "already exists here" rule refuses it against itself.
    if dialog.kind == "rename" and name == dialog.target.name then return end

    -- One judge for both paths, including "is that name already taken here" -- see
    -- fsops.validate_name.
    local valid, why = fsops.validate_name(name, st.cwd)
    if not valid then
        set_message(why)
        return
    end
    local target = paths.join(st.cwd, name)

    if dialog.kind == "mkdir" then
        local ok, err = fsops.mkdir(target)
        set_message(ok and ("created " .. name) or err)
        refresh(ok and name or nil)
    elseif dialog.kind == "newfile" then
        local ok, err = fsops.touch(target)
        set_message(ok and ("created " .. name) or err)
        refresh(ok and name or nil)
    elseif dialog.kind == "rename" then
        local ok, err = fsops.rename(dialog.target.path, target)
        set_message(ok and ("renamed to " .. name) or err)
        refresh(ok and name or dialog.target.name)
    end
end

-- ---------------------------------------------------------------- clipboard ---

--- Re-read the system clipboard. Once per frame: it crosses the kernel boundary, and
--- three call sites in the same frame must not disagree about what is on it.
local function sample_clipboard()
    st.clip, st.clip_why = clipboard.take()
end

local function clip(mode)
    local items = sel.entries(st)
    if #items == 0 then return end
    local list = {}
    for i, entry in ipairs(items) do list[i] = entry.path end
    clipboard.put(mode, list)
    sample_clipboard()
    set_message((mode == "cut" and "cut " or "copied ") .. sel.label(st))
end

--- Land one clipboard path in the current directory. Returns the name it took, or nil and
--- a reason -- so the caller can carry on with the rest of the list rather than abandoning
--- a paste of ten files because the second one was already gone.
local function paste_one(path, mode)
    local base = paths.basename(path)
    if not fsops.exists(path) then return nil, base .. " is gone" end
    -- Copying a directory into itself walks forever; the sandbox would happily let it.
    if paths.contains(path, st.cwd) then return nil, "cannot paste a folder into itself" end

    local name = fsops.unique_name(st.cwd, base)
    if not name then return nil, "too many copies of " .. base end

    local ok, err
    if mode == "cut" then
        ok, err = fsops.rename(path, paths.join(st.cwd, name))
    else
        ok, err = fsops.copy(path, paths.join(st.cwd, name))
    end
    if not ok then return nil, err end
    return name
end

local function paste()
    -- The clipboard belongs to the whole system, so "nothing to paste" is the normal
    -- case, not the error case: say what is on it instead of doing nothing silently.
    if not st.clip then
        set_message(st.clip_why)
        return
    end
    local source = st.clip
    local names, why = {}, nil
    for _, path in ipairs(source.paths) do
        local name, err = paste_one(path, source.mode)
        if name then names[#names + 1] = name else why = why or err end
    end

    -- A cut is spent once any of it lands; leaving it on the clipboard would offer a
    -- second paste of paths that no longer exist.
    if source.mode == "cut" and #names > 0 then clipboard.clear() end
    sample_clipboard()

    if #names == 1 then
        set_message("pasted " .. names[1])
    elseif #names > 1 then
        set_message(string.format("pasted %d items", #names))
    else
        set_message(why or "nothing to paste")
    end
    refresh(#names == 1 and names[1] or nil)
end

-- ------------------------------------------------------------ drag and drop ---

--- Would moving this one item into `dir_path` do anything? Into itself or into its own
--- subtree: the first is a no-op the sandbox would accept, the second loses the directory
--- inside itself. Already being there is the third way to do nothing.
local function movable(item, dir_path)
    if paths.contains(item.path, dir_path) then return false end
    if dir_path == paths.parent(item.path) then return false end
    return true
end

--- Would dropping the drag into `dir_path` do anything? Called by the views for every
--- candidate row, so it answers from the model and touches no disk.
---
--- One item that can move is enough to light the target up. A selection is always taken
--- from one directory, so in practice the whole set answers alike; refusing the lot
--- because of one member would only ever be surprising.
local function droppable(dir_path)
    if not st.drag then return false end
    for _, item in ipairs(st.drag.items) do
        if movable(item, dir_path) then return true end
    end
    return false
end
st.droppable = droppable

--- Turn a press that has travelled into a drag. The threshold is what separates "clicked
--- and the mouse twitched" from "picked up and carried".
local DRAG_THRESHOLD = 4

local function update_drag()
    if st.drag or not st.press or not ui.mouse.down then return end
    local dx = math.abs(ui.mouse.x - st.press.x)
    local dy = math.abs(ui.mouse.y - st.press.y)
    if dx + dy < DRAG_THRESHOLD then return end

    -- The whole selection travels, not just the item under the pointer: pressing an
    -- already-selected row leaves the set alone (see view.lua), so by here it is exactly
    -- what the user picked out. ".." is a direction, not a file, and selection.entries has
    -- already dropped it -- an empty set is a press on nothing carryable.
    local items = sel.entries(st)
    if #items == 0 then return end
    st.drag = { items = items, label = sel.label(st) }
end

local function finish_drag()
    local drag, target = st.drag, st.drop
    st.drag, st.drop = nil, nil
    -- A drag released over nothing droppable is not an error and not a warning; it is the
    -- documented way to change your mind halfway.
    if not drag or not target then return end

    local moved, why = {}, nil
    for _, item in ipairs(drag.items) do
        if movable(item, target.path) then
            local name = paths.basename(item.path)
            if fsops.exists(paths.join(target.path, name)) then
                why = why or (target.name .. " already has a " .. name)
            else
                local ok, err = fsops.rename(item.path, paths.join(target.path, name))
                if ok then moved[#moved + 1] = name else why = why or err end
            end
        end
    end

    if #moved == 1 then
        set_message("moved " .. moved[1] .. " to " .. target.name)
    elseif #moved > 1 then
        set_message(string.format("moved %d items to %s", #moved, target.name))
    else
        set_message(why or "nothing was moved")
    end
    refresh()
end

--- The dragged name, carried under the pointer. `set_cursor` would be the obvious way to
--- show a drag, but it is behind the window_manager permission this package does not have
--- and must not grow, so the feedback is drawn instead.
local function draw_drag_ghost()
    if not st.drag then return end
    local label = ui.ellipsize(st.drag.label, 140)
    local pad = 4
    local gw = ui.text_width(label) + pad * 2
    local gh = ui.char_h + pad
    ui.panel(ui.mouse.x + 12, ui.mouse.y + 8, gw, gh, false)
    ui.label(ui.mouse.x + 12 + pad, ui.mouse.y + 8 + pad // 2, label,
        st.drop and ui.color.text or ui.color.text_muted)
end

-- ------------------------------------------------------------------ menus ----

local function set_sort(key)
    -- Clicking the active column flips the direction, which is what every file manager
    -- does and what makes "oldest first" reachable in one more click.
    if st.sort_key == key then
        st.sort_asc = not st.sort_asc
    else
        st.sort_key, st.sort_asc = key, true
    end
    refresh(current() and current().name or nil)
end

--- A trailing marker on the option that is currently in force. The font has no check
--- glyph and the menu widget has no room for one, so the label carries it.
local function marked(label, on)
    return on and (label .. "  *") or label
end

--- The handlers that are actually installed. rpkg can remove any of them, so the menu is
--- built from what is on the system rather than from the table alone.
local function handlers()
    local out = {}
    for _, handler in ipairs(FILE_HANDLERS) do
        if is_installed(handler.package) then out[#out + 1] = handler end
    end
    return out
end

--- Hand a folder to the host desktop.
---
--- The request was "open the real OS context menu for it". No such thing is reachable
--- from in here: `retros.host_open` runs the platform opener (xdg-open, open, explorer)
--- and that is the whole of the handoff -- there is no protocol for asking a desktop
--- environment to pop up its own menu at a point on someone else's window. So this is the
--- documented fallback, opening the folder in whatever the host uses for folders, and the
--- status bar says which of the two happened instead of leaving the user to guess.
---
--- Safe to offer because the path is resolved through this package's sandbox first: what
--- crosses over can only be a directory this app could already list.
local function host_open(path)
    local ok, err = pcall(retros.host_open, path)
    if ok then
        set_message("opened " .. display_path(path) .. " in the host file manager")
        return
    end
    -- mlua staples a Lua traceback to the core's message, and the traceback contains
    -- "file:line:" of its own: anything that trims a prefix has to be held to the first
    -- line, or it eats the sentence and leaves a frame of the stack.
    local first = tostring(err):match("^[^\n]*") or ""
    set_message("host: " .. (first:gsub("^.-runtime error:%s*", "")))
end

local function open_item_menu(x, y, entry)
    local items = { { label = "Open", id = "open" } }
    if entry.is_dir then
        items[#items + 1] = { label = "Open in Host File Manager", id = "host_open" }
    else
        -- Greyed rather than absent when nothing can open it: the menu keeps the same
        -- shape for every file, so the item below it stays where the hand expects it.
        items[#items + 1] = {
            label = "Open With...",
            id = "open_with",
            enabled = #handlers() > 0,
        }
    end
    items[#items + 1] = "-"
    items[#items + 1] = { label = "Cut", id = "cut" }
    items[#items + 1] = { label = "Copy", id = "copy" }
    items[#items + 1] = "-"
    items[#items + 1] = { label = "Rename...", id = "rename" }
    items[#items + 1] = { label = "Delete...", id = "delete" }
    items[#items + 1] = "-"
    items[#items + 1] = { label = "Properties", id = "properties" }
    ui.open_menu(x, y, items, entry)
end

local function open_empty_menu(x, y)
    ui.open_menu(x, y, {
        { label = "New Folder...", id = "new_folder" },
        { label = "New File...", id = "new_file" },
        "-",
        -- Disabled with a reason available in the status bar rather than hidden: an item
        -- that vanishes when the clipboard is empty teaches nothing about why.
        { label = "Paste", id = "paste", enabled = st.clip ~= nil },
        { label = "Refresh", id = "refresh" },
        "-",
        { label = "Open in Host File Manager", id = "host_open" },
        "-",
        { label = st.mode == "details" and "View as Icons" or "View as Details", id = "view" },
        { label = marked("Sort by Name", st.sort_key == "name"), id = "sort_name" },
        { label = marked("Sort by Size", st.sort_key == "size"), id = "sort_size" },
        { label = marked("Sort by Date", st.sort_key == "date"), id = "sort_date" },
        { label = st.sort_asc and "Reverse Order" or "Restore Order", id = "sort_order" },
        { label = marked("Show Hidden Files", st.show_hidden), id = "hidden" },
    })
end

--- The one remaining submenu. `ui.open_menu` holds a single popup at a time, so a
--- submenu is the same popup reopened at the same corner -- which also means Escape
--- steps out of it.
local function open_with_menu(x, y, entry)
    local items = {}
    for index, handler in ipairs(handlers()) do
        items[index] = { label = handler.label, id = "with:" .. index }
    end
    ui.open_menu(x, y, items, entry)
end

--- Act on the item the menu returned. The context is whatever was passed to open_menu:
--- the entry the menu was opened on, or nil for the directory menu.
local function handle_menu(id, context)
    local x, y = ui.mouse.x, ui.mouse.y

    local index = id:match("^with:(%d+)$")
    if index then
        local handler = handlers()[tonumber(index)]
        if handler and context then
            publish()
            launch(handler.package, handler.args(context.path), context.name)
        end
        return
    end

    local actions = {
        open = function() open_entry(context) end,
        open_with = function() open_with_menu(x, y, context) end,
        -- No context means the menu was opened on empty space, which is the folder itself.
        host_open = function() host_open(context and context.path or st.cwd) end,
        cut = function() clip("cut") end,
        copy = function() clip("copy") end,
        rename = ask_rename,
        delete = ask_delete,
        properties = ask_properties,
        new_folder = ask_new_folder,
        new_file = ask_new_file,
        paste = paste,
        refresh = function() refresh(current() and current().name or nil) end,
        view = function()
            st.mode = st.mode == "details" and "icons" or "details"
            st.top, st.reveal = 0, true
        end,
        sort_name = function() set_sort("name") end,
        sort_size = function() set_sort("size") end,
        sort_date = function() set_sort("date") end,
        sort_order = function()
            st.sort_asc = not st.sort_asc
            refresh(current() and current().name or nil)
        end,
        hidden = function()
            st.show_hidden = not st.show_hidden
            refresh()
        end,
    }
    local action = actions[id]
    if action then action() end
end

-- ------------------------------------------------------------------ input ----

local function handle_keys()
    if retros.key_down("ctrl") then
        if retros.key_pressed("c") then clip("copy") end
        if retros.key_pressed("x") then clip("cut") end
        if retros.key_pressed("v") then paste() end
        if retros.key_pressed("a") then sel.all(st) end
        if retros.key_pressed("n") then ask_new_folder() end
        if retros.key_pressed("h") then
            st.show_hidden = not st.show_hidden
            refresh()
        end
        -- Ctrl is a modifier here, never a plain key, so nothing below it may also fire.
        return
    end

    if retros.key_down("alt") then
        if retros.key_pressed("left") then go_back() end
        if retros.key_pressed("right") then go_forward() end
        if retros.key_pressed("up") then go_up() end
        return
    end

    -- One step is one column in the grid and one row in the list, which is what makes
    -- the same key handling serve both views.
    local step = 0
    if retros.key_pressed("up") then step = step - st.cols end
    if retros.key_pressed("down") then step = step + st.cols end
    if retros.key_pressed("left") then step = step - 1 end
    if retros.key_pressed("right") then step = step + 1 end
    if retros.key_pressed("pageup") then step = step - st.cols * st.rows_visible end
    if retros.key_pressed("pagedown") then step = step + st.cols * st.rows_visible end
    if step ~= 0 then set_selected(st.cursor + step) end

    if retros.key_pressed("home") then set_selected(1) end
    if retros.key_pressed("end") then set_selected(#st.entries) end
    if retros.key_pressed("enter") then open_entry(st.entries[st.cursor]) end
    if retros.key_pressed("backspace") then go_up() end
    if retros.key_pressed("delete") then ask_delete() end
    if retros.key_pressed("f2") then ask_rename() end
    if retros.key_pressed("f5") then refresh(current() and current().name or nil) end
    -- F10 is the context menu without a mouse. It opens on the selected row rather than
    -- at the pointer, which may be anywhere or nowhere.
    if retros.key_pressed("f10") then
        local at = st.selected_at or { x = 40, y = 40 }
        local entry = current()
        if entry then
            open_item_menu(at.x, at.y, entry)
        else
            open_empty_menu(at.x, at.y)
        end
    end
    -- Escape abandons the gesture in flight -- a drag or a rubber band -- and nothing
    -- else, leaving whatever is selected selected. It used to clear the clipboard, which
    -- was fair when the clipboard was this app's; it is the system's now, and wiping what
    -- the console or the editor put there is not this window's business.
    if retros.key_pressed("escape") then
        st.drag, st.drop, st.press, st.band = nil, nil, nil, nil
    end
end

-- ---------------------------------------------------------------- chrome ----

local function draw_toolbar(x, y, w, h)
    ui.panel(x, y, w, h, false)
    local pad = 3
    local right = x + w - pad

    -- The view switch and the hidden-files toggle sit at the right edge, so they stay
    -- put while the left-hand group grows and shrinks.
    local toggle_label = st.mode == "details" and "Icons" or "Details"
    local toggle_w = ui.text_width(toggle_label) + 12
    local hidden_w = ui.text_width("Hidden") + 12
    if w > 300 then
        right = right - hidden_w - 3
        if ui.button(right, y + 2, hidden_w, h - 4, "Hidden", { held = st.show_hidden }) then
            st.show_hidden = not st.show_hidden
            refresh()
        end
    end
    right = right - toggle_w - 3
    if ui.button(right, y + 2, toggle_w, h - 4, toggle_label) then
        st.mode = st.mode == "details" and "icons" or "details"
        st.top, st.reveal = 0, true
    end

    local cursor, clipped = x + pad, false
    local function button(label, enabled, action)
        local bw = ui.text_width(label) + 12
        -- Drop the buttons that no longer fit rather than letting them overlap the
        -- right-hand group, and drop every button after the first one that did not fit:
        -- a toolbar that skips an item to squeeze in a shorter one reads as a bug.
        if clipped or cursor + bw > right - 3 then
            clipped = true
            return
        end
        if ui.button(cursor, y + 2, bw, h - 4, label, { enabled = enabled }) then action() end
        cursor = cursor + bw + 2
    end

    -- Rename asks for one new name, so it stays a one-item operation whatever else is
    -- picked out; everything else here acts on the whole selection.
    local picked = sel.count(st)
    button("<", #st.back > 0, go_back)
    button(">", #st.forward > 0, go_forward)
    button("^", paths.parent(st.cwd) ~= nil, go_up)
    cursor = cursor + 6
    button("New", true, ask_new_folder)
    button("Rename", picked == 1 and current() ~= nil, ask_rename)
    button("Delete", picked > 0, ask_delete)
    cursor = cursor + 6
    button("Copy", picked > 0, function() clip("copy") end)
    button("Cut", picked > 0, function() clip("cut") end)
    button("Paste", st.clip ~= nil, paste)
end

local function draw_breadcrumbs(x, y, w, h)
    ui.panel(x, y, w, h, true)
    local segments = paths.segments(st.cwd)

    -- Measure first and drop leading segments until the tail fits: the directory you are
    -- in matters more than the road that got you here.
    local widths, total = {}, 0
    for i, segment in ipairs(segments) do
        widths[i] = ui.text_width(segment.name) + 10
        total = total + widths[i] + 6
    end
    local first = 1
    while first < #segments and total > w - 8 do
        total = total - widths[first] - 6
        first = first + 1
    end

    local cursor = x + 3
    if first > 1 then
        ui.label_v(cursor, y, h, "..", ui.color.text_muted)
        cursor = cursor + ui.text_width("..") + 4
    end
    for i = first, #segments do
        local segment = segments[i]
        if i > first then
            ui.arrow(cursor + 2, y + h // 2, "right", ui.color.text_muted)
            cursor = cursor + 8
        end
        if ui.menu_item(cursor, y + 1, widths[i], h - 2, segment.name, false) then
            navigate(segment.path)
        end
        cursor = cursor + widths[i]
    end
end

local function draw_places(x, y, w, h)
    ui.panel(x, y, w, h, false)
    ui.label(x + 5, y + 3, "Places", ui.color.text_muted)

    -- Home contains every path, so "the place we are in" is the *deepest* match, not
    -- every match -- otherwise Home would be highlighted from anywhere.
    local active = nil
    for _, place in ipairs(PLACES) do
        if paths.contains(place.path, st.cwd) and (not active or #place.path > #active) then
            active = place.path
        end
    end

    local row_h = ui.char_h + 4
    local cursor = y + ui.char_h + 6
    for _, place in ipairs(st.places) do
        -- A place is a directory like any other, so it is a drop target like any other:
        -- filing something in Documents should not require navigating there first.
        local dropping = st.drag ~= nil and ui.hovered(x + 2, cursor, w - 4, row_h)
            and droppable(place.path)
        if dropping then st.drop = { path = place.path, name = place.name } end
        -- The release that ends a drag must not also count as a click on the place it
        -- landed on: dropping a file in Documents means "put it there", not "go there".
        if ui.menu_item(x + 2, cursor, w - 4, row_h, place.name, place.path == active)
            and not st.drag then
            navigate(place.path)
        end
        if dropping then view.outline(ui, x + 2, cursor, w - 4, row_h) end
        cursor = cursor + row_h
    end
end

local function draw_status(x, y, w, h)
    ui.panel(x, y, w, h, false)
    local left = string.format("%d item%s", st.count, st.count == 1 and "" or "s")
    if st.show_hidden then left = left .. " (hidden shown)" end
    ui.label_v(x + 4, y, h, left, ui.color.text)

    -- One item is described; several are counted. A middle cell that named only the
    -- cursor's file would be actively misleading about what Delete is about to take.
    local picked = sel.count(st)
    local entry = current()
    local middle
    if picked > 1 then
        middle = string.format("%d items selected", picked)
    elseif entry then
        middle = entry.is_dir and (entry.name .. "  folder")
            or (entry.name .. "  " .. paths.human_size(entry.size))
    end
    if middle then
        ui.label_v(x + w // 3, y, h, ui.ellipsize(middle, w // 3 - 8), ui.color.text)
    end

    -- The right cell shows the last thing that happened, then falls back to the pending
    -- clipboard so a copy made three directories ago is still visible.
    local right = ""
    if st.message ~= "" and retros.uptime_ms() < st.message_until then
        right = st.message
    elseif st.clip then
        right = (st.clip.mode == "cut" and "cut: " or "copied: ") .. st.clip.name
    end
    if right ~= "" then
        local text = ui.ellipsize(right, w // 3 - 8)
        ui.label_v(x + w - ui.text_width(text) - 5, y, h, text, ui.color.text_muted)
    end
end

--- What Properties has to say. Built as label/value pairs so the dialog is a loop rather
--- than a hand-placed form, and so a field added here needs no layout arithmetic.
local function properties_of(entry)
    local rows = {
        { "Name", entry.name },
        { "Type", entry.is_dir and "Folder" or ((paths.ext(entry.name) ~= "")
            and (paths.ext(entry.name):upper() .. " file") or "File") },
    }
    -- A folder's size would mean walking it, and the app has no recursive walk; saying
    -- nothing beats reporting the size of the directory entry itself.
    if not entry.is_dir then
        rows[#rows + 1] = { "Size", paths.human_size(entry.size) .. " (" .. entry.size .. " bytes)" }
    end
    rows[#rows + 1] = { "Modified", paths.date(entry.modified) }
    rows[#rows + 1] = { "Where", display_path(paths.parent(entry.path) or entry.path) }
    return rows
end

local function draw_dialog(w, h)
    local dialog = st.dialog
    local properties = dialog.kind == "properties" and properties_of(dialog.target) or nil
    local dw = math.max(160, math.min(properties and 320 or 280, w - 20))
    local row_gap = ui.char_h + 3
    local dh = properties and (#properties * row_gap + ui.char_h * 2 + 34)
        or (ui.char_h * 3 + 44)
    local dx, dy = (w - dw) // 2, (h - dh) // 2

    ui.panel(dx, dy, dw, dh, false)
    ui.label(dx + 8, dy + 8, ui.ellipsize(dialog.title, dw - 16))

    local accept, cancel = false, false
    local row_y = dy + 10 + ui.char_h

    if properties then
        local key_w = ui.text_width("Modified ") + 6
        for index, row in ipairs(properties) do
            local ry = row_y + (index - 1) * row_gap
            ui.label(dx + 8, ry, row[1], ui.color.text_muted)
            ui.label(dx + 8 + key_w, ry, ui.ellipsize(row[2], dw - 16 - key_w), ui.color.text)
        end
    elseif dialog.kind == "delete" then
        ui.label(dx + 8, row_y, ui.ellipsize(dialog.summary, dw - 16), ui.color.text)
        -- Say it plainly: there is no trash and no undo behind this button.
        ui.label(dx + 8, row_y + ui.char_h + 2, ui.ellipsize("This cannot be undone.", dw - 16),
            ui.color.text_muted)
    else
        -- A modal dialog owns the keyboard for as long as it is up, so the field is
        -- re-focused every frame rather than losing focus to a stray click.
        dialog.field.focused = true
        if ui.text_field(dx + 8, row_y, dw - 16, ui.char_h + 8, dialog.field) then
            accept = true
        end
    end

    local bh = ui.char_h + 8
    local by = dy + dh - bh - 6
    local ok_label = dialog.kind == "delete" and "Delete" or "OK"
    local ok_w = math.max(52, ui.text_width(ok_label) + 16)
    local cancel_w = math.max(52, ui.text_width("Cancel") + 16)
    if properties then
        -- Properties changes nothing, so it gets one button and no way to "confirm" a
        -- report.
        if ui.button(dx + dw - 8 - cancel_w, by, cancel_w, bh, "Close") then cancel = true end
    else
        if ui.button(dx + dw - 8 - cancel_w, by, cancel_w, bh, "Cancel") then cancel = true end
        if ui.button(dx + dw - 12 - cancel_w - ok_w, by, ok_w, bh, ok_label) then accept = true end
    end

    if retros.key_pressed("escape") then cancel = true end
    if retros.key_pressed("enter") and (properties or dialog.kind == "delete") then
        cancel = properties ~= nil
        accept = properties == nil
    end

    if cancel then
        st.dialog = nil
    elseif accept then
        commit_dialog()
    end
end

-- Freeze the pointer while a dialog is up. The widgets are immediate mode and read
-- ui.mouse directly, so moving the pointer out of their reach is the whole of "the
-- background is not clickable right now".
local FROZEN = { x = -1000, y = -1000, down = false, pressed = false, released = false,
    right_pressed = false, wheel = 0 }

local function swap_pointer(replacement)
    local saved = {}
    for key, value in pairs(replacement) do
        saved[key] = ui.mouse[key]
        ui.mouse[key] = value
    end
    return saved
end

-- ------------------------------------------------------------------ frame ----

local function setting(key, fallback)
    local ok, value = pcall(retros.setting, key)
    if ok and value ~= nil and value ~= "" then return value end
    return fallback
end

function init()
    st.mode = setting("view", "details") == "icons" and "icons" or "details"
    st.show_hidden = setting("hidden", "false") == "true"
    local sort = setting("sort", "name")
    st.sort_key = (sort == "size" or sort == "date") and sort or "name"
    st.sort_asc = setting("order", "ascending") ~= "descending"

    refresh()
    reveal_path(retros.args())
end

--- A second launch of an already-running package arrives as an event rather than as a
--- new window, so the running window is what has to follow the path.
function on_event(event, arg)
    if event == "args" then reveal_path(arg) end
end

function tick(dt)
    local w, h = retros.window_size()
    ui.begin_frame()
    sample_clipboard()

    -- A dialog and an open menu both take the pointer away from everything underneath.
    -- The menu is drawn last and would otherwise be a popup you can click *through*: the
    -- widgets below it read ui.mouse directly and would act on the same press.
    local modal = st.dialog ~= nil or ui.menu_is_open()
    local saved
    if modal then
        saved = swap_pointer(FROZEN)
        st.press, st.drag, st.drop, st.band = nil, nil, nil, nil
    else
        handle_keys()
        update_drag()
        st.drop = nil
        -- The band follows the pointer here rather than in the views, so both views see
        -- an already-current rectangle and neither has to know when the sweep ends.
        if st.band then
            if ui.mouse.down then
                st.band.x1, st.band.y1 = ui.mouse.x, ui.mouse.y
            else
                st.band = nil
            end
        end
    end

    retros.clear(ui.color.face)

    local tool_h = ui.char_h + 12
    local crumb_h = ui.char_h + 8
    local status_h = ui.char_h + 6
    -- The sidebar is the first thing to go when the window is too narrow to hold both it
    -- and a usable file list.
    local side_w = w >= 300 and 92 or 0

    local body_y = tool_h + crumb_h
    -- Never let the body collapse to nothing: a zero or negative rectangle is not a
    -- degenerate drawing, it is a drawing call with garbage in it.
    local body_h = math.max(ui.char_h * 4, h - body_y - status_h)

    draw_toolbar(0, 0, w, tool_h)
    draw_breadcrumbs(0, tool_h, w, crumb_h)
    if side_w > 0 then draw_places(0, body_y, side_w, body_h) end

    local result
    if st.mode == "icons" then
        result = view.icons(ui, st, side_w, body_y, w - side_w, body_h)
    else
        result = view.details(ui, st, side_w, body_y, w - side_w, body_h)
    end

    draw_status(0, h - status_h, w, status_h)
    draw_drag_ghost()

    if result.sort then set_sort(result.sort) end
    if result.open then open_entry(st.entries[st.cursor]) end

    -- The views report the right-click; the menu is built here, where the model and the
    -- clipboard are. ".." is not a file, so a menu on it is the directory's menu.
    local target = result.menu and st.entries[result.menu]
    if target and not target.parent then
        open_item_menu(ui.mouse.x, ui.mouse.y, target)
    elseif result.menu or result.menu_empty then
        open_empty_menu(ui.mouse.x, ui.mouse.y)
    end

    if not modal and ui.mouse.released then
        -- Both are release-edge state: the drag lands, and the press that might have
        -- become one is spent either way.
        finish_drag()
        st.press = nil
    end

    publish()

    if modal then
        swap_pointer(saved)
        if st.dialog then draw_dialog(w, h) end
    end

    -- Last, as ui.context_menu documents: it draws over everything and has to see the
    -- click before anything underneath it does.
    local id, context = ui.end_frame(w, h)
    if id then handle_menu(id, context) end
end
