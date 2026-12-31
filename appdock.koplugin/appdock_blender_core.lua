--[[--
AppDock Blender Core: Mesh-Primitive, Szene, Software-Renderer, Animation, Speichern.
Keine KOReader-Abhaengigkeiten: gezeichnet wird ueber ein "canvas" mit
  canvas.rect(x, y, w, h, {r, g, b})
Dadurch laesst sich der Kern auch am PC testen.

Koordinaten: rechtshaendig, Z zeigt nach oben (wie in Blender). Winkel in Grad.
--]]--

local Core = {}

local sin, cos, sqrt, floor, ceil, max, min, abs, pi, huge =
    math.sin, math.cos, math.sqrt, math.floor, math.ceil, math.max, math.min, math.abs, math.pi, math.huge
local atan2 = math.atan2 or math.atan
local RAD = pi / 180

local function vsub(a, b) return { a[1] - b[1], a[2] - b[2], a[3] - b[3] } end
local function vcross(a, b) return { a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1] } end
local function vdot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end
local function vnorm(a)
    local l = sqrt(vdot(a, a))
    if l < 1e-9 then return { 0, 0, 1 }, 0 end
    return { a[1] / l, a[2] / l, a[3] / l }, l
end
local function clamp(v, lo, hi) return max(lo, min(hi, v)) end

---------------------------------------------------------------------------
-- Rotation
---------------------------------------------------------------------------
--- R = Rz * Ry * Rx, zeilenweise als 9er-Liste.
function Core.rotMatrix(rx, ry, rz)
    local cx, sx, cy, sy, cz, sz = cos(rx * RAD), sin(rx * RAD), cos(ry * RAD), sin(ry * RAD), cos(rz * RAD), sin(rz * RAD)
    return {
        cz * cy, cz * sy * sx - sz * cx, cz * sy * cx + sz * sx,
        sz * cy, sz * sy * sx + cz * cx, sz * sy * cx - cz * sx,
        -sy, cy * sx, cy * cx,
    }
end

---------------------------------------------------------------------------
-- Meshes
---------------------------------------------------------------------------
-- Dreiecke werden bei konvexen Koerpern anhand "outward" so gedreht, dass die
-- Normale nach aussen zeigt (Rueckseiten-Culling braucht das).
local function finish(v, f, outward, two_sided)
    outward = outward or function(c) return c end
    local normals = {}
    for i, t in ipairs(f) do
        local a, b, c = v[t[1]], v[t[2]], v[t[3]]
        local n = vcross(vsub(b, a), vsub(c, a))
        local cen = { (a[1] + b[1] + c[1]) / 3, (a[2] + b[2] + c[2]) / 3, (a[3] + b[3] + c[3]) / 3 }
        if vdot(n, outward(cen)) < 0 then
            t[2], t[3] = t[3], t[2]
            n = { -n[1], -n[2], -n[3] }
        end
        normals[i] = (vnorm(n))
    end
    -- Kanten: scharfe Kanten (Winkel > ~15 Grad) und Rand werden gezeichnet.
    local edge_faces, order = {}, {}
    for i, t in ipairs(f) do
        for e = 1, 3 do
            local a, b = t[e], t[e % 3 + 1]
            local key = min(a, b) .. "_" .. max(a, b)
            local entry = edge_faces[key]
            if not entry then entry = { a = min(a, b), b = max(a, b), faces = {} }; edge_faces[key] = entry; order[#order + 1] = entry end
            entry.faces[#entry.faces + 1] = i
        end
    end
    local edges, tri_edges = {}, {}
    local function feature(entry)
        if #entry.faces ~= 2 then return true end
        return vdot(normals[entry.faces[1]], normals[entry.faces[2]]) < 0.9
    end
    for _, entry in ipairs(order) do entry.feature = feature(entry); if entry.feature then edges[#edges + 1] = { entry.a, entry.b } end end
    for i, t in ipairs(f) do
        local flags = {}
        for e = 1, 3 do
            local a, b = t[e], t[e % 3 + 1]
            flags[e] = edge_faces[min(a, b) .. "_" .. max(a, b)].feature
        end
        tri_edges[i] = flags
    end
    return { v = v, f = f, edges = edges, tfe = tri_edges, two_sided = two_sided or false }
end

local builders = {}

builders.cube = function()
    local v = {
        { -1, -1, -1 }, { 1, -1, -1 }, { 1, 1, -1 }, { -1, 1, -1 },
        { -1, -1, 1 }, { 1, -1, 1 }, { 1, 1, 1 }, { -1, 1, 1 },
    }
    local f = {}
    local function quad(a, b, c, d) f[#f + 1] = { a, b, c }; f[#f + 1] = { a, c, d } end
    quad(1, 2, 3, 4); quad(5, 6, 7, 8); quad(1, 2, 6, 5); quad(2, 3, 7, 6); quad(3, 4, 8, 7); quad(4, 1, 5, 8)
    return finish(v, f)
end

builders.plane = function()
    local v = { { -1, -1, 0 }, { 1, -1, 0 }, { 1, 1, 0 }, { -1, 1, 0 } }
    local f = { { 1, 2, 3 }, { 1, 3, 4 } }
    return finish(v, f, function() return { 0, 0, 1 } end, true)
end

builders.sphere = function()
    local segs, rings = 16, 10
    local v, f = { { 0, 0, 1 } }, {}
    for r = 1, rings - 1 do
        local phi = pi * r / rings
        for s = 0, segs - 1 do
            local th = 2 * pi * s / segs
            v[#v + 1] = { sin(phi) * cos(th), sin(phi) * sin(th), cos(phi) }
        end
    end
    v[#v + 1] = { 0, 0, -1 }
    local function vi(r, s) return 2 + (r - 1) * segs + (s % segs) end
    local bottom = #v
    for s = 0, segs - 1 do f[#f + 1] = { 1, vi(1, s), vi(1, s + 1) } end
    for r = 1, rings - 2 do
        for s = 0, segs - 1 do
            f[#f + 1] = { vi(r, s), vi(r + 1, s), vi(r + 1, s + 1) }
            f[#f + 1] = { vi(r, s), vi(r + 1, s + 1), vi(r, s + 1) }
        end
    end
    for s = 0, segs - 1 do f[#f + 1] = { bottom, vi(rings - 1, s + 1), vi(rings - 1, s) } end
    return finish(v, f)
end

builders.cylinder = function()
    local n = 20
    local v, f = {}, {}
    for i = 0, n - 1 do local a = 2 * pi * i / n; v[#v + 1] = { cos(a), sin(a), -1 } end
    for i = 0, n - 1 do local a = 2 * pi * i / n; v[#v + 1] = { cos(a), sin(a), 1 } end
    v[#v + 1] = { 0, 0, -1 }; v[#v + 1] = { 0, 0, 1 }
    local cb, ct = 2 * n + 1, 2 * n + 2
    for i = 1, n do
        local j = i % n + 1
        f[#f + 1] = { i, j, n + j }; f[#f + 1] = { i, n + j, n + i }
        f[#f + 1] = { cb, j, i }; f[#f + 1] = { ct, n + i, n + j }
    end
    return finish(v, f)
end

builders.cone = function()
    local n = 20
    local v, f = {}, {}
    for i = 0, n - 1 do local a = 2 * pi * i / n; v[#v + 1] = { cos(a), sin(a), -1 } end
    v[#v + 1] = { 0, 0, 1 }; v[#v + 1] = { 0, 0, -1 }
    local apex, cb = n + 1, n + 2
    for i = 1, n do
        local j = i % n + 1
        f[#f + 1] = { i, j, apex }; f[#f + 1] = { cb, j, i }
    end
    return finish(v, f)
end

builders.pyramid = function()
    local v = { { -1, -1, -1 }, { 1, -1, -1 }, { 1, 1, -1 }, { -1, 1, -1 }, { 0, 0, 1 } }
    local f = { { 1, 2, 5 }, { 2, 3, 5 }, { 3, 4, 5 }, { 4, 1, 5 }, { 1, 2, 3 }, { 1, 3, 4 } }
    return finish(v, f)
end

builders.torus = function()
    local nu, nv, R, r = 24, 12, 1, 0.35
    local v, f = {}, {}
    for i = 0, nu - 1 do
        local u = 2 * pi * i / nu
        for j = 0, nv - 1 do
            local w = 2 * pi * j / nv
            v[#v + 1] = { (R + r * cos(w)) * cos(u), (R + r * cos(w)) * sin(u), r * sin(w) }
        end
    end
    local function vi(i, j) return (i % nu) * nv + (j % nv) + 1 end
    for i = 0, nu - 1 do
        for j = 0, nv - 1 do
            f[#f + 1] = { vi(i, j), vi(i + 1, j), vi(i + 1, j + 1) }
            f[#f + 1] = { vi(i, j), vi(i + 1, j + 1), vi(i, j + 1) }
        end
    end
    return finish(v, f, function(c)
        local u = atan2(c[2], c[1])
        return { c[1] - R * cos(u), c[2] - R * sin(u), c[3] }
    end)
end

Core.kinds = { "cube", "plane", "sphere", "cylinder", "cone", "torus", "pyramid" }
Core.kind_titles = {
    cube = "Cube", plane = "Plane", sphere = "Sphere", cylinder = "Cylinder",
    cone = "Cone", torus = "Torus", pyramid = "Pyramid",
}

local mesh_cache = {}
function Core.mesh(kind)
    local m = mesh_cache[kind]
    if not m then
        local build = builders[kind] or builders.cube
        m = build()
        mesh_cache[kind] = m
    end
    return m
end

---------------------------------------------------------------------------
-- Szene
---------------------------------------------------------------------------
Core.palette = {
    { 214, 69, 65 }, { 242, 120, 75 }, { 245, 190, 60 }, { 120, 190, 80 },
    { 40, 170, 140 }, { 60, 140, 220 }, { 90, 90, 200 }, { 160, 90, 200 },
    { 230, 110, 170 }, { 150, 105, 70 }, { 235, 235, 235 }, { 170, 170, 175 },
    { 90, 90, 95 }, { 30, 30, 35 },
}

function Core.newScene()
    local scene = {
        objs = {}, sel = nil, counter = {},
        light = { az = 40, el = 55, strength = 1.0, ambient = 0.35 },
        cam = { yaw = -55, pitch = 28, dist = 9, target = { 0, 0, 0.5 } },
        frame = 1, last = 48, fps = 8, mode = "solid",
    }
    Core.addObject(scene, "cube")
    return scene
end

function Core.addObject(scene, kind, at)
    scene.counter[kind] = (scene.counter[kind] or 0) + 1
    local n = scene.counter[kind]
    local title = Core.kind_titles[kind] or "Object"
    local obj = {
        name = n == 1 and title or (title .. "." .. string.format("%03d", n - 1)),
        kind = kind,
        loc = at and { at[1], at[2], at[3] } or { 0, 0, kind == "plane" and 0 or 1 },
        rot = { 0, 0, 0 }, scl = { 1, 1, 1 },
        color = { 214, 120, 70 }, mat = "matt", keys = {},
    }
    if kind == "plane" then obj.color = { 170, 175, 180 }; obj.scl = { 3, 3, 1 } end
    scene.objs[#scene.objs + 1] = obj
    scene.sel = #scene.objs
    return obj
end

local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, x in pairs(v) do out[k] = copy(x) end
    return out
end
Core.copy = copy

function Core.duplicate(scene)
    local obj = scene.objs[scene.sel or 0]
    if not obj then return nil end
    local dup = copy(obj)
    scene.counter[obj.kind] = (scene.counter[obj.kind] or 0) + 1
    dup.name = (Core.kind_titles[obj.kind] or "Object") .. "." .. string.format("%03d", scene.counter[obj.kind] - 1)
    dup.loc[1] = dup.loc[1] + 0.6
    scene.objs[#scene.objs + 1] = dup
    scene.sel = #scene.objs
    return dup
end

function Core.delete(scene)
    if not scene.sel or not scene.objs[scene.sel] then return false end
    table.remove(scene.objs, scene.sel)
    scene.sel = #scene.objs > 0 and min(scene.sel, #scene.objs) or nil
    return true
end

---------------------------------------------------------------------------
-- Animation (Keyframes, lineare Interpolation mit weichem Anlauf)
---------------------------------------------------------------------------
local function sortedKeys(obj)
    local list = {}
    for frame in pairs(obj.keys or {}) do list[#list + 1] = frame end
    table.sort(list)
    return list
end

function Core.setKey(obj, frame)
    obj.keys = obj.keys or {}
    obj.keys[frame] = { loc = copy(obj.loc), rot = copy(obj.rot), scl = copy(obj.scl) }
end

function Core.removeKey(obj, frame)
    if obj.keys then obj.keys[frame] = nil end
end

function Core.hasKey(obj, frame) return obj.keys ~= nil and obj.keys[frame] ~= nil end

function Core.evaluate(obj, frame)
    local list = sortedKeys(obj)
    if #list == 0 then return end
    local function apply(key) obj.loc, obj.rot, obj.scl = copy(key.loc), copy(key.rot), copy(key.scl) end
    if frame <= list[1] then return apply(obj.keys[list[1]]) end
    if frame >= list[#list] then return apply(obj.keys[list[#list]]) end
    for i = 1, #list - 1 do
        local f0, f1 = list[i], list[i + 1]
        if frame >= f0 and frame <= f1 then
            local t = (frame - f0) / (f1 - f0)
            t = t * t * (3 - 2 * t)
            local a, b = obj.keys[f0], obj.keys[f1]
            for _, field in ipairs({ "loc", "rot", "scl" }) do
                local out = {}
                for k = 1, 3 do out[k] = a[field][k] + (b[field][k] - a[field][k]) * t end
                obj[field] = out
            end
            return
        end
    end
end

function Core.setFrame(scene, frame)
    scene.frame = clamp(floor(frame), 1, scene.last)
    for _, obj in ipairs(scene.objs) do Core.evaluate(obj, scene.frame) end
end

---------------------------------------------------------------------------
-- Speichern / Laden (Lua-Tabelle als Text)
---------------------------------------------------------------------------
local function ser(v, out)
    local t = type(v)
    if t == "number" then out[#out + 1] = string.format("%.6g", v)
    elseif t == "boolean" then out[#out + 1] = tostring(v)
    elseif t == "string" then out[#out + 1] = string.format("%q", v)
    elseif t == "table" then
        out[#out + 1] = "{"
        for k, x in pairs(v) do
            if type(k) == "number" then out[#out + 1] = "[" .. k .. "]="
            else out[#out + 1] = "[" .. string.format("%q", k) .. "]=" end
            ser(x, out)
            out[#out + 1] = ","
        end
        out[#out + 1] = "}"
    else out[#out + 1] = "nil" end
end

function Core.serialize(scene)
    local out = { "return " }
    ser({ version = 1, scene = scene }, out)
    return table.concat(out)
end

function Core.deserialize(text)
    local fn = (loadstring or load)(text, "scene", "t", {})
    if not fn then return nil end
    if setfenv then pcall(setfenv, fn, {}) end
    local ok, data = pcall(fn)
    if not ok or type(data) ~= "table" or type(data.scene) ~= "table" then return nil end
    local s = data.scene
    s.objs = type(s.objs) == "table" and s.objs or {}
    s.counter = type(s.counter) == "table" and s.counter or {}
    s.light = s.light or { az = 40, el = 55, strength = 1, ambient = .35 }
    s.cam = s.cam or { yaw = -55, pitch = 28, dist = 9, target = { 0, 0, .5 } }
    s.frame, s.last = s.frame or 1, s.last or 48
    s.mode = s.mode or "solid"
    for _, obj in ipairs(s.objs) do obj.keys = obj.keys or {} end
    if s.sel and not s.objs[s.sel] then s.sel = nil end
    return s
end

---------------------------------------------------------------------------
-- Zeichenhilfen
---------------------------------------------------------------------------
local function fillTri(canvas, vp, x1, y1, x2, y2, x3, y3, color)
    local vy0, vy1 = vp.y, vp.y + vp.h - 1
    local miny = max(vy0, floor(min(y1, y2, y3)))
    local maxy = min(vy1, ceil(max(y1, y2, y3)))
    local vx0, vx1 = vp.x, vp.x + vp.w
    for y = miny, maxy do
        local yc = y + 0.5
        local xl, xr = huge, -huge
        if (y1 <= yc and y2 > yc) or (y2 <= yc and y1 > yc) then
            local x = x1 + (x2 - x1) * (yc - y1) / (y2 - y1)
            if x < xl then xl = x end; if x > xr then xr = x end
        end
        if (y2 <= yc and y3 > yc) or (y3 <= yc and y2 > yc) then
            local x = x2 + (x3 - x2) * (yc - y2) / (y3 - y2)
            if x < xl then xl = x end; if x > xr then xr = x end
        end
        if (y3 <= yc and y1 > yc) or (y1 <= yc and y3 > yc) then
            local x = x3 + (x1 - x3) * (yc - y3) / (y1 - y3)
            if x < xl then xl = x end; if x > xr then xr = x end
        end
        if xr >= xl then
            local a, b = max(vx0, floor(xl + 0.5)), min(vx1, floor(xr + 0.5))
            if b > a then canvas.rect(a, y, b - a, 1, color) end
        end
    end
end

local function drawLine(canvas, vp, x0, y0, x1, y1, thick, color)
    local dx, dy = x1 - x0, y1 - y0
    local steps = max(abs(dx), abs(dy))
    if steps > 5000 or steps ~= steps then return end
    steps = max(1, floor(steps))
    local sx, sy = dx / steps, dy / steps
    local vx0, vy0, vx1, vy1 = vp.x, vp.y, vp.x + vp.w - thick, vp.y + vp.h - thick
    local x, y = x0, y0
    local h = floor(thick / 2)
    for _ = 0, steps do
        local px, py = floor(x + 0.5) - h, floor(y + 0.5) - h
        if px >= vx0 and px <= vx1 and py >= vy0 and py <= vy1 then canvas.rect(px, py, thick, thick, color) end
        x, y = x + sx, y + sy
    end
end

local function quant(c) return { floor(c[1] / 8) * 8, floor(c[2] / 8) * 8, floor(c[3] / 8) * 8 } end

---------------------------------------------------------------------------
-- Kamera
---------------------------------------------------------------------------
function Core.camera(scene, vp)
    local cam = scene.cam
    local cp, sp = cos(cam.pitch * RAD), sin(cam.pitch * RAD)
    local cyw, syw = cos(cam.yaw * RAD), sin(cam.yaw * RAD)
    local t = cam.target
    local eye = { t[1] + cam.dist * cp * cyw, t[2] + cam.dist * cp * syw, t[3] + cam.dist * sp }
    local f = vnorm(vsub(t, eye))
    local right = vnorm(vcross(f, { 0, 0, 1 }))
    local up = vcross(right, f)
    return {
        eye = eye, f = f, r = right, u = up,
        cx = vp.x + vp.w / 2, cy = vp.y + vp.h / 2, focal = min(vp.w, vp.h) * 1.15,
    }
end

local NEAR = 0.15

--- Weltpunkt -> Bildschirm (sx, sy, tiefe) oder nil hinter der Kamera.
function Core.project(c, p)
    local dx, dy, dz = p[1] - c.eye[1], p[2] - c.eye[2], p[3] - c.eye[3]
    local z = dx * c.f[1] + dy * c.f[2] + dz * c.f[3]
    if z < NEAR then return nil end
    local x = dx * c.r[1] + dy * c.r[2] + dz * c.r[3]
    local y = dx * c.u[1] + dy * c.u[2] + dz * c.u[3]
    return c.cx + x / z * c.focal, c.cy - y / z * c.focal, z
end

local function camPoint(c, p)
    local dx, dy, dz = p[1] - c.eye[1], p[2] - c.eye[2], p[3] - c.eye[3]
    return dx * c.r[1] + dy * c.r[2] + dz * c.r[3], dx * c.u[1] + dy * c.u[2] + dz * c.u[3],
        dx * c.f[1] + dy * c.f[2] + dz * c.f[3]
end

local function segment(c, a, b)
    local ax, ay, az = camPoint(c, a)
    local bx, by, bz = camPoint(c, b)
    if az < NEAR and bz < NEAR then return nil end
    if az < NEAR then
        local t = (NEAR - az) / (bz - az)
        ax, ay, az = ax + (bx - ax) * t, ay + (by - ay) * t, NEAR
    elseif bz < NEAR then
        local t = (NEAR - bz) / (az - bz)
        bx, by, bz = bx + (ax - bx) * t, by + (ay - by) * t, NEAR
    end
    return c.cx + ax / az * c.focal, c.cy - ay / az * c.focal, c.cx + bx / bz * c.focal, c.cy - by / bz * c.focal
end

function Core.lightDir(light)
    local el, az = light.el * RAD, light.az * RAD
    return { cos(el) * cos(az), cos(el) * sin(az), sin(el) }
end

local function worldVerts(obj, mesh)
    local m = Core.rotMatrix(obj.rot[1], obj.rot[2], obj.rot[3])
    local out = {}
    local sx, sy, sz = obj.scl[1], obj.scl[2], obj.scl[3]
    local lx, ly, lz = obj.loc[1], obj.loc[2], obj.loc[3]
    for i, p in ipairs(mesh.v) do
        local x, y, z = p[1] * sx, p[2] * sy, p[3] * sz
        out[i] = {
            m[1] * x + m[2] * y + m[3] * z + lx,
            m[4] * x + m[5] * y + m[6] * z + ly,
            m[7] * x + m[8] * y + m[9] * z + lz,
        }
    end
    return out
end
Core.worldVerts = worldVerts

---------------------------------------------------------------------------
-- Rendern
---------------------------------------------------------------------------
-- opts: mode = "solid" | "wire" | "render", selected = Objektindex oder nil, grid = bool
-- Rueckgabe: Liste der gezeichneten Dreiecke (hinten -> vorn) fuer die Auswahl per Tippen.
function Core.render(scene, canvas, vp, opts)
    opts = opts or {}
    local mode = opts.mode or scene.mode or "solid"
    local c = Core.camera(scene, vp)
    local thin = max(1, floor(c.focal / 800))

    -- Hintergrund
    if mode == "render" then
        local bands = 12
        for i = 0, bands - 1 do
            local t = i / (bands - 1)
            local y0 = vp.y + floor(vp.h * i / bands)
            local y1 = vp.y + floor(vp.h * (i + 1) / bands)
            canvas.rect(vp.x, y0, vp.w, y1 - y0, { floor(150 + 105 * t), floor(190 + 65 * t), floor(235 + 20 * t) })
        end
    else
        canvas.rect(vp.x, vp.y, vp.w, vp.h, { 255, 255, 255 })
    end

    -- Gitter und Achsen
    if opts.grid ~= false and mode ~= "render" then
        local N = 6
        local grid = { 205, 205, 205 }
        for i = -N, N do
            if i ~= 0 then
                local x0, y0, x1, y1 = segment(c, { i, -N, 0 }, { i, N, 0 })
                if x0 then drawLine(canvas, vp, x0, y0, x1, y1, thin, grid) end
                x0, y0, x1, y1 = segment(c, { -N, i, 0 }, { N, i, 0 })
                if x0 then drawLine(canvas, vp, x0, y0, x1, y1, thin, grid) end
            end
        end
        local x0, y0, x1, y1 = segment(c, { -N, 0, 0 }, { N, 0, 0 })
        if x0 then drawLine(canvas, vp, x0, y0, x1, y1, thin + 1, { 225, 80, 80 }) end
        x0, y0, x1, y1 = segment(c, { 0, -N, 0 }, { 0, N, 0 })
        if x0 then drawLine(canvas, vp, x0, y0, x1, y1, thin + 1, { 90, 190, 90 }) end
        x0, y0, x1, y1 = segment(c, { 0, 0, 0 }, { 0, 0, 3 })
        if x0 then drawLine(canvas, vp, x0, y0, x1, y1, thin + 1, { 80, 120, 230 }) end
    end

    local L = Core.lightDir(scene.light)
    local world = {}
    for i, obj in ipairs(scene.objs) do world[i] = worldVerts(obj, Core.mesh(obj.kind)) end

    -- Schatten (nur Render): Dreiecke entlang des Lichts auf den Boden projiziert
    if mode == "render" and L[3] > 0.12 then
        local shadow = { 168, 172, 180 }
        for i, obj in ipairs(scene.objs) do
            local mesh = Core.mesh(obj.kind)
            local wv, sp = world[i], {}
            for k, p in ipairs(wv) do
                local s = p[3] / L[3]
                sp[k] = { p[1] - L[1] * s, p[2] - L[2] * s, 0 }
            end
            for _, t in ipairs(mesh.f) do
                local a, b, cc = Core.project(c, sp[t[1]]), nil, nil
                local ax, ay = Core.project(c, sp[t[1]])
                local bx, by = Core.project(c, sp[t[2]])
                local cx, cy = Core.project(c, sp[t[3]])
                if ax and bx and cx then fillTri(canvas, vp, ax, ay, bx, by, cx, cy, shadow) end
            end
        end
    end

    -- Dreiecke sammeln
    local tris = {}
    for i, obj in ipairs(scene.objs) do
        local mesh = Core.mesh(obj.kind)
        local wv = world[i]
        local proj = {}
        for k, p in ipairs(wv) do
            local sx, sy, z = Core.project(c, p)
            proj[k] = sx and { sx, sy, z } or false
        end
        for ti, t in ipairs(mesh.f) do
            local pa, pb, pc = proj[t[1]], proj[t[2]], proj[t[3]]
            if pa and pb and pc then
                local a, b, cc = wv[t[1]], wv[t[2]], wv[t[3]]
                local n = vnorm(vcross(vsub(b, a), vsub(cc, a)))
                local cen = { (a[1] + b[1] + cc[1]) / 3, (a[2] + b[2] + cc[2]) / 3, (a[3] + b[3] + cc[3]) / 3 }
                local view = vnorm(vsub(c.eye, cen))
                local facing = vdot(n, view)
                if mesh.two_sided and facing < 0 then n = { -n[1], -n[2], -n[3] }; facing = -facing end
                if facing > 0 or mode == "wire" then
                    tris[#tris + 1] = {
                        obj = i, tri = ti, z = (pa[3] + pb[3] + pc[3]) / 3,
                        ax = pa[1], ay = pa[2], bx = pb[1], by = pb[2], cx = pc[1], cy = pc[2],
                        n = n, view = view, mesh = mesh,
                        t1 = t[1], t2 = t[2], t3 = t[3], proj = proj,
                    }
                end
            end
        end
    end
    table.sort(tris, function(p, q) return p.z > q.z end)

    local sel = opts.selected
    local function outline(tri, color, thick)
        local flags = tri.mesh.tfe[tri.tri]
        local pa, pb, pc = tri.proj[tri.t1], tri.proj[tri.t2], tri.proj[tri.t3]
        if flags[1] then drawLine(canvas, vp, pa[1], pa[2], pb[1], pb[2], thick, color) end
        if flags[2] then drawLine(canvas, vp, pb[1], pb[2], pc[1], pc[2], thick, color) end
        if flags[3] then drawLine(canvas, vp, pc[1], pc[2], pa[1], pa[2], thick, color) end
    end

    if mode == "wire" then
        for _, tri in ipairs(tris) do
            if sel == tri.obj then outline(tri, { 240, 110, 0 }, thin + 2) else outline(tri, { 50, 50, 55 }, thin) end
        end
        return tris
    end

    local light = scene.light
    for _, tri in ipairs(tris) do
        local obj = scene.objs[tri.obj]
        local k = light.ambient + (1 - light.ambient) * max(0, vdot(tri.n, L)) * light.strength
        if obj.mat == "emit" then k = 1 end
        local r, g, b = obj.color[1] * k, obj.color[2] * k, obj.color[3] * k
        if obj.mat == "glossy" then
            local h = vnorm({ L[1] + tri.view[1], L[2] + tri.view[2], L[3] + tri.view[3] })
            local s = max(0, vdot(tri.n, h)) ^ 28 * 190 * light.strength
            r, g, b = r + s, g + s, b + s
        end
        local color = quant({ clamp(r, 0, 255), clamp(g, 0, 255), clamp(b, 0, 255) })
        fillTri(canvas, vp, tri.ax, tri.ay, tri.bx, tri.by, tri.cx, tri.cy, color)
        if mode == "solid" then
            if sel == tri.obj then outline(tri, { 240, 110, 0 }, thin + 2) else outline(tri, { 40, 40, 45 }, thin) end
        end
    end
    return tris
end

--- Welches Objekt liegt an Bildschirmpunkt (px, py)? Das vorderste Dreieck gewinnt.
function Core.pick(tris, px, py)
    if not tris then return nil end
    for i = #tris, 1, -1 do
        local t = tris[i]
        local d = (t.by - t.cy) * (t.ax - t.cx) + (t.cx - t.bx) * (t.ay - t.cy)
        if abs(d) > 1e-6 then
            local l1 = ((t.by - t.cy) * (px - t.cx) + (t.cx - t.bx) * (py - t.cy)) / d
            local l2 = ((t.cy - t.ay) * (px - t.cx) + (t.ax - t.cx) * (py - t.cy)) / d
            if l1 >= 0 and l2 >= 0 and l1 + l2 <= 1 then return t.obj end
        end
    end
    return nil
end

return Core
