-- Target Watch: the current target's HP bar with the effects on it, each timed in minutes and seconds.
--
-- The bar is the bundled target-bar's idea (name, HP %, distance, dragged to a saved place); the effect
-- rows under it are new. Their timers come from two places:
--   * the bundled Timers mod's service (mods.call "timers" "effects_on") when it runs: the effects it
--     tracks, timed by its durations reckoning (LandSandBoat's) — a countdown, m:ss, or h:mm:ss past an
--     hour;
--   * what this mod tracks itself from action results and battle messages: any effect landing on the
--     target, by anyone's hand, with its length from data/actions.tsv — the bundled Timers mod's own
--     table, made from LandSandBoat's scripts and data (GPL-3.0; the text is beside it in data/LICENSE).
--     Those count down from the table's base length too; an effect the table gives no length for shows
--     the time since it landed instead ("+m:ss", muted) — without a length a countdown would be a guess.
-- The Timers call swallows everything: the panel is decoration, and an error re-raised from it would count
-- toward this mod's suspension (20 mod errors in 60 s suspend it). The periodic draw is pcall-guarded for
-- the same reason (game.target() errors off-world).
--
-- The panel's elements are replaced by id, never cleared and redrawn: hud.clear() takes every handler
-- with the elements, so a clear-per-clock-change would kill the grip's drag handler at the first second
-- and the panel could no longer be moved. The grip is hidden with the panel instead of removed, for the
-- same reason.

local REMOVED = { [83] = true, [123] = true, [159] = true, [321] = true, [341] = true, [343] = true, [378] = true,
  [453] = true }
local WORN = { [204] = true, [206] = true }
local DEFEATED = { [6] = true, [20] = true, [97] = true }

local MAX_ROWS = 10
-- A row's height, its icon's size and the name's offset from the bar's left (UI units).
local ROW_H, ICON, NAME_DX = 18, 14, 17
-- How long a counted row stays past its predicted end while the server's word is awaited.
local GRACE = 3.0

local now = os.clock

-- The action categories whose results can land a tracked effect (the Timers engine's mapping; category 3,
-- weapon skills, takes the ws rows on its own).
local CAT_KIND = { [4] = "spell", [6] = "ability", [14] = "ability", [15] = "ability", [11] = "pet", [13] = "pet" }

local landed = {}      -- target id -> {status id -> {at, secs, from}}
local override = nil   -- //targetwatch's session toggle; nil follows the setting
local drag_from = nil
local last_sig = nil
local drawn = false    -- the panel's elements stand (the grip is hidden with them)
local hide_state = nil     -- the game's target display's last state as pushed to the client
local hide_warned = false  -- the ui.native permission notice has been shown

local TW = {}

local function visible()
  if override ~= nil then return override end
  return settings.get("on") == true
end

-- The game's own target display: this panel replaces it, so when the setting is on the game's target HUD
-- is hidden with the client's ui.native.hide("target"). The hide needs the ui.native permission (the mod
-- asks for it; allow it in Settings > Mods or with /lua grant targetwatch ui.native) and lifts by itself
-- when this mod unloads. Pushed only on change, so the periodic timer can call it freely.
local function apply_target_hide()
  if not ui or not ui.native or not ui.native.hide then return end
  local want = settings.get("hide_game_target") == true
  if hide_state == want or (not want and hide_state == nil) then return end
  local ok = pcall(ui.native.hide, "target", want)
  if ok then
    hide_state = want
    hide_warned = false
  elseif want and not hide_warned then
    hide_warned = true
    chat.add("Target Watch: hiding the game's target display needs the ui.native permission — allow it "
      .. "in Settings > Mods, or with /lua grant targetwatch ui.native.")
  end
end

-- Takes the panel down. The grip is hidden, not removed: hud.remove takes an element's handler with it.
local function clear()
  if not drawn then return end
  drawn = false
  hud.set("grip", { visible = false })
  hud.remove("name")
  hud.remove("hpp")
  hud.remove("bar")
  hud.remove("dist")
  hud.remove("more")
  for i = 1, MAX_ROWS do
    hud.remove("r" .. i)
    hud.remove("rn" .. i)
    hud.remove("rc" .. i)
  end
  last_sig = nil
end

-- m:ss, or h:mm:ss past an hour (the Timers dock's clock), rounded up to the second.
local function fmt(secs)
  local s = math.max(0, math.ceil(secs))
  if s >= 3600 then return ("%d:%02d:%02d"):format(s // 3600, s % 3600 // 60, s % 60) end
  return ("%d:%02d"):format(s // 60, s % 60)
end
TW.fmt = fmt

-- The Timers dock's thresholds (timer.lua): green from 30 s, yellow from 20, orange from 10, else red.
local GREEN, YELLOW, ORANGE, RED = { 110, 220, 110 }, { 235, 220, 90 }, { 245, 160, 70 }, { 245, 85, 85 }
local MUTED, NAME, WHITE, OUTLINE = { 165, 175, 195 }, { 240, 235, 220 }, { 255, 255, 255 }, { 0, 0, 0, 220 }

local function clock_colour(left)
  if left >= 30 then return GREEN end
  if left >= 20 then return YELLOW end
  if left >= 10 then return ORANGE end
  return RED
end

-- The Timers mod's tracked effects on `id`, or nil when it is not running, suspended or has none.
local function read_timers(id)
  if not mods or not mods.call then return nil end
  local ok, list = pcall(mods.call, "timers", "effects_on", id)
  if not ok or type(list) ~= "table" then return nil end
  return list
end

-- data/actions.tsv (the bundled Timers mod's table, made from LandSandBoat's scripts and data — GPL-3.0,
-- the text is beside it): kind, id, target, effect, param, landed, base, formula, mods, know, tier.
-- What the rows here need: which result messages land the effect, the effect's status, the target the
-- row is for (a "self" row lands on the caster and on nobody else), and its base length (a random
-- length's longest, as an upper bound; "-" no length).
local casts = { spell = {}, ability = {}, ws = {}, pet = {} }

-- Formulas the table gives no base for and that are never tracked: the engine's own never-timed set
-- (boosts and removals that keep their end time, auras and hidden elements it handles elsewhere), plus
-- Absorb-Stat's drain and boost — their length scales with the caster's skill and gear (the engine's
-- reckonings differ per caster), so no honest estimate comes from the table alone and the player asked
-- for them gone rather than wrong.
local SKIP_FORMULA = { QD_BOOST = true, REMOVE = true, DISPEL = true, COPY = true, STEAL = true,
  AURA = true, AURA_LUOPAN = true, HIDDEN_ELE = true, NONE = true,
  ABSORB_STAT = true, ABSORB_SELF = true }

do
  local text = fs and fs.read and fs.read("data/actions.tsv")
  if text then
    for line in text:gmatch("[^\n]+") do
      if line:sub(1, 1) ~= "#" then
        local f = {}
        for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
        local kind, id = f[1], tonumber(f[2])
        local effect = tonumber(f[4]) or 0
        if #f >= 11 and casts[kind] and id and effect > 0 then
          local msgs = {}
          for m in f[6]:gmatch("[^,]+") do
            local n = tonumber(m)
            if n then msgs[n] = true end
          end
          local secs
          if f[7] ~= "-" then
            local _, hi = f[7]:match("^([%d.]+)-([%d.]+)$")
            secs = tonumber(hi or f[7])
            if not secs or secs <= 0 then secs = nil end
          end
          local list = casts[kind][id]
          if not list then
            list = {}
            casts[kind][id] = list
          end
          list[#list + 1] = {
            effect = effect, target = f[3], param = f[5]:sub(1, 1), landed = msgs, secs = secs,
            formula = f[8], know = f[10]:sub(1, 1),
          }
        end
      end
    end
  end
end

-- Whether a result lands this row (the Timers engine's rule, its param kinds): its message, then the
-- value the row's kind expects.
local function lands(row, message, value)
  if not row.landed[message] then return false end
  local p = row.param
  if p == "E" then return value == row.effect end
  if p == "D" and row.formula == "HELIX" then return value > 0 end
  if p == "R" then return value >= 1 and value <= 11 end
  if p == "S" or p == "G" then return value > 0 end
  if p == "V" then return value == 531 end
  return true
end

-- What put an effect on (the tip's source), as the Timers engine names it.
local function source_name(kind, id)
  if kind == "spell" then
    local s = res.spell(id)
    return s and s.name
  elseif kind == "ws" then
    local a = res.ability(id)
    return a and a.name
  elseif kind == "pet" then
    local m = res.mob_skill and res.mob_skill(id)
    if type(m) == "table" then m = m.name end
    local a = res.ability(0x200 + id)
    return m or (a and a.name)
  else
    local a = res.ability(0x200 + id)
    return a and a.name
  end
end

-- The rows for `t`: the Timers list's effects first (its reckoning, soonest to expire first, the untimed
-- last among them), then what this mod tracked (countdowns from the table's length, soonest first; the
-- effects with no length, newest first).
local function rows_for(t, timers)
  local out, seen = {}, {}
  local t_now = now()
  for _, e in ipairs(timers or {}) do
    seen[e.status] = true
    out[#out + 1] = { group = 0, status = e.status, name = e.name, left = e.left }
  end
  for status, e in pairs(landed[t.id] or {}) do
    if not seen[status] then
      if e.secs then
        out[#out + 1] = { group = 1, status = status, from = e.from, left = e.secs - (t_now - e.at) }
      else
        out[#out + 1] = { group = 2, status = status, from = e.from, ago = t_now - e.at }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.group ~= b.group then return a.group < b.group end
    if a.group == 2 then return a.ago > b.ago end
    return (a.left or math.huge) < (b.left or math.huge)
  end)
  return out
end

local function draw()
  if not visible() then return clear() end
  local t = game.target()
  if not t then return clear() end
  local scr = hud.screen()
  local u = scr.ui_scale
  local p = storage.account.place or {}
  local dx, dy = p.x or 0, p.y or 0
  local width = settings.get("width") or 420
  local show_effects = settings.get("effects") ~= false
  local show_dist = settings.get("distance") ~= false

  -- The Timers list, fresh: its rows change as effects land and wear off.
  local timers = show_effects and read_timers(t.id) or nil
  local list = show_effects and rows_for(t, timers) or {}

  -- What each shown row says, so the signature tells a changed clock from an unchanged one.
  local shown = {}
  for i, r in ipairs(list) do
    if i > MAX_ROWS then break end
    local effect = res.status(r.status) or r.name or r.from or ("Effect " .. r.status)
    local text, colour, tip
    if r.group == 0 then
      if r.left then
        text, colour = fmt(r.left), clock_colour(r.left)
        tip = { title = effect, text = (r.name and ("from " .. r.name .. ": ") or "") .. text .. " left" }
      else
        text, colour = "--:--", MUTED
        tip = { title = effect, text = "no known length" }
      end
    elseif r.group == 1 then
      -- Our tracked countdown: the table's base length, an estimate where gear and merits move it.
      text, colour = fmt(r.left), clock_colour(r.left)
      tip = { title = effect,
        text = (r.from and ("from " .. r.from .. ": ") or "") .. "about " .. text .. " left (estimated)" }
    else
      local ago = math.floor(r.ago)
      text, colour = "+" .. fmt(ago), MUTED
      tip = { title = effect,
        text = (r.from and ("from " .. r.from .. ", ") or "") .. "landed " .. fmt(ago) .. " ago" }
    end
    shown[#shown + 1] = { status = r.status, label = effect, clock = text, colour = colour, tip = tip }
  end
  local more = #list - #shown

  local sig = { t.id, t.hpp, scr.width, scr.height, u, dx, dy, width, show_effects and 1 or 0,
    show_dist and 1 or 0, show_dist and ("%.1f"):format(t.distance or 0) or "", more }
  for _, s in ipairs(shown) do
    sig[#sig + 1] = s.status
    sig[#sig + 1] = s.clock
  end
  sig = table.concat(sig, "|")
  if sig == last_sig then return end
  last_sig = sig

  local w, h = width * u, 10 * u
  local x = math.floor((scr.width - w) / 2 + dx)
  local y = math.floor(scr.height * 0.12 + dy)
  local ry = y + h + (show_dist and 18 or 6) * u
  local bottom = ry + #shown * ROW_H * u + (more > 0 and ROW_H * u or 0)
  -- The grip covers the whole panel: a press anywhere on it drags. Replaced by id, never cleared away.
  hud.rect("grip", { x = x, y = y - 20 * u, w = w, h = bottom - (y - 20 * u), colour = { 0, 0, 0, 1 },
    visible = true })
  drawn = true
  hud.text("name", { x = x, y = y - 18 * u, text = t.name or "", size = 1.0, colour = NAME, outline = OUTLINE })
  hud.text("hpp", { x = x + w, y = y - 18 * u, text = (t.hpp or 0) .. "%", size = 1.0, align = "right",
    colour = WHITE, outline = OUTLINE })
  hud.bar("bar", { x = x, y = y, w = w, h = h, value = (t.hpp or 0) / 100, kind = "hp" })
  if show_dist then
    hud.text("dist", { x = x + w, y = y + h + 3 * u, text = ("%.1f"):format(t.distance or 0), size = 0.8,
      align = "right", colour = { 210, 210, 215 }, outline = OUTLINE })
  else
    hud.remove("dist")
  end
  for i, s in ipairs(shown) do
    hud.icon("r" .. i, { x = x, y = ry, kind = "status", id = s.status, size = ICON * u, tip = s.tip })
    hud.text("rn" .. i, { x = x + NAME_DX * u, y = ry, text = s.label, size = 0.9, colour = NAME,
      outline = OUTLINE })
    hud.text("rc" .. i, { x = x + w, y = ry, text = s.clock, size = 0.9, align = "right", colour = s.colour,
      outline = OUTLINE })
    ry = ry + ROW_H * u
  end
  for i = #shown + 1, MAX_ROWS do
    hud.remove("r" .. i)
    hud.remove("rn" .. i)
    hud.remove("rc" .. i)
  end
  if more > 0 then
    hud.text("more", { x = x + NAME_DX * u, y = ry, text = ("+%d more"):format(more), size = 0.8, colour = MUTED,
      outline = OUTLINE })
  else
    hud.remove("more")
  end
end

-- What landed on the target from anyone: the action's own results against the table (the status in the
-- result's value for the value-param kinds, the row's effect for the rest), minus the removals, the
-- wear-offs and the defeats; the bearer's death flag ends its list.
events.on("action", function(a)
  local kind = CAT_KIND[a.category]
  local rows = kind and casts[kind][a.param]
  if a.category == 3 then rows = casts.ws[a.param] end
  for _, tg in ipairs(a.targets or {}) do
    for _, r in ipairs(tg.results or {}) do
      if REMOVED[r.message] then
        if landed[tg.id] then landed[tg.id][r.value] = nil end
      end
      if r.info & 1 ~= 0 then landed[tg.id] = nil end
      if rows then
        for _, row in ipairs(rows) do
          -- A "self" row lands on its caster and on nobody else (the Timers engine's rule): an
          -- Absorb-Stat's boost on the one who cast it, never on the monster being drained.
          if row.know ~= "n" and not SKIP_FORMULA[row.formula] and lands(row, r.message, r.value)
              and (row.target ~= "self" or tg.id == a.actor) then
            local b = landed[tg.id]
            if not b then
              b = {}
              landed[tg.id] = b
            end
            b[row.effect] = { at = now(), secs = row.secs, from = source_name(kind or "ws", a.param) }
          end
        end
      end
    end
  end
end)

events.on("battle_message", function(_, target, message, param1)
  local m = message & 0x7fff
  if WORN[m] then
    if landed[target] then landed[target][param1] = nil end
  elseif DEFEATED[m] then
    landed[target] = nil
  end
end)

-- Zoning: what was tracked stays behind (the Timers engine drops the same; the bar follows the new target).
events.on("zone_change", function()
  landed = {}
end)

events.on("settings_changed", function()
  last_sig = nil
  pcall(apply_target_hide)
end)

hud.on("grip", function(_, e)
  if e.kind == "drag_start" then
    local p = storage.account.place or {}
    drag_from = { p.x or 0, p.y or 0 }
  elseif (e.kind == "drag" or e.kind == "drag_end") and drag_from then
    storage.account.place = { x = drag_from[1] + e.dx, y = drag_from[2] + e.dy }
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

local function toggle()
  override = not visible()
  chat.add("Target Watch: " .. (visible() and "on" or "off") .. ".")
  last_sig = nil
end

commands.register("targetwatch", toggle)
commands.register("tw", toggle)

-- Every so often, guarded: game.target() and the HUD read the world, which is not there off-world.
timer.every(0.25, function()
  pcall(apply_target_hide)
  local ok = pcall(draw)
  if not ok then clear() end
end)

-- Buckets of entities gone from range, and rows past their predicted end while the server's wear-off is
-- awaited: pruned here, where the world is readable.
local function prune()
  local t = now()
  for id, b in pairs(landed) do
    if not game.entity(id) then
      landed[id] = nil
    else
      for status, e in pairs(b) do
        if e.secs and t - e.at > e.secs + GRACE then b[status] = nil end
      end
    end
  end
end
timer.every(2, function()
  pcall(prune)
end)

-- Push the game's target display's state once at load (a no-op while the setting is off).
pcall(apply_target_hide)

TARGETWATCH = TW
return TW