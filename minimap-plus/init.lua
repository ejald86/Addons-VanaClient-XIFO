-- Minimap Plus: a resizable minimap you drag anywhere — new for XIFO (not a port).
--
-- The map is the client's own (hud.map: the zone map around you, north up, centred on us, our
-- marker on it — the bundled Minimap mod's map element, at any size). The dots are the bundled
-- Minimap mod's (game.entities' radar colours in the compass's, the target larger on a red ring,
-- each named in its tooltip, its dot reach). The grid square is the location panel's
-- (game.info().map_grid, "(H-6)" as client/map.rs Region::grid words it). The zoom range is the
-- built-in minimap's (client/minimap.rs SPAN, 48..512 map pixels across).
--
-- Size and place are the player's: drag the map to move it, drag its bottom-right corner to
-- size it, the wheel over it to zoom, //minimap-plus size/zoom or right-click the map for a
-- menu; the layout is kept in storage.account. The grid square, the dots, the map's opacity,
-- the corner grip's handle and the foes-only dot filter are settings (Extras > Maps).
--
-- Shapes beyond the square are not possible mod-side: the client clips the map to a rectangle
-- in both UIs (client/map.rs draw_window, client/modern/hudmods.rs Kind::Map) and no API gives
-- a mod the map's pixels to mask with (game.map() is metadata; ui.pixels is a mod's own
-- buffer), so a round map would need the client to grow one.
--
-- The elements are replaced by id, never cleared: hud.clear() takes every handler with them, so
-- a clear-and-redraw would kill the grips' handlers at the first frame (the recastbar pattern).
-- The move grip is hidden with visible = false instead of removed, for the same reason. The map
-- element stands at a fixed place — the client re-centres it on the player every frame itself —
-- so its puts are signature-gated and only the dots move under the player.

local SIZE_MIN, SIZE_MAX = 100, 480   -- the map's side in UI units
local SPAN_MIN, SPAN_MAX = 48, 512    -- map pixels across (the built-in minimap's range)
local DEFAULT_SIZE, DEFAULT_SPAN = 211, 160
-- The built-in minimap's three sizes (client/minimap.rs SIZES, the classic UI's layout pixels).
local SIZES = { small = 154, medium = 211, large = 269 }
local MAX_DOTS = 64
local DOT, DOT_BORDER = 4, 2          -- a dot's side and its bordered backing (px, at ui_scale 1)
local DOT_TARGET = 6                  -- the target's dot, on a red ring of its own
local GRIP = 24                       -- the resize grip's side (px)
local EDGE = 12                       -- the default place's gap from the screen's right edge
local TOP = 56                        -- the default place's top (under the screen's edge)

local override = nil        -- //minimap-plus's session toggle; nil follows the setting
local drag = nil            -- {kind = 'move' | 'size', x, y, size} where a drag went down
local drawn = false         -- the elements stand (the move grip is hidden with them)
local move_grip = false     -- the move grip has been put at least once (its handler goes with a remove)
local dot_ids = {}          -- the entity ids with a dot drawn, for the gone removal
local dot_last = {}         -- entity id -> last drawn {x, y, target}, to skip unchanged puts
local last_sig = nil        -- the map's last drawn signature, to skip unchanged puts
local grid = nil            -- the grid square as last read
local grid_shown = false    -- the grid text stands (its removal is gated on it)
local grid_put_key = nil    -- the grid text's last put (text and place), to skip unchanged puts
local grid_at = -math.huge  -- when the grid was last read
local cur = nil             -- the map's last drawn place and size {x, y, size, span}
local noted = false         -- the standard-minimap note said (once per session)

local M = {}

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end
M.clamp = clamp

local function visible()
  if override ~= nil then return override end
  return settings.get("on") ~= false
end

-- A dot's place on the map element, mirroring the client's map drawing (client/map.rs
-- draw_window and client/modern/hudmods.rs Kind::Map): the element's centre is the centre
-- world, a world unit is px_per_unit map pixels, and the map's z runs down the screen's y
-- flipped (north up), the element showing `span` map pixels across its width.
local function dot_at(ex, ez, cx0, cz0, s, z, cx, cy)
  return cx + (ex - cx0) * s * z, cy + (cz0 - ez) * s * z
end
M.dot_at = dot_at

-- Half a screen's quantum: a dot that moved less than that stays put (its element is not
-- re-put), so a standing player costs nothing and a walking one moves the dots smoothly.
local function quantise(v)
  return math.floor(v * 2 + 0.5) / 2
end
M.quantise = quantise

-- Only what stands within reach of the map shown: half the span in yalms, a margin over it,
-- as the bundled Minimap mod computes it.
local function reach(span, s)
  return span / 2 / s * 1.5 + 10
end

-- The layout as it stands: the kept place and size, the defaults for a fresh one, kept on
-- screen whatever the screen did.
local function resolve()
  local scr = hud.screen()
  local u = scr.ui_scale or 1
  local l = storage.account.minimap_plus or {}
  local size = clamp(l.size or DEFAULT_SIZE, SIZE_MIN, SIZE_MAX)
  local span = clamp(l.span or DEFAULT_SPAN, SPAN_MIN, SPAN_MAX)
  local w = size * u
  return {
    x = clamp(l.x or (scr.width - w - EDGE), 0, math.max(0, scr.width - w)),
    y = clamp(l.y or TOP, 0, math.max(0, scr.height - w)),
    size = size, span = span, w = w, u = u, scr = scr,
  }
end

-- Writes the layout whole (x and y fall back to the defaults when never dragged).
local function write_layout(patch)
  local r = resolve()
  local l = storage.account.minimap_plus or {}
  storage.account.minimap_plus = {
    x = patch.x or l.x,
    y = patch.y or l.y,
    size = clamp(patch.size or l.size or DEFAULT_SIZE, SIZE_MIN, SIZE_MAX),
    span = clamp(patch.span or l.span or DEFAULT_SPAN, SPAN_MIN, SPAN_MAX),
  }
  storage.save()
  return r
end
M.write_layout = write_layout

-- Whether the standard (bundled) Minimap mod is enabled: then it owns the minimap and this
-- mod leaves it to it, as XIFO maps does.
local function standard_minimap()
  local ok, list = pcall(mods.installed)
  if not ok or type(list) ~= "table" then return false end
  for _, m in ipairs(list) do
    if m.id == "minimap" and m.enabled then return true end
  end
  return false
end

-- Takes the panel down: the map, the frame, the grid, the resize grip and the dots are
-- removed (no handlers on them); the move grip is hidden, not removed — hud.remove takes an
-- element's handler with it.
local function clear()
  if not drawn then return end
  drawn = false
  for eid in pairs(dot_ids) do
    hud.remove("mmapd" .. eid)
    hud.remove("mmapb" .. eid)
  end
  dot_ids = {}
  dot_last = {}
  hud.remove("mmap")
  hud.remove("mmapf")
  hud.remove("mmapg")
  hud.remove("mmapres")
  hud.remove("mmaprh")
  grid_shown = false
  grid_put_key = nil
  if move_grip then hud.set("mmapmove", { visible = false }) end
  last_sig = nil
  cur = nil
end

-- A radar colour (0xRRGGBB) as a HUD colour, at full alpha.
local function radar_colour(c)
  return { math.floor(c / 0x10000) % 0x100, math.floor(c / 0x100) % 0x100, c % 0x100, 255 }
end

local function draw()
  if standard_minimap() then
    if not noted then
      noted = true
      log.info("Minimap Plus: the standard Minimap mod is enabled, so this one stays away. "
        .. "Disable it in Settings > Mods to use Minimap Plus.")
    end
    return clear()
  end
  if not visible() then return clear() end
  -- Off-world: no map record, and game.player errors — either takes the panel down.
  local ok, m = pcall(game.map)
  if not ok or type(m) ~= "table" then return clear() end
  local pok, me = pcall(game.player)
  if not pok or type(me) ~= "table" or type(me.pos) ~= "table" then return clear() end

  local r = resolve()
  cur = { x = r.x, y = r.y, size = r.size, span = r.span }
  local x, y, w, u = r.x, r.y, r.w, r.u
  local map_shown = (m.kind == "map" or m.kind == "no_map_needed")
    and type(m.px_per_unit) == "number" and m.px_per_unit > 0

  -- The grid square, as the location panel words it, read twice a second (it changes at most
  -- once a grid square, and that is seconds of walking).
  if os.clock() - grid_at >= 0.5 then
    grid_at = os.clock()
    local okg, info = pcall(game.info)
    grid = (okg and type(info) == "table" and info.map_grid) or nil
  end
  local grid_on = settings.get("grid") ~= false and grid ~= nil

  -- The map, its frame and the grips: signature-gated — the map element stands at a fixed
  -- place while the player walks (the client re-centres it), so only a drag, a zoom, a size
  -- change or a zone's map standing up or down changes it.
  local alpha = clamp(settings.get("alpha") or 100, 20, 100) / 100
  -- The corner grip's handle: its pale triangle and faint square, or nothing at all. Hiding it
  -- takes the handle away, not the grip — the corner still resizes, invisibly.
  local grip_on = settings.get("grip") ~= false
  local sig = table.concat({ x, y, w, r.span, alpha, map_shown and "m" or "-",
    grip_on and "g" or "-" }, "|")
  if sig ~= last_sig then
    last_sig = sig
    if map_shown then
      hud.map("mmap", { x = x, y = y, w = w, h = w, span = r.span, alpha = alpha, me = true, layer = 0 })
      hud.rect("mmapf", { x = x - 2, y = y - 2, w = w + 4, h = w + 4, line = 2,
        colour = { 8, 10, 14, 220 }, layer = 1 })
      -- The move grip covers the map: a press anywhere on it drags, a right-click opens the
      -- menu, and resting on it names the controls. Invisible (alpha 1 of 255, the recastbar
      -- grip's trick) but it takes the pointer.
      hud.rect("mmapmove", { x = x, y = y, w = w, h = w, colour = { 0, 0, 0, 1 }, layer = 2,
        tip = "Drag to move; the wheel zooms; drag the corner to resize; right-click for a menu" })
      move_grip = true
      -- The resize grip: its corner, dragged to size the map (kept square, as the built-in's).
      -- The faint square is the grab; the pale triangle over it is the handle, so the corner
      -- reads as resizable at a glance. The grab reaches 6 px past the map's corner, over the
      -- frame, so aiming at the frame's corner resizes instead of hitting nothing. The grip
      -- setting hides the handle (both at alpha 0); the grab stays, so the corner still resizes.
      local gs = GRIP * u
      hud.rect("mmapres", { x = x + w - gs - 6, y = y + w - gs - 6, w = gs + 12, h = gs + 12,
        colour = grip_on and { 0, 0, 0, 80 } or { 0, 0, 0, 0 }, layer = 3 })
      hud.tri("mmaprh", { x = x + w - gs, y = y + w - gs,
        x1 = gs, y1 = 0, x2 = gs, y2 = gs, x3 = 0, y3 = gs,
        colour = grip_on and { 240, 235, 220, 200 } or { 240, 235, 220, 0 }, layer = 4 })
    else
      hud.remove("mmap")
      hud.remove("mmapf")
      hud.remove("mmapres")
      hud.remove("mmaprh")
      if move_grip then hud.set("mmapmove", { visible = false }) end
    end
  end

  -- The grid square, over the map's corner (where the map would stand when it does not).
  if grid_on then
    local gkey = grid .. "|" .. x .. "|" .. y .. "|" .. w
    if gkey ~= grid_put_key then
      grid_put_key = gkey
      hud.text("mmapg", { x = x + w - 4 * u, y = y + 2 * u, text = grid, size = 0.9, align = "right",
        colour = { 240, 235, 220 }, outline = { 0, 0, 0, 220 }, layer = 1,
        tip = { title = "Grid square", text = "The zone's grid square, as the location panel words it." } })
    end
    grid_shown = true
  elseif grid_shown then
    hud.remove("mmapg")
    grid_shown = false
    grid_put_key = nil
  end

  -- The dots: what stands within the map's reach, in the radar's colours, the target larger on
  -- a red ring. Nearest first, at most MAX_DOTS; culled to the map's rect; each re-put only
  -- when its quantised place or its kind changed.
  if map_shown and settings.get("dots") ~= false then
    local s = m.px_per_unit
    local z = w / r.span
    local cx, cy = x + w / 2, y + w / 2
    -- The foes-only setting asks the client for monsters alone (kinds), so the list arrives
    -- already filtered: you and the enemies, no NPCs and no other players.
    local eopts = { distance = reach(r.span, s) }
    if settings.get("foes") then eopts.kinds = { "mob" } end
    local okd, list = pcall(game.entities, eopts)
    if okd and type(list) == "table" then
      table.sort(list, function(a, b)
        return (a.distance or math.huge) < (b.distance or math.huge)
      end)
      local seen = {}
      local n = 0
      for _, e in ipairs(list) do
        if n >= MAX_DOTS then break end
        if e.radar and e.pos and e.id ~= me.id then
          local dx, dy = dot_at(e.pos.x, e.pos.z, me.pos.x, me.pos.z, s, z, cx, cy)
          -- Outside the map's rect (a margin for the dot's own size): not drawn.
          if math.abs(dx - cx) <= w / 2 + 8 and math.abs(dy - cy) <= w / 2 + 8 then
            n = n + 1
            local eid = e.id
            seen[eid] = true
            local target = me.target == eid
            local d = (target and DOT_TARGET or DOT) * u
            local b = (target and DOT_TARGET + 2 or DOT + 2) * u
            local qx, qy = quantise(dx), quantise(dy)
            local last = dot_last[eid]
            if not last or last.x ~= qx or last.y ~= qy or last.target ~= target then
              dot_last[eid] = { x = qx, y = qy, target = target }
              -- The backing: a dark ring round every dot, red under the target (draw_mini's).
              local backing = target and { 217, 26, 26, 255 } or { 0, 0, 0, 217 }
              hud.rect("mmapb" .. eid, { x = qx - b / 2, y = qy - b / 2, w = b, h = b,
                colour = backing, layer = 1 })
              hud.rect("mmapd" .. eid, { x = qx - d / 2, y = qy - d / 2, w = d, h = d,
                colour = radar_colour(e.radar), layer = 1,
                tip = { title = e.name or ("Entity " .. eid) } })
            end
          end
        end
      end
      for eid in pairs(dot_ids) do
        if not seen[eid] then
          hud.remove("mmapd" .. eid)
          hud.remove("mmapb" .. eid)
          dot_ids[eid] = nil
          dot_last[eid] = nil
        end
      end
      for eid in pairs(seen) do dot_ids[eid] = true end
    end
  elseif next(dot_ids) ~= nil then
    for eid in pairs(dot_ids) do
      hud.remove("mmapd" .. eid)
      hud.remove("mmapb" .. eid)
    end
    dot_ids = {}
    dot_last = {}
  end
  drawn = true
end
M.draw = draw

local MENU = { "Zoom in", "Zoom out", "Size: Small", "Size: Medium", "Size: Large", "Reset layout" }
-- The size each menu row 3..5 stands for.
local MENU_SIZES = { "small", "medium", "large" }

-- The menu's actions, by its row (1-based). Zooming in shows less ground: the span (map pixels
-- across) goes down, as the bundled Minimap's wheel and Map Overlay's do.
local function menu_pick(i)
  if i == 1 or i == 2 then
    local r = resolve()
    local span = i == 1 and r.span / 1.25 or r.span * 1.25
    write_layout({ span = span })
  elseif i >= 3 and i <= 5 then
    write_layout({ size = SIZES[MENU_SIZES[i - 2]] })
  elseif i == 6 then
    storage.account.minimap_plus = nil
    storage.save()
  else
    return
  end
  last_sig = nil
  local ok = pcall(draw)
  if not ok then clear() end
end

-- The move grip: drag to move the map, right-click for the menu. While a drag is on the map
-- follows the pointer on the frame event (draw runs every frame), not on the timer.
hud.on("mmapmove", function(_, e)
  if e.kind == "click" and e.button == "right" then
    pcall(ui.menu, MENU, menu_pick)
  elseif e.kind == "drag_start" then
    if e.button == "right" then return end
    local l = storage.account.minimap_plus or {}
    -- A press on the map's corner resizes even when it reaches the move grip: the
    -- corner's GRIP + 6 px square is the resize zone, so a corner drag can never
    -- turn into a move, whichever grip the press landed on.
    local b = hud.bounds and hud.bounds("mmap")
    if b and e.x >= b.x + b.w - (GRIP + 6) and e.y >= b.y + b.h - (GRIP + 6) then
      drag = { kind = "size", size = (cur and cur.size) or l.size or DEFAULT_SIZE }
      return
    end
    drag = { kind = "move", x = cur and cur.x or l.x or 0, y = cur and cur.y or l.y or 0,
      size = (cur and cur.size) or l.size or DEFAULT_SIZE, span = (cur and cur.span) or l.span or DEFAULT_SPAN }
  elseif (e.kind == "drag" or e.kind == "drag_end") and drag then
    if drag.kind == "move" then
      write_layout({ x = drag.x + e.dx, y = drag.y + e.dy })
    else
      write_layout({ size = drag.size + (e.dx + e.dy) / 2 })
    end
    last_sig = nil
    if e.kind == "drag_end" then drag = nil end
  end
end)

-- The resize grip: its corner dragged sizes the map, square, as the built-in's grip does.
hud.on("mmapres", function(_, e)
  if e.kind == "drag_start" and e.button ~= "right" then
    drag = { kind = "size", size = (cur and cur.size) or DEFAULT_SIZE }
  elseif (e.kind == "drag" or e.kind == "drag_end") and drag and drag.kind == "size" then
    write_layout({ size = drag.size + (e.dx + e.dy) / 2 })
    last_sig = nil
    if e.kind == "drag_end" then drag = nil end
  end
end)

-- The wheel over the map zooms it, as the bundled Minimap's and Map Overlay's do: up zooms in
-- (fewer map pixels across), a notch a quarter more or less. A HUD element gets no wheel event
-- of its own, so the mod's mouse filter takes it — which needs input.capture; everywhere else
-- on the screen the wheel is left to the game and the panels. The map stands centred on the
-- player, so the zoom needs no re-centring: the span is all there is to it.
input.on_mouse(function(e)
  if e.kind ~= "wheel" or not drawn then return end
  local b = hud.bounds and hud.bounds("mmap")
  if not b or e.x < b.x or e.y < b.y or e.x >= b.x + b.w or e.y >= b.y + b.h then return end
  local r = resolve()
  write_layout({ span = clamp(r.span / 1.25 ^ e.delta, SPAN_MIN, SPAN_MAX) })
  last_sig = nil
  local ok = pcall(draw)
  if not ok then clear() end
  return true
end)

local function usage()
  chat.add("Minimap Plus: (no args) toggle | reset | zoom <in|out|reset|N> | size <small|medium|large|N>."
    .. " The wheel over the map zooms it; drag it to move, its corner to resize; right-click for a menu.")
end

local function cmd(...)
  -- The client hands each typed word over as its own argument (the dispatch in
  -- lua/mod.rs calls the handler with the words after the name, variadic), so
  -- join them back into the one string the parser below wants.
  local arg = table.concat({ ... }, " "):gsub("^%s+", ""):gsub("%s+$", "")
  local word, rest = arg:match("^(%S+)%s*(.*)$")
  if word == nil then word, rest = "", "" end
  rest = rest or ""
  local function redraw()
    last_sig = nil
    local ok = pcall(draw)
    if not ok then clear() end
  end
  if word == "" then
    override = not visible()
    chat.add("Minimap Plus: " .. (visible() and "on" or "off") .. ".")
    return redraw()
  elseif word == "reset" then
    storage.account.minimap_plus = nil
    storage.save()
    chat.add("Minimap Plus: place, size and zoom reset.")
    return redraw()
  elseif word == "zoom" then
    local r = resolve()
    if rest == "" then
      return chat.add(("Minimap Plus: zoom %d map pixels across."):format(math.floor(r.span + 0.5)))
    elseif rest == "in" then
      write_layout({ span = r.span / 1.25 })
    elseif rest == "out" then
      write_layout({ span = r.span * 1.25 })
    elseif rest == "reset" then
      write_layout({ span = DEFAULT_SPAN })
    else
      local n = tonumber(rest)
      if not n then return usage() end
      write_layout({ span = n })
    end
    return redraw()
  elseif word == "size" then
    local r = resolve()
    if rest == "" then
      return chat.add(("Minimap Plus: size %d."):format(math.floor(r.size + 0.5)))
    elseif SIZES[rest] then
      write_layout({ size = SIZES[rest] })
    else
      local n = tonumber(rest)
      if not n then return usage() end
      write_layout({ size = n })
    end
    return redraw()
  end
  usage()
end

commands.register("minimap-plus", cmd)
commands.register("mmap", cmd)

-- The map follows the player every frame (draw is signature-gated: a standing player costs
-- nothing); the timer is the safety net for a frame event a state skips, guarded like the rest.
events.on("frame", function()
  local ok = pcall(draw)
  if not ok then clear() end
end)

events.on("zone_change", function()
  -- The zone's map stands up or down, and the grid words itself anew.
  grid_at = -math.huge
  last_sig = nil
end)

events.on("settings_changed", function(key, value)
  -- Changing the on setting in Extras is the source of truth again: the session toggle
  -- yields to it. Any setting change re-signatures the map.
  if key == "on" then override = nil end
  last_sig = nil
end)

events.on("logout", clear)

timer.every(1.0, function()
  local ok = pcall(draw)
  if not ok then clear() end
end)

MINIMAP_PLUS = M
return M