-- Recast Bars: every spell and ability recast running on us as a bar, the soonest ready on top and the
-- rest beneath it — icon, name and m:ss, as the recast gauge add-ons had it.
--
-- The countdowns are the client's own (game.recasts(): the recast table it keeps when we cast or use,
-- with the whole length the server gave when it started, gear and merits in); a row per running recast,
-- soonest first. The name resolution (recast timer -> ability, the sub-list rows naming the timer over
-- their moves) and the charge-ability reckoning (Quick Draw, Stratagems and Ready show the time to the
-- next charge and the charges ready) are the bundled Timers mod's (its rows.lua's charge_rule and
-- charges); the client's /recast has the same rule (client/timers.rs). Monster skills are not here: the
-- client tracks our own recasts only.
--
-- The panel's elements are replaced by id, never cleared and redrawn: hud.clear() takes every handler
-- with the elements, so a clear-per-clock-change would kill the grip's drag handler at the first second
-- (the targetwatch pattern). The grip is hidden with the panel instead of removed, for the same reason.
-- While a drag is on the panel follows the pointer on the frame event, not on the 0.25 s timer.

local MAX_ROWS = 12
-- A row's height, the name's offset from the bar's left, and the gap between rows (UI units).
local ROW_H, NAME_DX, GAP = 20, 20, 3
-- The fill's colour: a plain rect, not hud.bar — the bar element draws a black track and frame of its
-- own round the fill (the client's doing, not mine to switch off), and the rows read as outlined.
local FILL = { 92, 148, 198, 255 }

local override = nil   -- //recastbar's session toggle; nil follows the setting
local drag_from = nil
local last_sig = nil
local drawn = false    -- the panel's elements stand (the grip is hidden with them)
local shown_n = 0      -- rows drawn last time, for the surplus removal

local RB = {}

local function visible()
  if override ~= nil then return override end
  return settings.get("on") ~= false
end

-- Takes the panel down. The grip is hidden, not removed: hud.remove takes an element's handler with it.
local function clear()
  if not drawn then return end
  drawn = false
  hud.set("grip", { visible = false })
  for i = 1, MAX_ROWS do
    hud.remove("b" .. i)
    hud.remove("g" .. i)
    hud.remove("i" .. i)
    hud.remove("n" .. i)
    hud.remove("t" .. i)
  end
  hud.remove("more")
  last_sig = nil
  shown_n = 0
end

-- m:ss, or h:mm:ss past an hour (the Timers dock's clock), rounded up to the second.
local function fmt(secs)
  local s = math.max(0, math.ceil(secs))
  if s >= 3600 then return ("%d:%02d:%02d"):format(s // 3600, s % 3600 // 60, s % 60) end
  return ("%d:%02d"):format(s // 60, s % 60)
end
RB.fmt = fmt

-- The Timers dock's thresholds (timer.lua): green from 30 s, yellow from 20, orange from 10, else red.
local GREEN, YELLOW, ORANGE, RED = { 110, 220, 110 }, { 235, 220, 90 }, { 245, 160, 70 }, { 245, 85, 85 }
local NAME, OUTLINE = { 240, 235, 220 }, { 0, 0, 0, 220 }

local function clock_colour(left)
  if left >= 30 then return GREEN end
  if left >= 20 then return YELLOW end
  if left >= 10 then return ORANGE end
  return RED
end

-- Long names clip to the bar's room; the tip carries the whole.
local function clip(s, n)
  if #s > n then return s:sub(1, n - 2) .. ".." end
  return s
end
RB.clip = clip

-- Ability records by recast id, in id order (job abilities and pet commands); the bundled Timers'
-- rows.lua does the same.
local by_timer
local function abilities_on(timer)
  if not by_timer then
    by_timer = {}
    local any = false
    for id = 0x200, 0x7ff do
      local a = res.ability(id)
      if a then
        any = true
        by_timer[a.recast_id] = by_timer[a.recast_id] or {}
        by_timer[a.recast_id][#by_timer[a.recast_id] + 1] = a
      end
    end
    if not any then
      by_timer = nil
      return {}
    end
  end
  return by_timer[timer] or {}
end

-- The ability on a recast timer: the one we know (pet commands always); a sub-list's row (Ready, Quick
-- Draw, Stratagems) names the timer over its moves. The bundled Timers' rule.
local function ability_for_timer(timer, known)
  local found
  for _, a in ipairs(abilities_on(timer)) do
    if a.id >= 0x400 or known[a.id] then
      if a.sub ~= 0 then return a end
      found = found or a
    end
  end
  return found
end

-- The charge abilities by their moves' kind (9 Quick Draw, 0xf Stratagems, 0x12 Ready): the charges at
-- our job's level and the full recast in seconds; none when the job does not give them (retail's rule).
-- The bundled Timers' rule; the client's /recast has the same one (client/timers.rs).
function RB.charge_rule(kind, mj, ml, sj, sl)
  local n, full
  if kind == 9 then
    local lv = mj == 0x11 and ml or sj == 0x11 and sl or nil
    n, full = lv and (lv < 0x28 and 0 or 2) or 0, 0x78
  elseif kind == 0xf then
    local lv = mj == 0x14 and ml or sj == 0x14 and sl or nil
    n, full = lv and ((lv - 10) // 0x14 + 1) or 0, 0xf0
  elseif kind == 0x12 then
    -- Retail tests the sub job against 0x14 here, not 9 (kept).
    local lv = mj == 9 and ml or sj == 0x14 and sl or nil
    n, full = lv and (lv < 0x19 and 0 or 3) or 0, 0x5a
  else
    return nil
  end
  return n, full
end

-- With charges: the full recast adjusted by the entry's calc2 (added) and calc1 (sixtieths off), then
-- the seconds to the next charge, the charges ready and a charge's share. The bundled Timers' rule.
function RB.charges(left, n, full, calc1, calc2)
  if n <= 0 then return nil end
  local function trunc(x) return x < 0 and -math.floor(-x) or math.floor(x) end
  full = full + calc2
  local whole = full - (calc1 & 0x3f) * (1 / 60) * full
  local per = trunc(whole / n)
  whole = trunc(whole)
  if per <= 0 or trunc(whole / n) <= 0 then return nil end
  local nxt = math.fmod(left, per)
  if nxt == 0 and left ~= 0 then nxt = per end
  return nxt, trunc((whole - left) / trunc(whole / n)), per
end

-- The rows: one per running recast, soonest first (a tie by name). r is game.recasts()'s table; p our
-- player; known the set of ability ids we know now (they change with the job).
local function rows_from(r, p, known)
  local rows = {}
  local totals, calc = r.totals or {}, r.calc or {}
  for timer, left in pairs(r.abilities or {}) do
    if left > 0 and timer ~= 900 then
      local a = ability_for_timer(timer, known)
      if a then
        local c = calc[timer] or { calc1 = 0, calc2 = 0 }
        local n, full = RB.charge_rule(a.sub ~= 0 and a.sub or a.kind, p.main_job, p.main_level,
          p.sub_job, p.sub_level)
        local up = math.ceil(left)
        local row = { icon = { kind = "ability", id = a.id }, name = a.name or "", fills = true }
        local nxt, ready, per
        if n then nxt, ready, per = RB.charges(up, n, full, c.calc1, c.calc2) end
        if nxt then
          row.name = ("%s (%d)"):format(row.name, ready)
          -- The share's fraction of a second carries over from the whole.
          row.left, row.total = nxt - (up - left), per
        else
          row.left = left
          row.total = (totals.abilities and totals.abilities[timer]) or left
        end
        rows[#rows + 1] = row
      end
    end
  end
  for spell, left in pairs(r.spells or {}) do
    if left > 0 then
      local s = res.spell(spell)
      rows[#rows + 1] = { icon = { kind = "spell", id = spell }, name = (s and s.name) or ("Spell " .. spell),
        left = left, total = (totals.spells and totals.spells[spell]) or left }
    end
  end
  table.sort(rows, function(a, b)
    if a.left ~= b.left then return a.left < b.left end
    return a.name < b.name
  end)
  return rows
end
RB.rows_from = rows_from

local function draw()
  if not visible() then return clear() end
  local ok, r = pcall(game.recasts)
  if not ok or type(r) ~= "table" then return clear() end
  local pok, p = pcall(game.player)
  if not pok or type(p) ~= "table" then return clear() end
  local known = {}
  local aok, list = pcall(game.abilities)
  if aok and type(list) == "table" then
    for _, id in ipairs(list) do known[id] = true end
  end
  local rows = rows_from(r, p, known)
  if #rows == 0 then return clear() end

  local scr = hud.screen()
  local u = scr.ui_scale
  local place = storage.account.recastbar_place or {}
  local dx, dy = place.x or 0, place.y or 0
  local width = settings.get("width") or 200

  -- What each shown row says, so the signature tells a changed clock or bar from an unchanged one.
  local shown = {}
  for i = 1, math.min(#rows, MAX_ROWS) do
    local row = rows[i]
    local total = row.total or 0
    shown[#shown + 1] = {
      icon = row.icon, name = row.name, left = row.left,
      clock = fmt(row.left),
      frac = total > 0 and math.max(0, math.min(1, (total - row.left) / total)) or 1,
    }
  end
  local more = #rows - #shown

  local sig = { scr.width, scr.height, u, dx, dy, width, more }
  for _, s in ipairs(shown) do
    sig[#sig + 1] = s.icon.kind
    sig[#sig + 1] = s.icon.id
    sig[#sig + 1] = s.name
    sig[#sig + 1] = ("%.2f"):format(s.left)
    sig[#sig + 1] = ("%.3f"):format(s.frac)
  end
  sig = table.concat(sig, "|")
  if sig == last_sig then return end
  last_sig = sig

  local w = width * u
  local x = math.floor(24 * u + dx)
  local y = math.floor(scr.height * 0.35 + dy)
  -- The grip covers the whole panel: a press anywhere on it drags. Replaced by id, never cleared away.
  hud.rect("grip", { x = x, y = y, w = w, h = (#shown + (more > 0 and 1 or 0)) * (ROW_H + GAP) * u,
    colour = { 0, 0, 0, 1 }, visible = true })
  drawn = true
  local ry = y
  for i, s in ipairs(shown) do
    hud.rect("b" .. i, { x = x, y = ry, w = w, h = ROW_H * u, colour = { 10, 12, 16, 180 }, round = 3 * u })
    -- The fill: a rect sized to the fraction, no track of its own — the row's dark background is the
    -- empty channel (hud.bar's black track and frame would outline the fill).
    hud.rect("g" .. i, { x = x + 2 * u, y = ry + 2 * u, w = (w - 4 * u) * s.frac, h = (ROW_H - 4) * u,
      colour = FILL })
    hud.icon("i" .. i, { x = x + 2 * u, y = ry + 2 * u, kind = s.icon.kind, id = s.icon.id,
      size = (ROW_H - 4) * u, tip = { title = s.name, text = s.clock .. " left" } })
    hud.text("n" .. i, { x = x + NAME_DX * u, y = ry + 3 * u, text = clip(s.name, 18), size = 0.9,
      colour = NAME, outline = OUTLINE })
    hud.text("t" .. i, { x = x + w - 4 * u, y = ry + 3 * u, text = s.clock, size = 0.9, align = "right",
      colour = clock_colour(s.left), outline = OUTLINE })
    ry = ry + (ROW_H + GAP) * u
  end
  for i = #shown + 1, shown_n do
    hud.remove("b" .. i)
    hud.remove("g" .. i)
    hud.remove("i" .. i)
    hud.remove("n" .. i)
    hud.remove("t" .. i)
  end
  shown_n = #shown
  if more > 0 then
    hud.text("more", { x = x + NAME_DX * u, y = ry, text = ("+%d more"):format(more), size = 0.8,
      colour = { 165, 175, 195 }, outline = OUTLINE })
  else
    hud.remove("more")
  end
end

hud.on("grip", function(_, e)
  if e.kind == "drag_start" then
    local place = storage.account.recastbar_place or {}
    drag_from = { place.x or 0, place.y or 0 }
  elseif (e.kind == "drag" or e.kind == "drag_end") and drag_from then
    storage.account.recastbar_place = { x = drag_from[1] + e.dx, y = drag_from[2] + e.dy }
    last_sig = nil
    if e.kind == "drag_end" then
      drag_from = nil
      storage.save()
    end
  end
end)

-- While a drag is on, the panel follows the pointer every frame: the 0.25 s timer alone leaves it
-- jumping behind the hand (the bundled target-bar's frame pattern).
events.on("frame", function()
  if drag_from then
    local ok = pcall(draw)
    if not ok then clear() end
  end
end)

events.on("logout", clear)

events.on("settings_changed", function()
  last_sig = nil
end)

local function cmd(arg)
  if arg == "reset" then
    storage.account.recastbar_place = nil
    storage.save()
    last_sig = nil
    chat.add("Recast Bars: place reset.")
    return
  end
  override = not visible()
  chat.add("Recast Bars: " .. (visible() and "on" or "off") .. ".")
  last_sig = nil
  local ok = pcall(draw)   -- take the change at once
  if not ok then clear() end
end

commands.register("recastbar", cmd)
commands.register("rb", cmd)

-- Every so often, guarded: game.recasts() and the HUD read the world, which is not there off-world.
timer.every(0.25, function()
  local ok = pcall(draw)
  if not ok then clear() end
end)

RECASTBAR = RB
return RB