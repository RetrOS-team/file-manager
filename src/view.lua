-- The two ways of showing a directory: a detail list and an icon grid.
--
-- Both take the same shared state table and the same rectangle, and both report what the
-- pointer did rather than acting on it, so navigation and file operations live in exactly
-- one place (main.lua) instead of being duplicated per view.
--
-- State fields read and written here:
--   entries, selected, cursor   -- the model, the picked-out set, and where the keyboard is
--   top                         -- the first visible row
--   sort_key, sort_asc          -- drawn as an arrow on the active column header
--   reveal                      -- "the selection moved, scroll it into sight"
--   rows_visible, cols          -- published back so PageUp/arrow keys know the geometry
--   press                       -- where the button went down, so main can start a drag
--   band                        -- the rubber band being swept out over empty space
--   drag, drop, droppable       -- the drag in flight, the target under it, and the test
--   selected_at                 -- where the cursor is on screen, for a menu on F10

local paths = require("paths")
local sel = require("selection")

local M = {}

-- How much of the detail view the name column keeps for itself before the metadata
-- columns are allowed to appear. A file manager where you cannot read the file names has
-- stopped being one.
local NAME_MIN = 150

--- A folder or a document, `size` pixels square. Drawn rather than loaded: `load_sprite`
--- would tie the icons to a bitmap that cannot follow the theme, and these two shapes are
--- the only ones the app has.
function M.glyph(ui, x, y, size, is_dir)
    local c = ui.color
    if is_dir then
        local tab = math.max(2, size // 4)
        local tab_w = math.max(4, (size * 45) // 100)
        retros.draw_rect(x, y + tab // 2, tab_w, tab, c.face)
        retros.draw_rect(x, y + tab // 2, tab_w, tab, c.shadow, false)
        retros.draw_rect(x, y + tab, size, size - tab, c.face)
        retros.draw_rect(x, y + tab, size, size - tab, c.shadow, false)
    else
        local page_w = math.max(4, (size * 78) // 100)
        local fold = math.max(2, size // 4)
        retros.draw_rect(x, y, page_w, size, c.field)
        retros.draw_rect(x, y, page_w, size, c.shadow, false)
        -- The dog-ear: a light triangle plus its hypotenuse, which is what makes the
        -- rectangle read as paper and not as a blank button.
        for i = 0, fold - 1 do
            retros.draw_rect(x + page_w - fold + i, y + i, fold - i, 1, c.light)
        end
        retros.draw_line(x + page_w - fold, y, x + page_w - 1, y + fold - 1, c.shadow)
        for line = 1, (size - fold) // 4 do
            local ly = y + fold + line * 4 - 2
            if ly < y + size - 2 then
                retros.draw_rect(x + 2, ly, page_w - 4, 1, c.text_disabled)
            end
        end
    end
end

--- Scroll so the selected item is on screen, but only when something moved it there --
--- otherwise the wheel would fight the selection every frame.
local function reveal(st, cols, visible_rows)
    if not st.reveal then return end
    st.reveal = false
    local row = (st.cursor - 1) // cols
    if row < st.top then st.top = row end
    if row >= st.top + visible_rows then st.top = row - visible_rows + 1 end
end

local function wheel(ui, st, x, y, w, h, max_top)
    if ui.hovered(x, y, w, h) and ui.mouse.wheel ~= 0 then
        st.top = st.top - math.floor(ui.mouse.wheel * 3)
    end
    st.top = math.max(0, math.min(max_top, st.top or 0))
end

--- Click semantics shared by both views: the first click selects, a second click on an
--- already-selected item opens it. Same gesture ui.list uses, and it needs no
--- double-click timer, which the input API does not offer anyway.
---
--- The open fires on the *release* rather than on the press, which it did before drag and
--- drop existed: a drag begins by pressing an already-selected item, so opening on the
--- press meant every drag also launched what it was dragging.
---
--- Sets `res.hit` for the caller, which is how "the press landed on nothing" -- and so
--- starts a rubber band instead -- is decided without a second hit test.
local function hit(ui, st, index, x, y, w, h, res)
    if not ui.hovered(x, y, w, h) then return end
    res.hit = true

    local ctrl = retros.key_down("ctrl")
    local shift = retros.key_down("shift")

    if ui.mouse.right_pressed then
        -- Right-clicking an item selects it, unless it is already part of the selection:
        -- pulling a menu up over three chosen files must not silently drop two of them.
        if not sel.has(st, index) then sel.only(st, index) end
        st.cursor, st.reveal = index, true
        res.menu = index
        return
    end
    if ui.mouse.pressed then
        -- "Again" is measured before the press changes anything, and means the selection
        -- was already exactly this one item -- so the click that collapses a multi-
        -- selection down to one file does not also open it.
        st.press = { index = index, x = ui.mouse.x, y = ui.mouse.y,
            again = sel.is_only(st, index) }
        if ctrl then
            sel.toggle(st, index)
        elseif shift then
            sel.range(st, index)
        elseif not sel.has(st, index) then
            sel.only(st, index)
        end
        -- A press on something already selected is left alone until the release decides:
        -- it may be the start of a drag carrying the whole selection off.
    end
    if ui.mouse.released and st.press and st.press.index == index and not st.drag
        and not ctrl and not shift then
        if st.press.again then res.open = true else sel.only(st, index) end
    end
end

-- ------------------------------------------------------------- rubber band ----

--- The sweep in progress, as a normalised rectangle, or nil.
local function band_rect(st)
    local b = st.band
    if not b then return nil end
    local x0, x1 = math.min(b.x0, b.x1), math.max(b.x0, b.x1)
    local y0, y1 = math.min(b.y0, b.y1), math.max(b.y0, b.y1)
    return x0, y0, x1 - x0, y1 - y0
end

local function overlaps(bx, by, bw, bh, x, y, w, h)
    return bx < x + w and x < bx + bw and by < y + h and y < by + bh
end

--- Begin a sweep, if the press that just happened landed on empty space inside `area`.
---
--- The selection is dropped here rather than when the sweep ends: pressing the background
--- means "none of these" on every desktop, whether or not the pointer then moves.
local function start_band(ui, st, res, x, y, w, h)
    if res.hit or not ui.mouse.pressed or not ui.hovered(x, y, w, h) then return end
    sel.clear(st)
    st.band = { x0 = ui.mouse.x, y0 = ui.mouse.y, x1 = ui.mouse.x, y1 = ui.mouse.y }
end

--- Paint the sweep: a translucent wash so the items under it stay readable, and a solid
--- edge so the rectangle has a definite size even where it covers nothing.
---
--- The edge is drawn in the darkest theme colour rather than in the selection colour it is
--- filled with: most of what a sweep crosses is *already* selected and painted solid in
--- that colour, and an outline the same colour as the rows under it disappears exactly
--- when it is doing its job.
---
--- Clipped to the list so a sweep that runs past the field does not paint over the
--- scrollbar or the status bar.
local function draw_band(ui, st, x, y, w, h)
    local bx, by, bw, bh = band_rect(st)
    if not bx or bw + bh == 0 then return end
    local c = ui.color.selection
    retros.clip_push(x, y, math.max(0, w), math.max(0, h))
    retros.draw_rect(bx, by, bw, bh, retros.rgba((c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF, 64))
    retros.draw_rect(bx, by, bw, bh, ui.color.dark, false)
    retros.clip_pop()
end

--- Offer the entry under the pointer as the destination of the drag in progress, and say
--- whether it took it, so the caller can outline the row it is about to drop into.
---
--- Only the hover is decided here. Whether the move makes sense is `st.droppable`, which
--- lives with the file operations rather than with the drawing.
local function drop_target(ui, st, entry, x, y, w, h)
    if not (st.drag and entry and entry.is_dir) then return false end
    if not ui.hovered(x, y, w, h) then return false end
    if not st.droppable(entry.path) then return false end
    st.drop = { path = entry.path, name = entry.name }
    return true
end

--- A two-pixel frame in the selection color: the drop target has to read as different
--- from the selection, which is a *filled* rectangle in the same color.
function M.outline(ui, x, y, w, h)
    retros.draw_rect(x, y, w, h, ui.color.selection, false)
    retros.draw_rect(x + 1, y + 1, w - 2, h - 2, ui.color.selection, false)
end

--- Name / Size / Modified, with sortable headers.
--- Returns { open = bool, sort = "name"|"size"|"date"|nil, menu = index|nil,
--- menu_empty = bool } -- the last two being "a menu was asked for", on an item or on the
--- directory itself.
function M.details(ui, st, x, y, w, h)
    local c, res = ui.color, {}
    local row_h = ui.char_h + 4
    local head_h = ui.char_h + 6

    local list_y, list_h = y + head_h, h - head_h
    local visible = math.max(1, (list_h - 4) // row_h)
    local bar_w = #st.entries > visible and 12 or 0
    local inner_w = w - 4 - bar_w

    -- Columns are dropped, never squeezed: a 30-pixel date column is worse than no date
    -- column at all, and a narrow window is a real case now that the window resizes.
    --
    -- The date column is measured from the string it has to hold rather than set to a
    -- round number, because a round number that is four pixels short renders every row as
    -- "2026-07-22 .." -- a column whose whole content is the part that got cut. When even
    -- the measured width does not fit, the clock goes before the date does.
    local size_w = inner_w >= 190 and 64 or 0
    local full_w = ui.text_width(paths.DATE_SAMPLE) + 8
    local short_w = ui.text_width(paths.DATE_SAMPLE_SHORT) + 8
    local room = inner_w - size_w - NAME_MIN
    local date_w, date_time = 0, false
    if room >= full_w then
        date_w, date_time = full_w, true
    elseif room >= short_w then
        date_w = short_w
    end
    local name_w = inner_w - date_w - size_w

    local function header(hx, hw, key, label)
        if hw <= 0 then return end
        if ui.button(hx, y, hw, head_h, "") then res.sort = key end
        ui.label_v(hx + 4, y, head_h, ui.ellipsize(label, hw - 16), c.text)
        if st.sort_key == key then
            ui.arrow(hx + hw - 8, y + head_h // 2, st.sort_asc and "up" or "down", c.text)
        end
    end
    header(x, name_w + 2, "name", "Name")
    header(x + name_w + 2, size_w, "size", "Size")
    header(x + name_w + 2 + size_w, date_w + bar_w + 2, "date", "Modified")

    ui.field(x, list_y, w, list_h)
    reveal(st, 1, visible)
    wheel(ui, st, x, list_y, w, list_h, math.max(0, #st.entries - visible))

    local inner_x = x + 2
    -- A sweep owns the selection for as long as it lasts: it is rebuilt from scratch every
    -- frame so that pulling the rectangle back off an item deselects it again.
    local bx, by, bw, bh = band_rect(st)
    if bx then sel.clear(st) end

    for row = 0, visible - 1 do
        local index = st.top + row + 1
        local entry = st.entries[index]
        if not entry then break end

        local ry = list_y + 2 + row * row_h
        if bx and overlaps(bx, by, bw, bh, inner_x, ry, inner_w, row_h) then
            st.selected[index] = true
            st.cursor = index
        end
        local selected = sel.has(st, index)
        if selected then
            retros.draw_rect(inner_x, ry, inner_w, row_h, c.selection)
        end
        if index == st.cursor then
            -- Where a keyboard-opened menu should appear. Only the view knows where a row
            -- ended up, and F10 has no pointer position to borrow.
            st.selected_at = { x = inner_x + 12, y = ry + row_h }
        end
        local dropping = drop_target(ui, st, entry, inner_x, ry, inner_w, row_h)
        local text_color = selected and c.selection_text or c.field_text

        local icon = 10
        M.glyph(ui, inner_x + 2, ry + (row_h - icon) // 2, icon, entry.is_dir)
        local name_x = inner_x + icon + 6
        retros.draw_text(name_x, ry + 2, ui.ellipsize(entry.name, name_w - icon - 10), text_color)

        -- Directories have no meaningful size without walking them, and ".." has no
        -- metadata at all, so both leave the numeric columns blank.
        if size_w > 0 and not entry.is_dir then
            local text = paths.human_size(entry.size)
            retros.draw_text(inner_x + name_w + size_w - 4 - ui.text_width(text), ry + 2, text,
                text_color)
        end
        if date_w > 0 and not entry.parent then
            local text = paths.date(entry.modified, date_time)
            retros.draw_text(inner_x + name_w + size_w + 2, ry + 2, text, text_color)
        end

        if dropping then M.outline(ui, inner_x, ry, inner_w, row_h) end
        hit(ui, st, index, inner_x, ry, inner_w, row_h, res)
    end

    -- A right-click on the empty part of the list is a right-click on the directory, and
    -- must not be swallowed by the field just because no row was under it.
    if not res.menu and ui.mouse.right_pressed and ui.hovered(x, list_y, w, list_h) then
        res.menu_empty = true
    end

    -- The scrollbar is inside the field but is not empty space: a press on it drags the
    -- thumb, and must not also start a sweep behind it.
    local band_w = w - (bar_w > 0 and bar_w + 4 or 0)
    start_band(ui, st, res, x, list_y, band_w, list_h)
    draw_band(ui, st, x + 1, list_y + 1, band_w - 2, list_h - 2)

    if bar_w > 0 then
        st.top = ui.scrollbar(x + w - 2 - bar_w, list_y + 2, bar_w, list_h - 4, st.top,
            #st.entries, visible)
    end

    st.rows_visible, st.cols = visible, 1
    return res
end

--- A grid of large icons with the name underneath.
function M.icons(ui, st, x, y, w, h)
    local c, res = ui.color, {}
    local cell_w, cell_h = 76, 54
    local icon = 28

    ui.field(x, y, w, h)
    local visible = math.max(1, (h - 4) // cell_h)

    local function columns(width) return math.max(1, (width - 4) // cell_w) end
    local cols = columns(w)
    local total_rows = math.ceil(#st.entries / cols)
    local bar_w = 0
    if total_rows > visible then
        bar_w = 12
        cols = columns(w - bar_w)
        total_rows = math.ceil(#st.entries / cols)
    end

    reveal(st, cols, visible)
    wheel(ui, st, x, y, w, h, math.max(0, total_rows - visible))

    local bx, by, bw, bh = band_rect(st)
    if bx then sel.clear(st) end

    for row = 0, visible - 1 do
        for col = 0, cols - 1 do
            local index = (st.top + row) * cols + col + 1
            local entry = st.entries[index]
            if entry then
                local cx = x + 2 + col * cell_w
                local cy = y + 2 + row * cell_h
                if bx and overlaps(bx, by, bw, bh, cx, cy, cell_w, cell_h) then
                    st.selected[index] = true
                    st.cursor = index
                end
                local selected = sel.has(st, index)
                if selected then
                    retros.draw_rect(cx, cy, cell_w, cell_h, c.selection)
                end
                if index == st.cursor then
                    st.selected_at = { x = cx + cell_w // 2, y = cy + cell_h }
                end
                M.glyph(ui, cx + (cell_w - icon) // 2, cy + 4, icon, entry.is_dir)

                local label = ui.ellipsize(entry.name, cell_w - 6)
                local color = selected and c.selection_text or c.field_text
                retros.draw_text(cx + (cell_w - ui.text_width(label)) // 2,
                    cy + 4 + icon + 4, label, color)

                if drop_target(ui, st, entry, cx, cy, cell_w, cell_h) then
                    M.outline(ui, cx, cy, cell_w, cell_h)
                end
                hit(ui, st, index, cx, cy, cell_w, cell_h, res)
            end
        end
    end

    -- Same as the detail view: the gaps between the icons still belong to the directory.
    if not res.menu and ui.mouse.right_pressed and ui.hovered(x, y, w, h) then
        res.menu_empty = true
    end

    -- Same reason as the detail view: the scrollbar is not empty space.
    local band_w = w - (bar_w > 0 and bar_w + 4 or 0)
    start_band(ui, st, res, x, y, band_w, h)
    draw_band(ui, st, x + 1, y + 1, band_w - 2, h - 2)

    if bar_w > 0 then
        st.top = ui.scrollbar(x + w - 2 - bar_w, y + 2, bar_w, h - 4, st.top, total_rows, visible)
    end

    st.rows_visible, st.cols = visible, cols
    return res
end

return M
