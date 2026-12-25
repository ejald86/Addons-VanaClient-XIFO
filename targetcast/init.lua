-- Target Cast Bars: the current target's cast as a bar — the spell or skill's name on the
-- fill, the target's name above it (toggleable), a colour of your choice. Drag the bar to
-- move it, its bottom-right corner to resize it; both stay where you put them. The always
-- option (off by default) keeps the bar up while you have a target, even when it is not
-- casting: an empty bar, no name, still draggable and resizable. The corner's square can
-- be hidden in Settings — hidden, the corner keeps the resize handle with nothing showing.
--
-- The data is the client's own decoded action events (s2c 0x028, the "action" event:
-- actor, category, param, targets with their results). The rules mirror the client's cast
-- tracking (combat.rs track_cast): category 8 (magic) or 7 (skill) with the "ca" marker
-- (param's low 16 bits 0x6163) starts one, 3/4/11 finishes end it, and any other arg on a
-- start is the interrupt that ends it. The display rules are the modern target panel's
-- (modern/hud.rs target_cast): a spell lives to its base cast time + 2 s, a readied skill
-- 10 s; an unresolvable name shows nothing. The spell's name and cast time are the
-- client's dat (res.spell); a monster skill's name is res.mob_skill.
--
-- The panel is the recastbar/target-bar pattern: elements replaced by id, never cleared
-- and redrawn (hud.clear() takes every handler with the elements, so a clear-per-tick
-- would kill the grips' drag handlers at the first second); the grips are hidden with the
-- panel instead of removed, for the same reason. The frame event redraws every frame —
-- the fill runs — and the 0.25 s timer is the fallback. Everything the draw reads that
-- can fail is pcall-guarded: a tick that errors counts toward the mod's suspension.

local MAGIC_START, SKILL_START = 8, 7
local SKILL_FINISH, MAGIC_FINISH, MOB_SKILL_FINISH = 3, 4, 11
-- The "ca" marker on a start's cmd_arg (param's low 16 bits): 0x6163. Modulo, not the
-- bitwise &, so a float param (however it arrives) cannot error the handler.
local CA = 0x6163
-- The client's display rules: a spell lives to its length + this grace, a readied skill
-- this long (modern/hud.rs target_cast).
local SPELL_GRACE, SKILL_SHOW = 2.0, 10.0

-- The default panel size (UI units) and the resize grip's square (UI units at scale 1).
local DEF_W, DEF_H = 220, 22
local W_MIN, W_MAX, H_MIN, H_MAX = 120, 600, 12, 80
local GRIP = 12

local NAME, OUTLINE = { 240, 235, 220 }, { 0, 0, 0, 220 }
-- The fill's presets; Teal is the client's own cast-bar colour (lua/hud.rs "cast").
local COLOURS = {
  Teal = { 90, 210, 210 },
  Blue = { 92, 148, 198 },
  Green = { 110, 220, 110 },
  Red = { 245, 85, 85 },
  Orange = { 245, 160, 70 },
  Purple = { 170, 110, 220 },
  Gold = { 235, 200, 90 },
  White = { 240, 240, 240 },
}

local override = nil   -- //targetcast's session toggle; nil follows the setting
local drag_from = nil  -- the move grip's grab place
local resize_from = nil -- the corner grip's grabbed size
local last_sig = nil
local drawn = false    -- the panel's elements stand (the grips are hidden with them)
local casts = {}       -- actor id -> {spell, id, at, total}

local TC = {}

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function visible()
  if override ~= nil then return override end
  return settings.get("on") ~= false
end

local function colour_now()
  return COLOURS[settings.get("colour")] or COLOURS.Teal
end

-- The panel's size: the saved one, clamped to the grip's range.
local function size_now()
  local sz = storage.account.targetcast_size or {}
  return clamp(sz.w or DEF_W, W_MIN, W_MAX), clamp(sz.h or DEF_H, H_MIN, H_MAX)
end

-- The panel's place: the saved one, or centred at 62% of the screen's height.
local function place_now(scr, w)
  local p = storage.account.targetcast_place or {}
  local x = p.x or math.floor((scr.width - w) / 2)
  local y = p.y or math.floor(scr.height * 0.62)
  return x, y
end

-- Long names clip to the bar's room (the retail font's ~8 px/char at size 1 is the
-- conservative estimate; the tip would not help here — the bar has none).
local function clip(s, n)
  if n < 4 then n = 4 end
  if #s > n then return s:sub(1, n - 2) .. ".." end
  return s
end
TC.clip = clip

-- The fill's fraction: elapsed over the spell's base time, full for a readied skill or a
-- spell without a known length (the client shows those without a fraction).
function TC.fraction(elapsed, total)
  if not total or total <= 0 then return 1 end
  local f = elapsed / total
  if f < 0 then return 0 end
  if f > 1 then return 1 end
  return f
end

-- Takes the panel down. The grips are hidden, not removed: hud.remove takes an element's
-- handler with it.
local function clear()
  if not drawn then return end
  drawn = false
  hud.set("grip", { visible = false })
  hud.set("rz", { visible = false })
  hud.remove("bg")
  hud.remove("fill")
  hud.remove("sname")
  hud.remove("tname")
  last_sig = nil
end

local function draw()
  if not visible() then return clear() end
  local tok, t = pcall(game.target)
  if not tok or type(t) ~= "table" or not t.id then return clear() end
  local c = casts[t.id]
  local name, total, frac
  if c then
    -- Resolve the name now, when the dat is there (and a spell's whole length); an
    -- unresolvable one shows nothing, as the client's empty-name filter does.
    if c.spell then
      local sok, s = pcall(res.spell, c.id)
      s = sok and s or nil
      name = s and s.name
      total = (s and s.cast_time and s.cast_time > 0) and s.cast_time or nil
      c.total = total
    else
      local mok, m = pcall(res.mob_skill, c.id)
      name = mok and m or nil
    end
    -- The client's display rules, then the same expiry over every entry (a finish packet
    -- missed leaves it to this).
    local now = os.clock()
    if now - c.at > (total and (total + SPELL_GRACE) or SKILL_SHOW) then
      casts[t.id] = nil
      c = nil
    elseif name and name ~= "" then
      frac = TC.fraction(now - c.at, total)
    else
      -- An unresolvable name shows nothing, as the client's filter does; the entry stays
      -- to expire.
      c = nil
    end
    for actor, e in pairs(casts) do
      if now - e.at > (e.total and (e.total + SPELL_GRACE) or SKILL_SHOW) then
        casts[actor] = nil
      end
    end
  end
  -- With the always option the bar stands while there is a target, casting or not; without
  -- it, only while the target casts.
  if not c and settings.get("always") ~= true then return clear() end
  name = (c and name) or ""
  frac = frac or 0

  local scr = hud.screen()
  local u = scr.ui_scale or 1
  local w, h = size_now()
  local x, y = place_now(scr, w)
  -- The text sizes follow the bar's height; the target name a little smaller.
  local s = clamp(h / 22, 0.25, 8)
  local ns = clamp(s * 0.85, 0.25, 8)
  local tname = settings.get("show_name") ~= false and t.name or nil
  local nh = tname and (16 * ns + 2 * u) or 0
  local bar_y = y + nh

  -- What the panel says, so the signature tells a changed cast or place from an unchanged one.
  local sig = table.concat({ t.id, name, tname or "", ("%.3f"):format(frac),
    x, y, w, h, settings.get("colour"), tostring(settings.get("show_grip")), scr.width, scr.height, u }, "|")
  if sig == last_sig then return end

  local chars = math.max(4, math.floor((w - 16 * u) / (8 * s * u)))
  -- The move grip: the whole panel, under everything pressable. Then the corner grip,
  -- topmost for presses in its square (layer) — hidden, it is drawn near-transparent and
  -- keeps the handle (visible = false would take the pointer with it). drawn stands as
  -- soon as the first element is put, so an error half-way leaves clear() something to
  -- take down.
  hud.rect("grip", { x = x, y = y, w = w, h = nh + h, colour = { 0, 0, 0, 1 }, layer = 0, visible = true })
  drawn = true
  local grip_colour = settings.get("show_grip") ~= false and { 210, 210, 215, 80 } or { 0, 0, 0, 1 }
  hud.rect("rz", { x = x + w - GRIP * u, y = bar_y + h - GRIP * u, w = GRIP * u, h = GRIP * u,
    colour = grip_colour, layer = 1, visible = true })
  -- The track, then the fill: a plain rect sized to the fraction, no hud.bar — its black
  -- track and frame would outline the fill (the recastbar's reason).
  hud.rect("bg", { x = x, y = bar_y, w = w, h = h, colour = { 10, 12, 16, 200 }, round = 3 * u })
  hud.rect("fill", { x = x + 2 * u, y = bar_y + 2 * u, w = math.max(0, (w - 4 * u) * frac),
    h = h - 4 * u, colour = colour_now() })
  -- The spell's name, centred on the bar (none when nothing is casting); the target's above it.
  if name ~= "" then
    hud.text("sname", { x = x + w / 2, y = bar_y + math.max(0, (h - 16 * s) / 2),
      text = clip(name, chars), size = s, align = "center", colour = { 255, 255, 255 }, outline = OUTLINE })
  else
    hud.remove("sname")
  end
  if tname then
    hud.text("tname", { x = x + w / 2, y = y, text = clip(tname, math.max(4, math.floor((w - 16 * u) / (8 * ns * u)))),
      size = ns, align = "center", colour = NAME, outline = OUTLINE })
  else
    hud.remove("tname")
  end
  last_sig = sig
end

-- The move grip: a press anywhere on the panel drags it (the dx/dy are the whole distance
-- from the press, so each event sets the place outright).
hud.on("grip", function(_, e)
  if type(e) ~= "table" then return end
  if e.kind == "drag_start" then
    local w = size_now()
    local x, y = place_now(hud.screen(), w)
    drag_from = { x, y }
  elseif (e.kind == "drag" or e.kind == "drag_end") and drag_from then
    storage.account.targetcast_place = { x = drag_from[1] + (e.dx or 0), y = drag_from[2] + (e.dy or 0) }
    last_sig = nil
    if e.kind == "drag_end" then
      drag_from = nil
      storage.save()
    end
  end
end)

-- The corner grip: resizes the panel; the size stays with the account.
hud.on("rz", function(_, e)
  if type(e) ~= "table" then return end
  if e.kind == "drag_start" then
    resize_from = { size_now() }
  elseif (e.kind == "drag" or e.kind == "drag_end") and resize_from then
    storage.account.targetcast_size = {
      w = clamp(resize_from[1] + (e.dx or 0), W_MIN, W_MAX),
      h = clamp(resize_from[2] + (e.dy or 0), H_MIN, H_MAX),
    }
    last_sig = nil
    if e.kind == "drag_end" then
      resize_from = nil
      storage.save()
    end
  end
end)

-- The action events: the client's decoded 0x028. A start with the "ca" marker records the
-- cast (the first result's value is the spell or skill's id); any other arg on a start is
-- the interrupt, and 3/4/11 the finish, both of which end it.
events.on("action", function(a)
  if type(a) ~= "table" then return end
  local cat = a.category
  if cat == MAGIC_START or cat == SKILL_START then
    if a.param and (a.param % 0x10000) == CA then
      local tgt = a.targets and a.targets[1]
      local r = tgt and tgt.results and tgt.results[1]
      local id = r and r.value
      if id then
        casts[a.actor] = { spell = cat == MAGIC_START, id = id, at = os.clock(), total = nil }
        return
      end
    end
    casts[a.actor] = nil
  elseif cat == SKILL_FINISH or cat == MAGIC_FINISH or cat == MOB_SKILL_FINISH then
    casts[a.actor] = nil
  end
end)

-- Every frame: the fill runs, and a drag follows the pointer (the 0.25 s timer alone
-- leaves it jumping behind the hand).
events.on("frame", function()
  local ok = pcall(draw)
  if not ok then clear() end
end)

-- Actor ids are per-zone and reset on a relog: the casts go with them.
events.on("zone_change", function()
  casts = {}
  clear()
end)
events.on("logout", function()
  casts = {}
  clear()
end)
events.on("settings_changed", function()
  last_sig = nil
end)

local function cmd(arg)
  if arg == "reset" then
    storage.account.targetcast_place = nil
    storage.account.targetcast_size = nil
    storage.save()
    last_sig = nil
    chat.add("Target Cast Bars: place and size reset.")
    return
  end
  override = not visible()
  chat.add("Target Cast Bars: " .. (visible() and "on" or "off") .. ".")
  last_sig = nil
  local ok = pcall(draw)   -- take the change at once
  if not ok then clear() end
end

commands.register("targetcast", cmd)
commands.register("tcast", cmd)

-- Every so often, guarded: game.target() and the HUD read the world, which is not there
-- off-world.
timer.every(0.25, function()
  local ok = pcall(draw)
  if not ok then clear() end
end)

TARGETCAST = TC
return TC