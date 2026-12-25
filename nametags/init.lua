-- Name Tags — the client's name plates, replaced.
--
-- While active the mod hides the stock plates (ui.native.hide "plates") and
-- draws one world-space label per loaded entity with draw.text, classified
-- into types (self, party/alliance, trusts and pets, other players, NPCs,
-- monsters), each with its own size, colour and the shared outline.
--
-- Shape: a half-second tick rebuilds the entity set (game.entities is a fresh
-- snapshot per call — never per frame); the frame handler reads each known
-- entity's live spot with game.entity(id), one hash lookup each, so labels
-- track walking entities without lag. An entity that vanishes between ticks
-- loses its label at once (the stock plates do too); a stale shape is removed
-- by id, never by prefix.
--
-- draw.text's size is a fixed screen-space multiplier — world text does not
-- scale with distance — so the mod applies the stock plate's own shrink curve
-- (client/mod.rs plate_scale) itself: full size up to about 5.39 yalms, then
-- (4100 - z) / 80 for z = 4096.006 * (1 - 0.1 / d), asymptotic to 0.05. The
-- result clamps to draw.text's 0.25..8, so far labels read a touch larger than
-- the stock's near-invisible ones; Max Distance bounds the clutter.
--
-- The stock plate filter, as far as the entity table allows: hidden entities
-- (server or event), empty or '_' names, untargetables (doors, objects, event
-- NPCs — the stock shows those only while an event binds them) and the luopan
-- models 0xb22..0xb31 get no label, as they get no stock plate. Deviations
-- from the stock the entity table cannot express: a sneaked player keeps its
-- label (invisibility is not exposed), and the plate's linkshell pearl, rank
-- glyph and job-master stars have no label-side equivalent (their data is not
-- exposed to mods).
--
-- Fixed from in-game reports (2026-12-24): the shrink curve runs on the
-- camera's depth, not the player's distance (else our own label and close
-- NPCs' vanished); colour channels are rounded to integers (mlua refuses a
-- float where u8 is read, and a pulsing target's alpha aborted the whole
-- frame loop — the freeze while targeting); the anchor lift is clamped, and a
-- nil or non-positive height — a model whose bind-pose top sits at or below
-- its origin, hanging and flying models included — gets a generous lift
-- instead (the wasp and moggle reports); our own label tracks the reported
-- position with a critically damped spring, since the model draws at the
-- client's sub-frame interpolation of its stepped positions (the jitter
-- report). //nametags diag dumps the raw anchor fields of the target or
-- nearest entity.
--
-- Every tick and frame is pcall-guarded: an uncaught error counts towards the
-- host's suspension threshold, and a world query can fail at logout or zone
-- change. The guard swallows on purpose — the next tick retries.

local M = {}

local TYPES = { "self", "ally", "trust", "player", "npc", "mob" }

-- Defaults in the spirit of the stock relationship palette (party green, mob
-- red, NPC blue); the player edits each on the Mods page.
local DEFAULT_COLOURS = {
  self = { 255, 255, 255, 255 },
  ally = { 120, 235, 120, 255 },
  trust = { 150, 255, 200, 255 },
  player = { 230, 230, 230, 255 },
  npc = { 130, 180, 255, 255 },
  mob = { 255, 110, 90, 255 },
}
local DEFAULT_OUTLINE = { 0, 0, 0, 200 }

-- The anchor lift's bounds: an odd model can carry an odd height (a flying
-- mob's rest pose once put its "top" below the origin, and the label went
-- under the wasp), so the lift is clamped and the label stays above the
-- entity whatever the model.
local MIN_LIFT, MAX_LIFT = 0.8, 4.0
-- A nil or non-positive height is a model whose bind-pose top sits at or
-- below its origin (hanging and flying models, stubs): the body draws above
-- the position point, so the small clamp alone would still put the label in
-- it. Such entities get a generous lift instead.
local FAR_LIFT = 2.5

-- Our own label's tracker: the model draws at the client's sub-frame
-- interpolation of its retail-step positions (draw_pos lerps across the
-- current frame), while the entity table reports the stepped position
-- itself. Exponential easing left a lag under motion (v/rate) and ripple
-- through the steps; a critically damped spring tracks a moving target with
-- no steady-state lag and smooths the steps instead.
local SELF_OMEGA = 40.0 -- rad/s: settles in ~0.1 s, well above the 30 Hz steps
local SELF_SNAP = 4.0   -- yalms: a bigger gap is a teleport, not motion
local SELF_MAX_DT = 0.05 -- s: the semi-implicit integration's stability bound

-- draw.text reads its colour channels as u8, and mlua refuses a non-integral
-- float there ("out of range") — the error would abort the whole frame loop at
-- the offending label, which is the freeze seen while a target's plate pulsed
-- (its alpha is a float). Round every channel; a missing one is 255, as
-- hud::colour defaults it.
local function ic(v) return math.floor((tonumber(v) or 0) + 0.5) end
local function chan(v) return v and ic(v) or 255 end

-- The stock shrink curve runs on the camera's view depth, not the player's
-- distance: our own entity sits at distance 0 and an NPC at our feet within a
-- yalm would otherwise lose their labels. render.camera() gives the eye;
-- without it (the lobby) the player distance stands in.
local function camera_eye()
  local ok, cam = pcall(render.camera)
  if ok and type(cam) == "table" and type(cam.eye) == "table" then
    local e = cam.eye
    if type(e.x) == "number" and type(e.y) == "number" and type(e.z) == "number" then
      return e
    end
  end
  return nil
end

-- The stock plate's distance curve (client/mod.rs plate_scale): the plate is
-- full size below z = 4020 (about 5.39 yalms), then (4100 - z) / 80. nil
-- inside 1 yalm — the camera is within the model and the stock shows nothing.
local function plate_scale(d)
  if d < 1.0 then return nil end
  local z = 4096.006256 * (1.0 - 0.1 / d)
  if z < 4020.0 then return 1.0 end
  return (4100.0 - z) / 80.0
end

-- The stock plate filter, as far as the entity table allows.
local function labelled(e)
  if e.hidden then return false end
  local n = e.name
  if not n or n == "" or n:sub(1, 1) == "_" then return false end
  if not e.targetable then return false end
  local m = e.model or 0
  if m >= 0xb22 and m <= 0xb31 then return false end -- the luopans
  return true
end

-- Type order matters: a trust is an NPC standing in the party, and a pet can
-- be a mob, so both are claimed before the kind checks.
local function classify(e)
  if e.me then return "self" end
  if e.trust or e.pet then return "trust" end
  if e.in_party or e.in_alliance then return "ally" end
  if e.kind == "mob" then return "mob" end
  if e.kind == "player" then return "player" end
  return "npc"
end

-- Flying/hovering signal for the generous lift. A hovering entity's position
-- point sits at ground level while its body draws above it, and the bind-pose
-- `height` underestimates that body — the Moggle's diag showed height 0.79
-- with the label still in the body, hitbox 0 (no collision) and status 0 at
-- speed 5 (flight, not a walk). Either signal alone lifts it; players, allies
-- and trusts are never lifted this way — their labels sit on a real height.
local function flies(e)
  if (e.hitbox or 0) <= 0.0 then return true end
  return e.status == 0 and (e.speed or 0) > 0.5
end

local tags = {} -- id -> { name, type, height }; rebuilt by the tick
local self_tracker = nil -- our own label's spring {x, y, z, vx, vy, vz}
local cfg = {} -- type -> { on, size, colour }
local override = nil -- the session toggle; nil follows the setting
local active_state = false
local outline_on, outline_colour = true, DEFAULT_OUTLINE
local max_distance = 50.0

local function refresh_cfg()
  for _, t in ipairs(TYPES) do
    local c = settings.get(t .. "_colour")
    cfg[t] = {
      on = settings.get(t .. "_on") ~= false,
      size = tonumber(settings.get(t .. "_size")) or 1.0,
      colour = (type(c) == "table" and c) or DEFAULT_COLOURS[t],
    }
  end
  outline_on = settings.get("outline") ~= false
  local oc = settings.get("outline_colour")
  if type(oc) == "table" then
    outline_colour = { chan(oc[1]), chan(oc[2]), chan(oc[3]), chan(oc[4]) }
  else
    outline_colour = DEFAULT_OUTLINE
  end
  max_distance = tonumber(settings.get("max_distance")) or 50.0
end

local function active()
  if override ~= nil then return override end
  return settings.get("on") ~= false
end

local function tick()
  local ok, list = pcall(game.entities)
  if not ok or type(list) ~= "table" then return end
  local seen = {}
  for _, e in ipairs(list) do
    if labelled(e) then
      local t = classify(e)
      local c = cfg[t]
      if c and c.on then
        seen[e.id] = true
        local tag = tags[e.id]
        if tag then
          tag.name = e.name
          tag.type = t
          tag.height = e.height
        else
          tags[e.id] = { name = e.name, type = t, height = e.height }
          -- a fresh self tag (a relog under a new id) starts its tracking anew
          if t == "self" then self_tracker = nil end
        end
      end
    end
  end
  for id in pairs(tags) do
    if not seen[id] then
      tags[id] = nil
      draw.remove("nt" .. id)
    end
  end
end

-- Hiding is per-mod and released on unload. A turn-off clears the labels and
-- gives the stock plates back at once; a turn-on ticks at once, so the labels
-- stand without waiting for the half-second timer (the toggle-redraws-at-once
-- convention).
local function set_active(on)
  if on == active_state then return end
  active_state = on
  ui.native.hide("plates", on)
  if on then
    tick()
  else
    draw.clear()
    tags = {}
    self_tracker = nil
  end
end

local function frame(dt)
  if not active_state then return end
  -- the frame event carries its delta where the host gives one, and nothing
  -- on the paths that do not: ease with a 1/60 s stand-in either way.
  local dtime = (type(dt) == "number" and dt > 0) and dt or (1.0 / 60.0)
  pcall(function()
    local target_id
    local pok, p = pcall(game.player)
    if pok and type(p) == "table" then target_id = p.target end
    local eye = camera_eye()
    local now = clock()
    for id, tag in pairs(tags) do
      local eok, e = pcall(game.entity, id)
      if not eok then
        -- the world is not there (logout, zone change): leave the shapes;
        -- a settled frame or the tick clears them
      elseif not e then
        tags[id] = nil
        draw.remove("nt" .. id)
      else
        local c = cfg[tag.type]
        if not (c and c.on) then
          draw.remove("nt" .. id) -- the type was turned off mid-session
        else
          local d = e.distance or 0.0 -- the player's: what Max Distance means
          local sd = d                -- the curve's: the camera's, as the stock's is
          if eye then
            local dx, dy, dz = e.pos.x - eye.x, e.pos.y - eye.y, e.pos.z - eye.z
            sd = math.sqrt(dx * dx + dy * dy + dz * dz)
          end
          local s = d <= max_distance and plate_scale(sd) or nil
          if not s then
            draw.remove("nt" .. id) -- beyond the max distance, or the camera is
                                    -- within a yalm of it, as the stock plate is
          else
            -- Our own label: the model draws at the client's sub-frame
            -- interpolation of its retail-step positions, while the entity
            -- table reports the steps themselves — a critically damped spring
            -- (exact solution, unconditionally stable) tracks the steps with
            -- no steady-state lag and smooths them into the model's motion.
            -- Snap across teleports (zone change, relog, warp). Others draw
            -- at the same position their label uses, so they need none.
            local ax, ay, az = e.pos.x, e.pos.y, e.pos.z
            if e.me then
              if not self_tracker then
                self_tracker = { x = ax, y = ay, z = az, vx = 0.0, vy = 0.0, vz = 0.0 }
              else
                local w = SELF_OMEGA
                local decay = math.exp(-w * dtime)
                -- e(t) = (e0 + (v0 + w e0) t) e^(-w t); v(t) = (v0 - w (v0 + w e0) t) e^(-w t)
                local ex = self_tracker.x - ax
                local bx = self_tracker.vx + w * ex
                self_tracker.x = ax + (ex + bx * dtime) * decay
                self_tracker.vx = (self_tracker.vx - w * bx * dtime) * decay
                local ey = self_tracker.y - ay
                local by = self_tracker.vy + w * ey
                self_tracker.y = ay + (ey + by * dtime) * decay
                self_tracker.vy = (self_tracker.vy - w * by * dtime) * decay
                local ez = self_tracker.z - az
                local bz = self_tracker.vz + w * ez
                self_tracker.z = az + (ez + bz * dtime) * decay
                self_tracker.vz = (self_tracker.vz - w * bz * dtime) * decay
                local gx, gy, gz = self_tracker.x - ax, self_tracker.y - ay, self_tracker.z - az
                if gx * gx + gy * gy + gz * gz > SELF_SNAP * SELF_SNAP then
                  self_tracker = { x = ax, y = ay, z = az, vx = 0.0, vy = 0.0, vz = 0.0 }
                end
              end
              ax, ay, az = self_tracker.x, self_tracker.y, self_tracker.z
            end
            local col = c.colour
            local a = chan(col[4])
            if id == target_id then
              -- the stock target pulse: alpha between 0.5 and 1.0, rounded —
              -- mlua reads the channel as u8 and a float aborts the whole loop
              local ph = (now * 960.0) % 360.0
              a = ic(a * ((math.sin(math.rad(ph)) * 32.0 + 96.0) / 128.0))
            end
            local h = tag.height
            local lift_flying = (tag.type == "npc" or tag.type == "mob") and flies(e)
            if not h or h <= 0.0 or lift_flying then
              h = FAR_LIFT
            elseif h < MIN_LIFT then
              h = MIN_LIFT
            elseif h > MAX_LIFT then
              h = MAX_LIFT
            end
            draw.text("nt" .. id, {
              -- y points down: above the head, or the model hides the name
              at = { x = ax, y = ay - h - 0.3, z = az },
              text = tag.name,
              size = c.size * s,
              colour = { chan(col[1]), chan(col[2]), chan(col[3]), a },
              outline = outline_on and outline_colour or false,
            })
          end
        end
      end
    end
  end)
end

-- Diag: the raw fields the anchor depends on, for the current target (or the
-- nearest entity). An odd model's height can put a label under its entity,
-- and these numbers — with anchor_y, where the mod actually places the label
-- — say which field went odd.
local function diag()
  local t
  local tok, tt = pcall(game.target)
  if tok then t = tt end
  if not t then
    local lok, list = pcall(game.entities)
    if lok and type(list) == "table" then
      local best
      for _, e in ipairs(list) do
        if e.pos and not e.me and (not best or (e.distance or 9e9) < (best.distance or 9e9)) then best = e end
      end
      t = best
    end
  end
  if not t then
    chat.add("Name Tags diag: no target and nothing in range")
    return
  end
  local ty = classify(t)
  local h = t.height
  if not h or h <= 0.0 or ((ty == "npc" or ty == "mob") and flies(t)) then
    h = FAR_LIFT
  elseif h < MIN_LIFT then
    h = MIN_LIFT
  elseif h > MAX_LIFT then
    h = MAX_LIFT
  end
  local py = "?"
  local pok, p = pcall(game.player)
  if pok and type(p) == "table" and p.pos then py = string.format("%.2f", p.pos.y) end
  chat.add(string.format(
    "Name Tags diag: %s (%s) pos=(%.2f, %.2f, %.2f) height=%s anchor_y=%.2f distance=%.2f status=%s speed=%s bones=%s model=0x%x hitbox=%.2f; your y=%s",
    tostring(t.name), tostring(t.kind), t.pos.x, t.pos.y, t.pos.z,
    tostring(t.height), t.pos.y - h - 0.3, t.distance or -1,
    tostring(t.status), tostring(t.speed), tostring(t.bones), t.model or 0, t.hitbox or 0, py))
end

commands.register("nametags", function(...)
  local w = select(1, ...)
  local a = w and w:lower() or ""
  if a == "on" then
    override = true
  elseif a == "off" then
    override = false
  elseif a == "diag" then
    diag()
    return
  elseif a == "" then
    override = not active()
  else
    chat.add("Name Tags: //nametags on | off | diag")
    return
  end
  set_active(active())
  chat.add("Name Tags: " .. (active_state and "on — custom labels" or "off — stock name plates"))
end)

events.on("settings_changed", function()
  refresh_cfg()
  set_active(active())
end)

events.on("frame", frame)
timer.every(0.5, tick)

refresh_cfg()
set_active(active())

M.classify = classify
M.labelled = labelled
M.plate_scale = plate_scale
M.flies = flies
M.active = active

NAMETAGS = M
return M