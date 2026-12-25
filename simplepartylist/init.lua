-- Simple Party List 1.1.0 — new for XIFO (not a port). The party as the screenshot ask had it: a frameless
-- list floating over the world, one row per member — status icons, the leader's star, the name, the
-- distance in yalms, and the HP, MP and TP bars with their values — standing in for the game's party
-- window (hidden while the list is up). Drag the list to move it, drag its bottom-right corner to
-- resize it; the place and the size are kept per account. A click on a row targets that member.
--
-- The list is HUD elements, not a window, and that is deliberate: the modern UI places its mod windows
-- from its own saved layout — a mod cannot write it, and a full-canvas window swallows the Area's own
-- drag — so a window's place cannot be moved from the mod there, while the HUD layer moves the same
-- way in both UIs (the recastbar and target-bar's pattern, proven in game). The elements are replaced
-- by id (put keeps the handlers): the background, one row per member, the grip's corner marks and the
-- grip last — removed and re-put every draw, so it stands topmost for the press over the last row's
-- hit rect however the party grows. Each row's invisible hit rect takes the clicks and the drags: a
-- click targets its member, a drag moves the list (the HUD drag's dx is the whole distance from the
-- press, so the place is the grab's place plus it). While a drag is on, the list follows the pointer
-- on the frame event, not on the 0.25 s timer (the recastbar's rule), and the signature gate is
-- cleared so the redraw is not skipped.
--
-- The game's party window is hidden with ui.native.hide("party") (the ui.native permission) and comes
-- back when the list comes down; the host releases the hide on unload. The leader's star is star.png
-- (made here, not the game's art); a client that cannot load it marks the leader with a gold name.

local PAD = 6                 -- the list's padding (UI units; scaled by ui_scale at draw)
local ROW_H = 52              -- the row pitch: name band, three bars, slack
local NAME_Y = 1              -- the name band's top within a row
local BAR_Y = { 17, 27, 37 }  -- the HP, MP and TP bars' tops within a row
local BAR_H = 7
local LABEL_W = 20            -- the HP/MP/TP labels' room at the left
local VALUE_W = 44            -- the values' gutter at the right
local DIST_W = 42             -- the distance readout's room at the right of the name band
local GRIP = 14               -- the resize grip's corner square
local ICON, ICON_GAP, MAX_ICONS = 13, 2, 6
local NAME_CLIP = 16
local MIN_W, MAX_W = 200, 640
local MAX_H = 900
-- The classic design's row: a name line over one bar line, so a shorter row. Its status icons sit in
-- a small grid at the left; its HP and MP gauges run side by side below, and it has no TP bar.
local ROW_H_CLASSIC = 38
local C_ICON, C_ICON_GAP, C_ICON_COLS = 11, 2, 3
local C_BAR_Y, C_BAR_H = 21, 12
local C_LABEL_W, C_VALUE_W = 18, 30
-- The row height and the two-row floor follow the design: the floor is two rows of whichever the
-- list is drawn in, so a list dragged smaller than its party hides the rows past its bottom whole.
local function row_height()
  return settings.get("design") == "Classic" and ROW_H_CLASSIC or ROW_H
end
local function min_height()
  return 2 * row_height() + 2 * PAD
end
local MAX_ROWS = 18           -- our party 0..5, the alliance's 6..17
local STORE_KEY = "partylist"

-- Colours (the screenshot's): HP pink-red, MP cream-green, TP blue — flat fills over the dark track,
-- the fill inset a pixel so the track reads as its frame; the name white with a black outline, the
-- distance blue, the leader's star gold.
local C = {
  -- The client's own bar colours — its theme palette's hp, mp and tp — so the list's bars match the
  -- game's UI. (The earlier look was a red, a green and a blue of our own.)
  bar = { { 233, 76, 91 }, { 65, 158, 230 }, { 219, 161, 59 } },
  track = { 14, 14, 20, 210 },
  name = { 250, 248, 240 },
  outline = { 0, 0, 0, 255 },
  label = { 185, 185, 195 },
  value = { 255, 255, 255 },
  dist = { 121, 184, 236 },
  star = { 255, 214, 84 },
  target = { 255, 230, 64 },
  grip = { 205, 205, 215, 170 },
}
-- Background colours: the dark the list started with, a dark steel grey, a dark blue. The Background
-- Colour setting picks one; the Background Opacity setting sets how solid it is.
local BG_COLORS = {
  ["Dark"] = { 10, 12, 18 },
  ["Steel Grey"] = { 60, 66, 76 },
  ["Dark Blue"] = { 20, 36, 70 },
  -- The client's own panel surface (theme.json), for a list that reads as part of the UI.
  ["Client Surface"] = { 20, 33, 44 },
}
local BAR_LABEL = { "HP", "MP", "TP" }
-- The jobs by id (the client's own order: 1 Warrior .. 22 Rune Fencer, 0 none), for the icons at the
-- left of the rows and their names in the tips. The icons are the client's own original pictograms
-- (its modern pack's, per its manifest "not a copied retail emblem"), sliced from its jobs atlas into
-- icons/jobs/; a client that cannot load them drops them, as it does the star.
local JOB_NAMES = { "WAR", "MNK", "WHM", "BLM", "RDM", "THF", "PLD", "DRK", "BST", "BRD", "RNG", "SAM",
  "NIN", "DRG", "SMN", "BLU", "COR", "PUP", "DNC", "SCH", "GEO", "RUN" }
local JOB_FULL = { "Warrior", "Monk", "White Mage", "Black Mage", "Red Mage", "Thief", "Paladin",
  "Dark Knight", "Beastmaster", "Bard", "Ranger", "Samurai", "Ninja", "Dragoon", "Summoner", "Blue Mage",
  "Corsair", "Puppetmaster", "Dancer", "Scholar", "Geomancer", "Rune Fencer" }

local override = nil         -- //partylist's session toggle; nil follows the setting
local place = nil            -- {x, y, w, h}: the place in window pixels, the size in UI units
local sized = nil            -- the size is the player's once they drag the grip; nil: the list hugs
local last_n = nil           -- the rows last drawn, for the party's growth growing the list
local drag_from = nil        -- {x, y} the place at a move-drag's press
local size_from = nil        -- {w, h} the size at a resize-drag's press
local last_sig = nil
local last_rows = nil        -- the rows last drawn, for the click handlers
local shown_n = 0            -- rows drawn last time, for the surplus removal
local icon_n = {}            -- per row, the icons drawn last time
local drawn = false          -- the elements stand
local native_hidden = nil    -- whether we hide the game's party window now
local native_perm_warned = false
local target_perm_warned = false
local star_ok = true         -- the star PNG loaded once; false: the leader's name goes gold
local job_icons_ok = true    -- the job icons load once; false: the rows go without them

local PL = {}

local function visible()
  if override ~= nil then return override end
  return settings.get("on") ~= false
end
PL.visible = visible

-- The rows: game.party()'s records in slot order, the alliance setting deciding how far it reaches
-- (our party 0..5, the others 6..17). The distance is the loaded member's; nil when they are away.
local function members()
  local ok, list = pcall(game.party)
  if not ok or type(list) ~= "table" then return nil end
  local all = settings.get("alliance") == true
  local out = {}
  for _, m in ipairs(list) do
    if type(m) == "table" and (all or (m.slot or 0) < 6) then
      local dist
      if m.in_zone and m.id then
        local eok, e = pcall(game.entity, m.id)
        if eok and type(e) == "table" then dist = e.distance end
      end
      out[#out + 1] = { m = m, dist = dist }
    end
  end
  return out
end
PL.members = members

-- The content scale: the setting as a multiplier (0.5..2) for the names, icons, bars and the pitch.
-- The corner grip stretches the list; this grows and shrinks what is drawn inside it.
local function scale()
  return math.max(0.5, math.min(2.0, tonumber(settings.get("scale")) or 1.0))
end

-- What the list says, so a redraw happens only when something on it changed.
local function signature(rows, w, h, u, sc, bg, tgt, bgcol, design)
  local t = { w, h, u, sc, bg, tgt or -1, bgcol or "?", design or "?", settings.get("distance") == true and 1 or 0,
    settings.get("job_icons") ~= false and 1 or 0, settings.get("bar_percent") == true and 1 or 0,
    settings.get("bar_value_colors") ~= false and 1 or 0 }
  for _, r in ipairs(rows) do
    local m = r.m
    t[#t + 1] = m.id or -1
    t[#t + 1] = m.name or ""
    t[#t + 1] = m.main_job or 0
    t[#t + 1] = ("%.3f"):format(m.hpp or 0)
    t[#t + 1] = ("%.3f"):format(m.mpp or 0)
    t[#t + 1] = m.tp or 0
    t[#t + 1] = m.hp_max or 0
    t[#t + 1] = m.leader and 1 or 0
    t[#t + 1] = r.dist and ("%.1f"):format(r.dist) or "-"
    for _, b in ipairs(m.buffs or {}) do t[#t + 1] = b end
  end
  return table.concat(t, "|")
end
PL.signature = signature

-- Long names clip to the room the icons leave.
local function clip(s, n)
  if #s > n then return s:sub(1, n - 2) .. ".." end
  return s
end
PL.clip = clip

-- Takes one row's drawn elements down. The bar ids are row-then-bar (t12 is row 1's MP track), so
-- they are named out whole here: a prefix loop ("t1" .. row) transposes them and takes another
-- row's bars while leaving the surplus row's own standing.
local function remove_row(i)
  hud.remove("n" .. i)
  hud.remove("d" .. i)
  hud.remove("s" .. i)
  hud.remove("j" .. i)
  for b = 1, 3 do
    hud.remove("t" .. i .. b)
    hud.remove("f" .. i .. b)
    hud.remove("l" .. i .. b)
    hud.remove("v" .. i .. b)
    hud.remove("p" .. i .. b)
  end
  for k = 1, MAX_ICONS do
    hud.remove("i" .. i .. "_" .. k)
  end
end

-- Takes the list down: every element goes but the handler-carrying ones — a remove takes a handler
-- with it — those hide, stood for the next draw. The gates reset.
local function clear()
  if not drawn then return end
  drawn = false
  hud.remove("bg")
  for i = 1, MAX_ROWS do
    remove_row(i)
    hud.set("hit" .. i, { visible = false })
  end
  hud.set("grip", { visible = false })
  hud.remove("grip1")
  hud.remove("grip2")
  hud.remove("grip3")
  last_sig = nil
  last_rows = nil
  shown_n = 0
  icon_n = {}
end
PL.clear = clear

-- The place and size in force: the saved one, or a default near the top left. A list that has
-- never been resized hugs the party (its height follows the rows); a saved size is the player's.
local function ensure_place(rows)
  if place then return end
  local s = storage.account[STORE_KEY]
  local saved = type(s) == "table"
  local n = rows and #rows or 6
  place = {
    x = (saved and tonumber(s.x)) or 24,
    y = (saved and tonumber(s.y)) or 120,
    w = math.max(MIN_W, math.min(MAX_W, (saved and tonumber(s.w)) or 300)),
    h = math.max(min_height(), math.min(MAX_H, (saved and tonumber(s.h)) or (n * row_height() + 2 * PAD))),
  }
  sized = saved and s.sized == true
  if not sized then
    place.h = math.max(min_height(), math.min(MAX_H, n * row_height() + 2 * PAD))
  end
end
PL.ensure_place = ensure_place

-- The list as HUD elements, replaced by id: the background, one row per member, the grip's corner
-- marks and the grip last.
local function draw()
  if not visible() then
    if native_hidden then
      native_hidden = nil
      pcall(ui.native.hide, "party", false)
    end
    return clear()
  end
  local rows = members()
  if not rows or #rows == 0 then
    -- No party (the lobby, or logged out): the list comes down, the game's window stays back.
    return clear()
  end
  ensure_place(rows)
  -- The list that has never been resized hugs the party: its height follows the rows, so a member
  -- joining shows at once. Once the player drags the grip the size is theirs — and a party's growth
  -- grows it again, the shrunk size giving way to the new faces.
  if not sized then
    place.h = math.max(min_height(), math.min(MAX_H, math.min(MAX_ROWS, #rows) * row_height() + 2 * PAD))
  elseif last_n and #rows > last_n then
    place.h = math.max(place.h, math.max(min_height(), math.min(MAX_H, #rows * row_height() + 2 * PAD)))
  end
  last_n = #rows
  if settings.get("hide_native") ~= false then
    -- Retried while it is not hidden, so a grant takes effect at once; told once.
    if not native_hidden then
      local ok = pcall(ui.native.hide, "party", true)
      if ok then
        native_hidden = true
      elseif not native_perm_warned then
        native_perm_warned = true
        chat.add("Simple Party List: needs the ui.native permission to hide the game's party window (/lua settings partylist).")
      end
    end
  elseif native_hidden then
    native_hidden = nil
    pcall(ui.native.hide, "party", false)
  end

  local scr = hud.screen()
  local u = scr.ui_scale or 1
  local sc = scale()
  local s = u * sc
  local row_h = row_height()
  local bg = math.max(0, math.min(100, tonumber(settings.get("background")) or 0))
  local bgcol = settings.get("background_color")
  local bgc = BG_COLORS[bgcol] or BG_COLORS.Dark
  local pct = settings.get("bar_percent") == true
  local valcol = settings.get("bar_value_colors") ~= false
  -- The current target's id, so the row it belongs to can wear the target's yellow.
  local tgt
  local pok, pl = pcall(game.player)
  if pok and type(pl) == "table" then tgt = pl.target end
  local sig = signature(rows, place.w, place.h, u, sc, bg, tgt, bgcol, settings.get("design"))
  if sig == last_sig then return end
  last_rows = rows

  local x, y = place.x, place.y
  local w, h = place.w * s, place.h * s
  -- The rows that fit the list's height: the HUD elements draw whole — there is no clip — so the
  -- rows past the bottom hide rather than hang below the panel (the window version clipped them
  -- mid-row). Growing the list brings them back.
  local fit = math.max(1, math.floor((h - 2 * PAD * s) / (row_h * s)))
  local shown = math.min(MAX_ROWS, #rows, fit)

  -- The background panel, always stood (a remove and a late re-put would append it over the rows),
  -- on the layer under everything — the elements sort by layer in both UIs, so it cannot end up over
  -- them however the list stands; at 0 it stands at no opacity.
  hud.rect("bg", { x = x, y = y, w = w, h = h, round = 3 * s, layer = -1,
    colour = { bgc[1], bgc[2], bgc[3], math.floor(255 * bg / 100 + 0.5) } })
  -- Stood from here on: a draw that fails below takes the whole list down on the tick's guard rather
  -- than leaving an orphaned panel, and the signature stands unset so the next tick retries the lot.
  drawn = true

  local bar_x = x + (PAD + LABEL_W) * s
  local bar_w = math.max(20 * s, w - (PAD + VALUE_W) * s - (PAD + LABEL_W) * s)
  for i = 1, shown do
    local r = rows[i]
    local m = r.m
    local ry = y + (PAD + (i - 1) * row_h) * s
    if settings.get("design") == "Classic" then
      -- The classic row: a status-icon grid at the left, the leader's star, the job glyph and the
      -- name on the top line with the distance at the right, and the HP and MP gauges side by side
      -- below. No TP bar; the modern design's TP elements go.
      local buffs = m.buffs or {}
      local n = math.min(MAX_ICONS, #buffs)
      local col_x = x + PAD * s
      for k = 1, n do
        local tip
        local sok, name = pcall(res.status, buffs[k])
        if sok and name then tip = { title = name } end
        local col = (k - 1) % C_ICON_COLS
        local irow = math.floor((k - 1) / C_ICON_COLS)
        hud.icon("i" .. i .. "_" .. k, { kind = "status", id = buffs[k],
          x = col_x + col * (C_ICON + C_ICON_GAP) * s,
          y = ry + (1 + irow * (C_ICON + C_ICON_GAP)) * s,
          size = C_ICON * s, tip = tip })
      end
      for k = (icon_n[i] or 0), n + 1, -1 do
        hud.remove("i" .. i .. "_" .. k)
      end
      icon_n[i] = n
      -- The top line, starting after the icon column: the leader's star, the job glyph, the name.
      local tx = col_x + (C_ICON_COLS * (C_ICON + C_ICON_GAP) + 2) * s
      if m.leader and star_ok then
        local ok = pcall(hud.image, "s" .. i, { path = "star.png", x = tx, y = ry + NAME_Y * s,
          w = 12 * s, h = 12 * s })
        if not ok then star_ok = false end
        tx = tx + 13 * s
      else
        hud.remove("s" .. i)
      end
      if settings.get("job_icons") ~= false and job_icons_ok then
        local jn = JOB_NAMES[m.main_job or 0]
        if jn then
          local ok = pcall(hud.image, "j" .. i, { path = "icons/jobs/" .. string.lower(jn) .. ".png",
            x = tx, y = ry + NAME_Y * s, w = 12 * s, h = 12 * s,
            tip = { title = JOB_FULL[m.main_job] or jn } })
          if not ok then job_icons_ok = false end
          tx = tx + 13 * s
        else
          hud.remove("j" .. i)
        end
      else
        hud.remove("j" .. i)
      end
      hud.text("n" .. i, { x = tx, y = ry + NAME_Y * s, text = clip(m.name or "?", NAME_CLIP),
        size = 1.0 * sc, font = "bold",
        colour = (tgt and m.id == tgt) and C.target or (m.leader and not star_ok) and C.star or C.name,
        outline = C.outline })
      if settings.get("distance") == true and r.dist then
        hud.text("d" .. i, { x = x + w - PAD * s, y = ry + NAME_Y * s, text = ("%.1fy"):format(r.dist),
          size = 0.9 * sc, align = "right", colour = C.dist, outline = C.outline })
      else
        hud.remove("d" .. i)
      end
      -- The bottom line: the HP gauge (left) and the MP gauge (right), side by side.
      local area_x = col_x + (C_ICON_COLS * (C_ICON + C_ICON_GAP) + 2) * s
      local area_w = (x + w - PAD * s) - area_x
      local hp_w = math.floor(area_w * 0.55)
      local by = ry + C_BAR_Y * s
      for g = 1, 2 do
        local gx = area_x + ((g - 1) * (hp_w + 4 * s))
        local gw = (g == 1) and hp_w or (area_w - hp_w - 4 * s)
        local frac, val
        if g == 1 then
          frac = (m.hp_max and m.hp_max > 0) and ((m.hp or 0) / m.hp_max) or ((m.hpp or 0) / 100)
          val = tostring(m.hp or 0)
        else
          frac = (m.mpp or 0) / 100
          val = tostring(m.mp or 0)
        end
        frac = math.max(0, math.min(1, frac))
        hud.text("l" .. i .. g, { x = gx, y = by - 1 * s, text = BAR_LABEL[g],
          size = 0.8 * sc, colour = C.label })
        local gbx = gx + C_LABEL_W * s
        local gbw = math.max(10 * s, gw - (C_LABEL_W + C_VALUE_W) * s)
        hud.rect("t" .. i .. g, { x = gbx, y = by, w = gbw, h = C_BAR_H * s, colour = C.track })
        if frac > 0 then
          hud.rect("f" .. i .. g, { x = gbx + s, y = by + s, h = (C_BAR_H - 2) * s,
            w = math.max(s, (gbw - 2 * s) * frac), colour = C.bar[g] })
        else
          hud.remove("f" .. i .. g)
        end
        hud.text("v" .. i .. g, { x = gx + gw, y = by - 1 * s, text = val, size = 0.8 * sc,
          align = "right", colour = valcol and C.bar[g] or C.value })
        if pct then
          hud.text("p" .. i .. g, { x = gbx + gbw / 2, y = by + 1 * s,
            text = ("%.0f%%"):format(frac * 100), size = 0.7 * sc, align = "center",
            colour = C.value, outline = C.outline, layer = 1 })
        else
          hud.remove("p" .. i .. g)
        end
      end
      -- The classic design has no TP bar: the modern one's elements go.
      hud.remove("t" .. i .. 3)
      hud.remove("f" .. i .. 3)
      hud.remove("l" .. i .. 3)
      hud.remove("v" .. i .. 3)
      hud.remove("p" .. i .. 3)
    else
    -- The name band: the job's icon at the left, the leader's star after it (or a gold name when the
    -- star cannot be drawn), the name, the distance at the right.
    local nx = x + PAD * s
    if settings.get("job_icons") ~= false and job_icons_ok then
      local jn = JOB_NAMES[m.main_job or 0]
      if jn then
        local ok = pcall(hud.image, "j" .. i, { path = "icons/jobs/" .. string.lower(jn) .. ".png",
          x = nx, y = ry + NAME_Y * s, w = 13 * s, h = 13 * s, tip = { title = JOB_FULL[m.main_job] or jn } })
        if not ok then job_icons_ok = false end
        nx = nx + 14 * s
      else
        hud.remove("j" .. i)
      end
    else
      hud.remove("j" .. i)
    end
    if m.leader and star_ok then
      local ok = pcall(hud.image, "s" .. i, { path = "star.png", x = nx, y = ry + NAME_Y * s,
        w = 13 * s, h = 13 * s })
      if not ok then star_ok = false end
      nx = nx + 14 * s
    else
      hud.remove("s" .. i)
    end
    hud.text("n" .. i, { x = nx, y = ry + NAME_Y * s, text = clip(m.name or "?", NAME_CLIP),
      size = 1.0 * sc, font = "bold",
      colour = (tgt and m.id == tgt) and C.target or (m.leader and not star_ok) and C.star or C.name,
      outline = C.outline })
    if settings.get("distance") == true and r.dist then
      hud.text("d" .. i, { x = x + w - PAD * s, y = ry + NAME_Y * s, text = ("%.1fy"):format(r.dist),
        size = 0.9 * sc, align = "right", colour = C.dist, outline = C.outline })
    else
      hud.remove("d" .. i)
    end
    -- The status icons, right-aligned before the distance's room, each named in its tip.
    local buffs = m.buffs or {}
    local n = math.min(MAX_ICONS, #buffs)
    local right = x + w - (PAD + DIST_W) * s - 6 * s
    for k = 1, n do
      local tip
      local sok, name = pcall(res.status, buffs[k])
      if sok and name then tip = { title = name } end
      hud.icon("i" .. i .. "_" .. k, { kind = "status", id = buffs[k],
        x = right - (n - k + 1) * (ICON + ICON_GAP) * s + ICON_GAP * s, y = ry + 2 * s,
        size = ICON * s, tip = tip })
    end
    for k = (icon_n[i] or 0), n + 1, -1 do
      hud.remove("i" .. i .. "_" .. k)
    end
    icon_n[i] = n
    -- The three bars: the dark track, the fill inset a pixel (the track reads as its frame), the
    -- value at the right of the gutter.
    for b = 1, 3 do
      local by = ry + BAR_Y[b] * s
      local frac, val
      if b == 1 then
        frac = (m.hp_max and m.hp_max > 0) and ((m.hp or 0) / m.hp_max) or ((m.hpp or 0) / 100)
        val = tostring(m.hp or 0)
      elseif b == 2 then
        frac = (m.mpp or 0) / 100
        val = tostring(m.mp or 0)
      else
        frac = (m.tp or 0) / 3000
        val = tostring(m.tp or 0)
      end
      frac = math.max(0, math.min(1, frac))
      hud.rect("t" .. i .. b, { x = bar_x, y = by, w = bar_w, h = BAR_H * s, colour = C.track })
      if frac > 0 then
        hud.rect("f" .. i .. b, { x = bar_x + u, y = by + u, h = (BAR_H - 2) * s,
          w = math.max(u, (bar_w - 2 * s) * frac), colour = C.bar[b] })
      else
        hud.remove("f" .. i .. b)
      end
      hud.text("l" .. i .. b, { x = x + PAD * s, y = by - u, text = BAR_LABEL[b], size = 0.8 * sc,
        colour = C.label })
      hud.text("v" .. i .. b, { x = x + w - PAD * s, y = by - u, text = val, size = 0.8 * sc,
        align = "right", colour = valcol and C.bar[b] or C.value })
      if pct then
        hud.text("p" .. i .. b, { x = bar_x + bar_w / 2, y = by - 2 * s,
          text = ("%.0f%%"):format(frac * 100), size = 0.6 * sc, align = "center",
          colour = C.value, outline = C.outline, layer = 1 })
      else
        hud.remove("p" .. i .. b)
      end
    end
    end
    -- The row's hit rect: the clicks and the drags, over the row's whole band. Stood hidden at
    -- load, so this shows it in place: a remove would take its handler with it.
    hud.set("hit" .. i, { x = x, y = y + (i - 1) * row_h * s, w = w, h = row_h * s, visible = true })
  end
  -- The rows beyond the party: their hit rects hide, stood for when the party grows again.
  for i = shown + 1, MAX_ROWS do
    hud.set("hit" .. i, { visible = false })
  end
  -- The surplus rows' elements go when the party shrinks.
  for i = shown + 1, shown_n do
    remove_row(i)
    icon_n[i] = nil
  end
  shown_n = shown

  -- The resize grip: three dashes stepping up the corner, and the invisible square over them — on
  -- the layer over everything, so the press finds it over the last row's hit rect. Stood hidden at
  -- load: a remove would take its handler with it, so it is shown and hidden by hud.set.
  hud.rect("grip1", { x = x + w - 13 * s, y = y + h - 3.5 * s, w = 4 * s, h = 1.5 * s, colour = C.grip,
    layer = 1 })
  hud.rect("grip2", { x = x + w - 9 * s, y = y + h - 7.5 * s, w = 4 * s, h = 1.5 * s, colour = C.grip,
    layer = 1 })
  hud.rect("grip3", { x = x + w - 5 * s, y = y + h - 11.5 * s, w = 4 * s, h = 1.5 * s, colour = C.grip,
    layer = 1 })
  hud.set("grip", { x = x + w - GRIP * s, y = y + h - GRIP * s, w = GRIP * s, h = GRIP * s,
    visible = true })
  last_sig = sig
end

-- A row's hit rect: a click targets its member, a drag moves the list. The HUD drag's dx is the whole
-- distance from the press, so the place is the grab's place plus it (the recastbar's rule).
local function row_handler(i)
  return function(_, e)
    -- Toggled off mid-drag: the drag ends here, and the list does not come back up under the hand.
    if not visible() then
      if e.kind == "drag" or e.kind == "drag_end" then drag_from = nil end
      return
    end
    if e.kind == "drag_start" then
      drag_from = { x = place.x, y = place.y }
    elseif (e.kind == "drag" or e.kind == "drag_end") and drag_from then
      place.x = drag_from.x + (e.dx or 0)
      place.y = drag_from.y + (e.dy or 0)
      local ok, scr = pcall(hud.screen)
      if ok and type(scr) == "table" and scr.width and scr.height then
        place.x = math.max(-place.w * (scr.ui_scale or 1) * scale() + 80, math.min(scr.width - 80, place.x))
        place.y = math.max(0, math.min(scr.height - 30, place.y))
      end
      last_sig = nil
      if e.kind == "drag_end" then
        drag_from = nil
        storage.account[STORE_KEY] = { x = place.x, y = place.y, w = place.w, h = place.h,
          sized = sized == true }
        storage.save()
      end
    elseif e.kind == "click" and e.button ~= "right" then
      local r = last_rows and last_rows[i]
      if r and r.m.in_zone and r.m.id then
        local ok = pcall(game.target, r.m.id)
        if not ok and not target_perm_warned then
          target_perm_warned = true
          chat.add("Simple Party List: click-to-target needs the actions permission (/lua settings partylist).")
        end
      end
    end
  end
end

for i = 1, MAX_ROWS do
  hud.on("hit" .. i, row_handler(i))
end

-- The grip's corner: a drag resizes the list (the size in UI units, the drag in window pixels).
hud.on("grip", function(_, e)
  if not visible() then
    if e.kind == "drag" or e.kind == "drag_end" then size_from = nil end
    return
  end
  if e.kind == "drag_start" then
    -- The grip's grabbed: from here the size is the player's, the hug stands down.
    sized = true
    size_from = { w = place.w, h = place.h }
  elseif (e.kind == "drag" or e.kind == "drag_end") and size_from then
    local u = 1
    local ok, scr = pcall(hud.screen)
    if ok and type(scr) == "table" then u = scr.ui_scale or 1 end
    local sc = scale()
    place.w = math.max(MIN_W, math.min(MAX_W, size_from.w + (e.dx or 0) / (u * sc)))
    place.h = math.max(min_height(), math.min(MAX_H, size_from.h + (e.dy or 0) / (u * sc)))
    last_sig = nil
    if e.kind == "drag_end" then
      size_from = nil
      storage.account[STORE_KEY] = { x = place.x, y = place.y, w = place.w, h = place.h, sized = true }
      storage.save()
    end
  end
end)

-- The handler-carrying elements stand hidden from the start: a remove takes a handler with it, so
-- they are stood once here and shown and hidden by hud.set from now on — the surplus and the
-- take-down never remove them, and the handlers live as long as the mod does.
for i = 1, MAX_ROWS do
  hud.rect("hit" .. i, { x = 0, y = 0, w = 1, h = 1, colour = { 0, 0, 0, 1 }, visible = false })
end
hud.rect("grip", { x = 0, y = 0, w = 1, h = 1, colour = { 0, 0, 0, 1 }, visible = false, layer = 1 })

-- While a drag is on, the list follows the pointer every frame: the 0.25 s timer alone leaves it
-- jumping behind the hand (the recastbar's frame pattern).
events.on("frame", function()
  if drag_from or size_from then
    local ok = pcall(draw)
    if not ok then clear(); last_sig = nil end
  end
end)

-- The party changed, the settings moved, the zone turned: the next tick redraws at once.
events.on("party_change", function() last_sig = nil end)
events.on("settings_changed", function() last_sig = nil end)
events.on("zone_change", function() last_sig = nil end)
events.on("target_change", function() last_sig = nil end)
events.on("logout", clear)

local function cmd(arg)
  if arg == "reset" then
    storage.account[STORE_KEY] = nil
    storage.save()
    place = nil
    sized = nil
    last_sig = nil
    chat.add("Simple Party List: place reset.")
    local ok = pcall(draw)
    if not ok then clear(); last_sig = nil end
    return
  elseif arg == "center" then
    -- A way out when a panel over the list takes the clicks (the HUD's press will not go through one).
    pcall(draw)
    if not place then return end
    local ok, scr = pcall(hud.screen)
    if ok and type(scr) == "table" and scr.width and scr.height then
      local u = scr.ui_scale or 1
      local sc = scale()
      place.x = math.max(0, math.floor((scr.width - place.w * u * sc) / 2))
      place.y = math.max(0, math.floor((scr.height - place.h * u * sc) / 2))
      storage.account[STORE_KEY] = { x = place.x, y = place.y, w = place.w, h = place.h,
        sized = sized == true }
      storage.save()
      last_sig = nil
      chat.add("Simple Party List: centred.")
      local ok2 = pcall(draw)
      if not ok2 then clear(); last_sig = nil end
    end
    return
  end
  override = not visible()
  chat.add("Simple Party List: " .. (visible() and "on" or "off") .. ".")
  last_sig = nil
  local ok = pcall(draw)
  if not ok then clear(); last_sig = nil end
end

commands.register("partylist", cmd)
commands.register("pl", cmd)

-- Every so often, guarded: the world queries inside are their own, and a failing tick takes the list
-- down rather than leaving it standing on stale data — the signature unset too, so the next tick
-- retries the whole draw instead of waiting for the data to change.
timer.every(0.25, function()
  local ok = pcall(draw)
  if not ok then clear(); last_sig = nil end
end)

-- Up it comes with the mod: the first draw brings the list and the hidden game window.
local ok = pcall(draw)
if not ok then clear(); last_sig = nil end

PARTYLIST = PL
return PL