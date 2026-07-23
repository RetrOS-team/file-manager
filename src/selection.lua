-- Which items are picked out, and the four gestures that change that.
--
-- The selection is a *set of indices* into st.entries plus a cursor, rather than the
-- single index it used to be. The cursor is not the selection: it is where the keyboard
-- is, which is also where a Shift range extends from, and it has to survive a sweep of the
-- pointer that selected forty files without pretending one of them is "the" file.
--
-- Indices rather than paths because the set never outlives the listing: every refresh
-- rebuilds st.entries and resets the selection with it, so there is no window in which an
-- index could point at the wrong file.
--
-- Pure state; nothing here draws, and nothing here touches the disk. Both views and
-- main.lua go through it, which is what keeps "what is selected" from being decided in two
-- places that can disagree.

local M = {}

function M.has(st, index)
    return st.selected[index] == true
end

--- Is `index` the entire selection? This is the question behind "click again to open", and
--- it is asked of the raw set rather than of `entries` below so that ".." answers it too:
--- the second click on it has to navigate, not ask for a third.
function M.is_only(st, index)
    if not st.selected[index] then return false end
    for i in pairs(st.selected) do
        if i ~= index then return false end
    end
    return true
end

--- Exactly one item, with the keyboard and the Shift anchor following it. This is what a
--- plain click and every keyboard move do.
function M.only(st, index)
    st.selected = { [index] = true }
    st.cursor, st.anchor = index, index
    st.reveal = true
end

function M.toggle(st, index)
    st.selected[index] = (not st.selected[index]) or nil
    st.cursor, st.anchor = index, index
    st.reveal = true
end

--- Everything between the anchor and `index`. The anchor deliberately stays where it was,
--- so Shift+clicking around sweeps from the same end rather than from the last click.
function M.range(st, index)
    local from, to = st.anchor or index, index
    if from > to then from, to = to, from end
    st.selected = {}
    for i = from, to do st.selected[i] = true end
    st.cursor, st.reveal = index, true
end

function M.clear(st)
    st.selected = {}
end

function M.all(st)
    st.selected = {}
    for i, entry in ipairs(st.entries) do
        if not entry.parent then st.selected[i] = true end
    end
    st.reveal = true
end

--- The picked-out entries, in list order. ".." is a direction, not a file: a sweep of the
--- pointer may well cross it, but it is never something to copy, move or delete, so it
--- leaves by the one door every file operation comes through.
function M.entries(st)
    local out = {}
    for i, entry in ipairs(st.entries) do
        if st.selected[i] and not entry.parent then out[#out + 1] = entry end
    end
    return out
end

function M.count(st)
    return #M.entries(st)
end

--- What the status bar and the drag ghost call the selection.
function M.label(st)
    local items = M.entries(st)
    if #items == 1 then return items[1].name end
    return string.format("%d items", #items)
end

return M
