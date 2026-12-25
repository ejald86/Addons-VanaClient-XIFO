-- Mob Panel: a panel about the monster you target. Its monster database ships with the mod — one file per zone
-- (data/<zone>.lua, from the MobDB add-on's data, see CREDITS.md), loaded by the client's require the moment a
-- zone is first targeted and kept from then on: no build step, no server folder, nothing outside the mod.
--
-- The panel is HUD elements (the target-bar/targetwatch pattern — a mod window's place cannot be moved from the
-- mod in the modern UI), so what it is built around is the player's choice: which sections it shows, its width and
-- its text size are settings on the Mods page, it is dragged anywhere and keeps its place, and with the fade
-- setting it fades away after a set number of seconds and comes back on the next monster target.
--
-- The elements are replaced by id, never cleared away: hud.remove takes an element's handler with it, so the grip's
-- drag handler is stood once at load (hidden) and the grip is only ever shown and hidden from there. The rows come
-- and go with the target; the surplus is removed by its whole name (row ids with one varying part). Every row is
-- word-wrapped here: HUD text neither wraps nor clips, and the classic UI draws past the panel.

local M = {}

-- The elements the data speaks of, as the panel names them.
local ELEMENT_NAME = { fire = "Fire", ice = "Ice", wind = "Wind", earth = "Earth", lightning = "Lightning", water = "Water", light = "Light", dark = "Dark" }
local ELEMENT_ORDER = { "fire", "ice", "wind", "earth", "lightning", "water", "light", "dark" }
local PHYSICAL_NAME = { slashing = "Slash", piercing = "Pierce", h2h = "H2H", impact = "Impact" }
local PHYSICAL_ORDER = { "slashing", "piercing", "h2h", "impact" }
-- The data's own key for each physical damage kind.
local PHYSICAL_KEY = { slashing = "Slashing", piercing = "Piercing", h2h = "H2H", impact = "Impact" }

-- The jobs a monster fights as (the data's Job id; 0 is none, and the MON placeholder is no job at all).
local JOB_NAME = {
  [1] = "WAR", [2] = "MNK", [3] = "WHM", [4] = "BLM", [5] = "RDM", [6] = "THF", [7] = "PLD", [8] = "DRK",
  [9] = "BST", [10] = "BRD", [11] = "RNG", [12] = "SAM", [13] = "NIN", [14] = "DRG", [15] = "SMN",
  [16] = "BLU", [17] = "COR", [18] = "PUP", [19] = "DNC", [20] = "SCH", [21] = "GEO", [22] = "RUN",
}

-- The status effects the data's Immunities bitmask covers, in the flag's own order.
local IMMUNITY = {
  { 0x01, "Sleep" }, { 0x02, "Gravity" }, { 0x04, "Bind" }, { 0x08, "Stun" }, { 0x10, "Silence" },
  { 0x20, "Paralyze" }, { 0x40, "Blind" }, { 0x80, "Slow" }, { 0x100, "Poison" }, { 0x200, "Elegy" },
  { 0x400, "Requiem" }, { 0x800, "Sleep (light)" }, { 0x1000, "Sleep (dark)" }, { 0x2000, "Petrify" },
}

-- The data's detection flags, and the words for them when they are listed together.
local DETECT = { { "Sight", "sight" }, { "Sound", "sound" }, { "Blood", "blood" }, { "Magic", "magic" }, { "JA", "job abilities" }, { "Scent", "scent" } }

-- The row tones and the panel's colours (the text's outline keeps it readable over the world).
local TONE = {
  name = { 240, 235, 220 }, gold = { 245, 205, 110 }, good = { 150, 220, 150 }, bad = { 235, 130, 110 },
  muted = { 165, 175, 195 },
}
local OUTLINE = { 0, 0, 0, 220 }
-- Background colours: the same set Simple Party List offers — the dark the panel started with, a dark steel
-- grey, a dark blue, and the client's own panel surface (theme.json). The Background Colour setting picks one,
-- and the Background Opacity setting sets how solid it is (draw() computes the alpha from it).
local BG_COLORS = {
  ["Dark"] = { 10, 12, 18 },
  ["Steel Grey"] = { 60, 66, 76 },
  ["Dark Blue"] = { 20, 36, 70 },
  ["Client Surface"] = { 20, 33, 44 },
}
local BG = { 10, 12, 18, 204 }   -- the load-time stand-up (Dark at the default 80%); draw() sets the real one

-- The layout's units (UI units, scaled by hud.screen().ui_scale): the padding, the character width the wrapping
-- estimates with (a hair generous, so text wraps a line early rather than over the panel's edge), the row pitch and
-- the gap a heading stands under.
local PAD, CHAR_W, PITCH, HEAD_GAP, RIGHT_GAP = 8, 8.0, 17, 5, 10
local FADE_DUR = 0.5   -- the fade's own length, once it starts (seconds)
local WINW = "panel"   -- the HUD window every element belongs to, so the fade takes them all together

local zones = {}   -- zone id -> its data, or false when the mod has no file for it

-- The zone's data: the bundled data/<zone>.lua, loaded by the client's require (a zone's file is read once, then
-- kept), and the miss kept (false) so a zone without a file is not looked for again and again.
local function zone_data(zone)
  if zones[zone] ~= nil then return zones[zone] or nil end
  local ok, data = pcall(require, "data." .. zone)
  if not ok or type(data) ~= "table" then data = nil end
  zones[zone] = data or false
  return data
end
M.zone_data = zone_data

-- The zone a monster id belongs to (its id is 0x1000000 + zone * 4096 + index).
local function zone_of(id) return (id // 4096) & 0xFFF end

-- The monster's entry: by its spawn index in the zone's Indices — exact, the way the game's own ids read — and by
-- its name otherwise (exact, then any case: the data's names are the game's own, but a name that differs only in
-- case still finds it).
function M.find(entity)
  local data = zone_data(zone_of(entity.id))
  if not data then return nil, "nodata" end
  local e = data.Indices and data.Indices[entity.id & 0xFFF]
  if not e and data.Names then
    e = data.Names[entity.name or ""]
    if not e then
      local idx = data._by_name   -- built once per zone file, kept in it
      if not idx then
        idx = {}
        for name, entry in pairs(data.Names) do idx[name:lower()] = entry end
        data._by_name = idx
      end
      e = idx[(entity.name or ""):lower()]
    end
  end
  if not e then return nil, "unknown" end
  return e
end

-- A change's percentage as the panel shows it: +25%, -75%, +12.5%
local function percent(pct)
  return (pct > 0 and "+" or "") .. (pct == math.floor(pct) and string.format("%d", pct) or string.format("%.1f", pct)) .. "%"
end

local function join(list, sep) return table.concat(list, sep or ", ") end

-- The item and spell names come from the client's own records (the game knows every item and spell); an id it has
-- no record for is shown as its number rather than swallowed.
local function item_name(id)
  if res and res.item then
    local ok, rec = pcall(res.item, id)
    if ok and type(rec) == "table" and rec.name then return rec.name end
  end
  return "item #" .. id
end

local function spell_name(id)
  if res and res.spell then
    local ok, rec = pcall(res.spell, id)
    if ok and type(rec) == "table" and rec.name then return rec.name end
  end
  return "spell #" .. id
end

-- Which sections the panel shows (the Mods page's switches; off is off, everything else is on).
local function opts()
  return {
    kind = settings.get("show_kind") ~= false,
    behaviour = settings.get("show_behaviour") ~= false,
    damage = settings.get("show_damage") ~= false,
    status = settings.get("show_status") ~= false,
    drops = settings.get("show_drops") ~= false,
    spells = settings.get("show_spells") ~= false,
  }
end

-- The panel's rows for one monster entry: { text, tone, right, heading, gap } each, the sections the player keeps on.
function M.rows(entity, e)
  local o = opts()
  local out = {}
  local lo, hi = e.MinLevel or 0, e.MaxLevel or 0
  local level = (lo == hi or not hi) and ("Lv " .. tostring(lo)) or ("Lv " .. lo .. "-" .. hi)
  out[#out + 1] = { text = entity.name, tone = "name", right = { text = level, tone = "gold" } }

  if o.kind then
    if e.Notorious then out[#out + 1] = { text = "Notorious monster", tone = "muted" } end
    local job = JOB_NAME[e.Job or 0]
    if job then out[#out + 1] = { text = "Job: " .. job, tone = "muted", gap = 4 } end
  end

  if o.behaviour then
    out[#out + 1] = { heading = true, text = "Behaviour", tone = "gold" }
    local sees = {}
    for _, d in ipairs(DETECT) do
      if e[d[1]] then sees[#sees + 1] = d[2] end
    end
    local suffix = #sees > 0 and (" (detects by " .. join(sees) .. ")") or ""
    out[#out + 1] = { text = (e.Aggro and "Aggressive" or "Passive") .. suffix, tone = e.Aggro and "bad" or "good" }
    out[#out + 1] = { text = e.Link and "Links with others of its kind" or "Does not link", tone = e.Link and "bad" or "good" }
    if e.TrueSight then out[#out + 1] = { text = "True sight: sees through Sneak and Invisible", tone = "bad" } end
    if (e.Respawn or 0) > 0 then out[#out + 1] = { text = "Respawns in " .. e.Respawn .. "s", tone = "muted" } end
  end

  -- The data's own damage multipliers: above 1 the monster takes more of that damage (a weakness), below 1 less
  -- (a resistance); the elements are listed by how much, the physical kinds as the change's percentage.
  if o.damage then
    local weak, resist = {}, {}
    for _, el in ipairs(ELEMENT_ORDER) do
      local m = e.Modifiers and e.Modifiers[ELEMENT_NAME[el]]
      if m and m > 1 then weak[#weak + 1] = { el, m }
      elseif m and m < 1 then resist[#resist + 1] = { el, m } end
    end
    table.sort(weak, function(a, b) return a[2] > b[2] end)
    table.sort(resist, function(a, b) return a[2] < b[2] end)
    local phys = {}
    for _, p in ipairs(PHYSICAL_ORDER) do
      local m = e.Modifiers and e.Modifiers[PHYSICAL_KEY[p]]
      if m and m ~= 1 then phys[#phys + 1] = { p, m } end
    end
    if #weak > 0 or #resist > 0 or #phys > 0 then
      out[#out + 1] = { heading = true, text = "Damage", tone = "gold" }
      if #weak > 0 then
        local names = {}
        for _, w in ipairs(weak) do names[#names + 1] = ELEMENT_NAME[w[1]] end
        out[#out + 1] = { text = "Weak to: " .. join(names), tone = "good" }
      end
      if #resist > 0 then
        local names = {}
        for _, r in ipairs(resist) do names[#names + 1] = ELEMENT_NAME[r[1]] end
        out[#out + 1] = { text = "Resists: " .. join(names), tone = "bad" }
      end
      for _, p in ipairs(phys) do
        out[#out + 1] = { text = PHYSICAL_NAME[p[1]] .. " damage taken " .. percent((p[2] - 1) * 100),
          tone = p[2] > 1 and "good" or "bad" }
      end
    end
  end

  -- The status effects the monster cannot be hit by at all (the data's immunity bitmask).
  if o.status then
    local immunities = e.Immunities or 0
    if immunities > 0 then
      local imm = {}
      for _, f in ipairs(IMMUNITY) do
        if immunities & f[1] > 0 then imm[#imm + 1] = f[2] end
      end
      if #imm > 0 then
        out[#out + 1] = { heading = true, text = "Status effects", tone = "gold" }
        out[#out + 1] = { text = "Immune to: " .. join(imm), tone = "bad" }
      end
    end
  end

  if o.drops and e.Drops and #e.Drops > 0 then
    out[#out + 1] = { heading = true, text = "Drops", tone = "gold" }
    for _, item in ipairs(e.Drops) do
      out[#out + 1] = { text = item_name(item), tone = "muted" }
    end
  end

  if o.spells and e.Spells and #e.Spells > 0 then
    local names = {}
    for _, spell in ipairs(e.Spells) do names[#names + 1] = spell_name(spell) end
    out[#out + 1] = { heading = true, text = "Spells", tone = "gold" }
    out[#out + 1] = { text = join(names), tone = "muted" }
  end
  return out
end

-- Word-wrap on boundaries, hard-cutting a word longer than the width: HUD text neither wraps nor clips, and the
-- classic UI draws past the panel, so the wrapping is the mod's. `chars` is the room in characters at the text
-- size in use.
function M.wrap(text, chars)
  if chars < 4 then chars = 4 end
  if #text <= chars then return { text } end
  local out, line = {}, ""
  for w in text:gmatch("%S+") do
    local word = w   -- Lua 5.5 makes generic-for variables const: a fresh local inside the loop
    while #word > chars do   -- a word longer than the line is cut whole-width
      if line ~= "" then out[#out + 1] = line; line = "" end
      out[#out + 1] = word:sub(1, chars)
      word = word:sub(chars + 1)
    end
    if line == "" then
      line = word
    elseif #line + 1 + #word <= chars then
      line = line .. " " .. word
    else
      out[#out + 1] = line
      line = word
    end
  end
  if line ~= "" then out[#out + 1] = line end
  return out
end

local function say_missing(entity, why)
  local line
  if why == "nodata" then
    line = "No monster data for this zone: Mob Panel's database has no file for it."
  else
    line = "Nothing known about this one (it is not in Mob Panel's database)."
  end
  return { { text = entity.name, tone = "name" }, { text = line, tone = "muted" } }
end

-- The panel's state: what stands, what it shows, and the fade's timers (a generation counts the fades, so a
-- stale timer from a superseded fade does nothing when it fires).
local standing = false
local shown_ent = nil   -- the entity the rows are about
local shown_id = nil
local rows = nil
local drawn_rows = 0    -- how many row elements stand (the surplus is removed by name)
local last_sig = nil
local drag_from = nil
local fade_timer, fade_step, fade_after, fade_gen = nil, nil, nil, 0

local function fade_secs() return tonumber(settings.get("fade")) or 0 end

local function stop_fade()
  fade_gen = fade_gen + 1
  if fade_timer then timer.cancel(fade_timer); fade_timer = nil end
  if fade_step then timer.cancel(fade_step); fade_step = nil end
  if fade_after then timer.cancel(fade_after); fade_after = nil end
end

-- The panel comes down: the rows go, the background and the grip hide (the grip keeps its handler — hidden,
-- not removed), and any fade standing by is cancelled.
local function take_down()
  stop_fade()
  drag_from = nil
  hud.set("bg", { visible = false })
  hud.set("grip", { visible = false })
  for i = 1, drawn_rows do
    hud.remove("r" .. i)
    hud.remove("q" .. i)
  end
  drawn_rows = 0
  shown_ent, shown_id, rows = nil, nil, nil
  last_sig = nil
  hud.opacity(WINW, nil)
end

-- Lay the rows out and stand the panel: the background sized to the content, one text element per wrapped row
-- (and one right-aligned beside it where the row has a right part), the surplus rows removed by their whole names.
local function draw()
  if not standing then return take_down() end
  local scr = hud.screen()
  local u = scr.ui_scale
  local p = storage.account.place or {}
  local dx, dy = p.x or 0, p.y or 0
  local width = tonumber(settings.get("width")) or 300
  local size = tonumber(settings.get("text_size")) or 1.0
  local bgpct = math.max(0, math.min(100, tonumber(settings.get("background")) or 80))
  local bgcol = settings.get("background_color")
  local bgc = BG_COLORS[bgcol] or BG_COLORS.Dark
  local w = width * u
  local pitch = PITCH * size * u
  local x = math.floor(scr.width - w - 24 * u + dx)
  local y = math.floor(scr.height * 0.12 + dy)

  -- What stands must say what changed: the target, the rows, the settings, the place and the screen's own scale.
  local sig = { tostring(shown_id), width, size, dx, dy, scr.width, scr.height, u, bgpct, bgcol }
  for _, r in ipairs(rows or {}) do
    sig[#sig + 1] = r.text or ""
    sig[#sig + 1] = r.right and r.right.text or ""
  end
  sig = table.concat(sig, "|")
  if sig == last_sig then return end
  last_sig = sig

  local pad = PAD * u
  local ry = y + pad
  local laid = {}
  for _, r in ipairs(rows or {}) do
    if r.heading and #laid > 0 then ry = ry + HEAD_GAP * u end
    local right_w = 0
    local right_text = r.right and r.right.text or nil
    if right_text then
      right_w = math.min(#right_text * CHAR_W * size * u + RIGHT_GAP * u, w * 0.5)
    end
    local chars = math.max(6, math.floor((w - 2 * pad - right_w) / (CHAR_W * size * u)))
    for _, part in ipairs(M.wrap(r.text or "", chars)) do
      local prev = laid[#laid]
      -- The right part stands beside the row's first fragment only; every fragment keeps its own y.
      laid[#laid + 1] = { text = part, tone = r.tone, right = right_text,
        right_tone = r.right and r.right.tone, first = (not prev) or prev.row ~= r, row = r, y = ry }
      ry = ry + pitch
    end
    if r.gap then ry = ry + r.gap * u end
  end
  local h = ry - y + pad

  hud.set("bg", { x = x, y = y, w = w, h = h, visible = true,
    colour = { bgc[1], bgc[2], bgc[3], math.floor(255 * bgpct / 100 + 0.5) } })
  hud.set("grip", { x = x, y = y, w = w, h = h, visible = true })

  local n = 0
  for i, l in ipairs(laid) do
    hud.text("r" .. i, { x = x + pad, y = l.y, text = l.text, size = size,
      colour = TONE[l.tone] or TONE.name, outline = OUTLINE, window = WINW })
    n = i
  end
  -- The right parts stand beside the first fragment of their row; the rest come down.
  for i = 1, n do
    local l = laid[i]
    if l.right and l.first then
      hud.text("q" .. i, { x = x + w - pad, y = l.y, text = l.right, size = size, align = "right",
        colour = TONE[l.right_tone] or TONE.muted, outline = OUTLINE, window = WINW })
    else
      hud.remove("q" .. i)
    end
  end
  for i = n + 1, drawn_rows do
    hud.remove("r" .. i)
    hud.remove("q" .. i)
  end
  drawn_rows = n
end

-- The guarded draw: every path that stands the panel runs it through here, so an error takes the panel down
-- rather than counting toward the mod's suspension (20 errors in 60 s suspend a mod).
local function redraw()
  local ok = pcall(draw)
  if not ok then pcall(take_down) end
end

-- The fade: full for `secs`, then the panel's opacity walks to nothing over FADE_DUR, then it comes down.
-- Targeting a monster again shows it anew (a new generation supersedes this one).
local function start_fade(secs)
  stop_fade()
  hud.opacity(WINW, 1.0)
  local gen = fade_gen
  fade_timer = timer.after(secs, function()
    if gen ~= fade_gen then return end
    fade_timer = nil
    local t0 = clock()
    fade_step = timer.every(0.05, function()
      if gen ~= fade_gen then return end
      local ok = pcall(function()
        local left = 1 - (clock() - t0) / FADE_DUR
        hud.opacity(WINW, left > 0 and left or 0)
      end)
      if not ok then stop_fade() end
    end)
    local step = fade_step
    fade_after = timer.after(FADE_DUR + 0.1, function()
      if gen ~= fade_gen then return end
      fade_step, fade_after = nil, nil
      if step then timer.cancel(step) end   -- cancelled from another timer, never from its own
      hud.opacity(WINW, nil)
      standing = false
      redraw()
    end)
  end)
end

-- (re)build the shown rows from the kept entity (the section switches are read here, so a settings change
-- rebuilds them).
local function rebuild()
  if not shown_ent then return end
  local e, why = M.find(shown_ent)
  rows = e and M.rows(shown_ent, e) or say_missing(shown_ent, why)
end

local function show(entity)
  shown_ent = entity
  shown_id = entity.id
  rebuild()
  standing = true
  if fade_secs() > 0 then
    start_fade(fade_secs())
  else
    stop_fade()
    hud.opacity(WINW, nil)
  end
  last_sig = nil
  redraw()
end

-- Follow the target (the `auto` setting's path): a monster stands the panel, anything else takes it down.
local function refresh()
  local ok, e = pcall(game.target)
  if not ok then return end
  if e and e.kind == "mob" and not e.me then
    show(e)
  elseif standing then
    standing = false
    redraw()
  end
end

events.on("target_change", function()
  if settings.get("auto") then refresh() end
end)

events.on("zone_change", function()
  standing = false
  redraw()
end)

events.on("settings_changed", function()
  rebuild()
  last_sig = nil
  redraw()
end)

-- The grip stands from load (hidden) and is only ever shown and hidden: a remove would take its handler with
-- it and the panel could never be moved again. A press anywhere on it drags; the drag's dx/dy is the whole
-- distance from the press, so the place is the grab's place plus the delta.
hud.rect("bg", { x = 0, y = 0, w = 1, h = 1, colour = BG, round = 6, visible = false, window = WINW })
hud.rect("grip", { x = 0, y = 0, w = 1, h = 1, colour = { 0, 0, 0, 1 }, visible = false, window = WINW })
hud.on("grip", function(_, e)
  if e.kind == "drag_start" then
    local p = storage.account.place or {}
    drag_from = { p.x or 0, p.y or 0 }
  elseif (e.kind == "drag" or e.kind == "drag_end") and drag_from then
    storage.account.place = { x = drag_from[1] + e.dx, y = drag_from[2] + e.dy }
    last_sig = nil
    redraw()
    if e.kind == "drag_end" then
      drag_from = nil
      storage.save()
    end
  end
end)

-- While a drag is on, the panel follows the pointer every frame: the 0.25 s timer alone leaves it jumping
-- behind the hand (the bundled target-bar's frame pattern).
events.on("frame", function()
  if drag_from then redraw() end
end)

local function toggle(arg)
  if arg == "reset" then
    storage.account.place = nil
    storage.save()
    chat.add("Mob Panel: the panel is back at its default place.")
    last_sig = nil
    if standing then redraw() end
    return
  end
  if standing then
    standing = false
    redraw()
    return
  end
  local ok, e = pcall(game.target)
  if ok and e and e.kind == "mob" and not e.me then
    show(e)
  else
    chat.add("Mob Panel: target a monster first.")
  end
end

commands.register("mobpanel", toggle)
commands.register("mp", toggle)

-- Every so often, guarded: the panel re-reads the screen's scale and the settings' switches, so a change
-- shows within a tick even without an event (the signature gate keeps the idle cheap).
timer.every(0.25, redraw)

MOBPANEL = M
return M