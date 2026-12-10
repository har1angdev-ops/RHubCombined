--!nolint
-- RHub + RayfieldLoader combined, 0.2.0
-- Single-file version: paste this whole thing into one script and run it.
-- (RHub.lua and RayfieldLoader.lua also exist separately if you prefer two files.)
--
-- ===== RHub core =====
-- Feature logic only. No UI library dependency: a UI binds through Hub.BuildUI(adapter).
-- Without any UI, drive everything from code:
--   getgenv().__RHUB.Set("aim_assist", true)
--   getgenv().__RHUB.Hooks.ApplyLoadout = function(slot) ... end  -- see "Hooks" below

local env = (getgenv and getgenv()) or _G
if env.__RHUB and env.__RHUB.Unload then
	pcall(env.__RHUB.Unload)
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Lighting = game:GetService("Lighting")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")
local CoreGui = game:GetService("CoreGui")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
local guiParent = (gethui and gethui()) or CoreGui

local function getCamera()
	return Workspace.CurrentCamera
end

----------------------------------------------------------------------
-- Core: flags, specs, connections
----------------------------------------------------------------------

local Hub = {
	Version = "0.2.0",
	Flags = {},
	Specs = {},
	-- Tabs built automatically from Specs by Hub.BuildUI. Settings and Update Logs
	-- are built by the UI loader directly (they need the window handle), not from here.
	TabOrder = { "Combat", "Visual", "World", "Misc" },
	Changelog = {
		{
			version = "0.2.0",
			date = "2026-12-10",
			notes = {
				"Rayfield Gen2 UI binding (RayfieldLoader.lua).",
				"Combat: aimbot and silent aim (both radius-based), triggerbot with delay and distance, a configurable ragebot (priority, multi-target, ignore-walls, fire rate), and a void hide/attack module with 10 named timing presets.",
				"Visual: 20-option player ESP (box, skeleton, health, name, distance, tool, tracers, offscreen arrows, chams, view cone, velocity, team color / custom color) and camera FOV.",
				"World: fullbright, no fog, clock lock, gravity.",
				"Misc: speed, jump, infinite jump, noclip, fly, anti-AFK, aspect ratio lock, auto loadout / queue / rejoin hooks.",
			},
		},
	},
	-- Game-specific integration points. These games differ too much to guess at: wire
	-- them to your target game's actual remotes. Left unset, they just warn once.
	Hooks = {},
}

local warnedHooks = {}
local function callHook(name, ...)
	local fn = Hub.Hooks[name]
	if type(fn) == "function" then
		local ok, err = pcall(fn, ...)
		if not ok then
			warn("[RHub] Hooks." .. name .. " errored: " .. tostring(err))
		end
		return
	end
	if not warnedHooks[name] then
		warnedHooks[name] = true
		warn("[RHub] Hooks." .. name .. " is not set. This needs your game's own remote/API; "
			.. "set getgenv().__RHUB.Hooks." .. name .. " = function(...) ... end.")
	end
end

local connections = {}
local cleanups = {}
local specByFlag = {}

local function connect(signal, fn)
	local c = signal:Connect(fn)
	table.insert(connections, c)
	return c
end

local function onCleanup(fn)
	table.insert(cleanups, fn)
end

local function register(tab, spec)
	spec.tab = tab
	table.insert(Hub.Specs, spec)
	if spec.flag then
		Hub.Flags[spec.flag] = spec.default
		specByFlag[spec.flag] = spec
	end
end

function Hub.Set(flag, value)
	local spec = specByFlag[flag]
	if not spec then
		return false
	end
	if spec.type == "toggle" then
		value = value and true or false
	elseif spec.type == "slider" then
		value = math.clamp(tonumber(value) or spec.default, spec.min, spec.max)
	end
	Hub.Flags[flag] = value
	if spec.onChange then
		local ok, err = pcall(spec.onChange, value)
		if not ok then
			warn("[RHub] handler for '" .. flag .. "' failed: " .. tostring(err))
		end
	end
	return true
end

local Flags = Hub.Flags

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------

local function getHumanoid()
	local char = LocalPlayer.Character
	return char and char:FindFirstChildOfClass("Humanoid")
end

local function getParts(player)
	local char = player.Character
	if not char then
		return nil
	end
	local hum = char:FindFirstChildOfClass("Humanoid")
	local root = char:FindFirstChild("HumanoidRootPart")
	if not hum or not root or hum.Health <= 0 then
		return nil
	end
	return char, hum, root
end

local function isEnemy(player)
	if not Flags.team_check then
		return true
	end
	if player.Team == nil or LocalPlayer.Team == nil then
		return true
	end
	return player.Team ~= LocalPlayer.Team
end

local function isFiniteVector(v)
	return v.X == v.X and v.Y == v.Y and v.Z == v.Z
		and math.abs(v.X) < 1e7 and math.abs(v.Y) < 1e7 and math.abs(v.Z) < 1e7
end

local function toKeyCode(name)
	return (Enum.KeyCode :: any)[name] or Enum.KeyCode.Unknown
end

-- Remember an overridden property's original value; restore it on toggle-off/unload.
local originals = setmetatable({}, { __mode = "k" })

local function overrideProp(obj, prop, value)
	originals[obj] = originals[obj] or {}
	if originals[obj][prop] == nil then
		originals[obj][prop] = obj[prop]
	end
	obj[prop] = value
end

local function restoreProp(obj, prop)
	local saved = originals[obj]
	if obj and saved and saved[prop] ~= nil then
		obj[prop] = saved[prop]
		saved[prop] = nil
	end
end

local function isVisible(camera, targetPart, targetChar)
	local ignore = { targetChar }
	if LocalPlayer.Character then
		table.insert(ignore, LocalPlayer.Character)
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = ignore
	local origin = camera.CFrame.Position
	return Workspace:Raycast(origin, targetPart.Position - origin, params) == nil
end

-- Screen-space target search: closest enemy part to `center` within `radiusPx`.
local function findScreenTarget(camera, center, partName, radiusPx, wallCheck)
	local best, bestDist
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer and isEnemy(player) then
			local char = getParts(player)
			if char then
				local part = char:FindFirstChild(partName) or char:FindFirstChild("HumanoidRootPart")
				if part and isFiniteVector(part.Position) then
					local screen, onScreen = camera:WorldToViewportPoint(part.Position)
					if onScreen then
						local dist = (Vector2.new(screen.X, screen.Y) - center).Magnitude
						if dist <= radiusPx and (not bestDist or dist < bestDist) then
							if not wallCheck or isVisible(camera, part, char) then
								best, bestDist = part, dist
							end
						end
					end
				end
			end
		end
	end
	return best
end

-- World-space target search for the ragebot: every enemy root within `radiusStuds`,
-- sorted by `priority` ("Closest" | "Lowest Health" | "Random").
local function findWorldTargets(radiusStuds, priority, wallCheck, partName)
	local camera = getCamera()
	local myRoot = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
	if not myRoot then
		return {}
	end
	local list = {}
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer and isEnemy(player) then
			local char, hum, root = getParts(player)
			if char and isFiniteVector(root.Position) then
				local dist = (root.Position - myRoot.Position).Magnitude
				if dist <= radiusStuds then
					local part = char:FindFirstChild(partName) or root
					if not wallCheck or isVisible(camera, part, char) then
						table.insert(list, { part = part, char = char, hum = hum, dist = dist })
					end
				end
			end
		end
	end
	if priority == "Lowest Health" then
		table.sort(list, function(a, b) return a.hum.Health < b.hum.Health end)
	elseif priority == "Random" then
		for i = #list, 2, -1 do
			local j = math.random(i)
			list[i], list[j] = list[j], list[i]
		end
	else -- "Closest"
		table.sort(list, function(a, b) return a.dist < b.dist end)
	end
	return list
end

----------------------------------------------------------------------
-- Specs: Combat — Aimbot / Silent aim / Triggerbot / Ragebot / Void
----------------------------------------------------------------------

register("Combat", { type = "toggle", name = "Aimbot (hold right mouse)", flag = "aim_assist", default = false })
register("Combat", { type = "slider", name = "Aimbot radius (px)", flag = "aim_radius", default = 120, min = 10, max = 400, increment = 1 })
register("Combat", { type = "slider", name = "Aimbot smoothing, 1 = instant (uncalibrated)", flag = "aim_smooth", default = 8, min = 1, max = 30, increment = 1 })
register("Combat", { type = "dropdown", name = "Aimbot part", flag = "aim_part", default = "Head", options = { "Head", "HumanoidRootPart" } })
register("Combat", { type = "toggle", name = "Show aimbot radius", flag = "show_fov", default = false })

register("Combat", {
	type = "toggle", name = "Silent aim (press key to fire)", flag = "silent_aim", default = false,
})
register("Combat", { type = "slider", name = "Silent aim radius (px)", flag = "silent_radius", default = 100, min = 10, max = 400, increment = 1 })
register("Combat", { type = "keybind", name = "Silent aim key", flag = "silent_key", default = "Q" })
register("Combat", { type = "dropdown", name = "Silent aim part", flag = "silent_part", default = "Head", options = { "Head", "HumanoidRootPart" } })

register("Combat", { type = "toggle", name = "Triggerbot (needs executor mouse1click)", flag = "trigger_bot", default = false })
register("Combat", { type = "slider", name = "Triggerbot delay (ms)", flag = "trigger_delay", default = 80, min = 0, max = 500, increment = 5 })
register("Combat", { type = "slider", name = "Triggerbot max distance (studs)", flag = "trigger_distance", default = 30, min = 2, max = 200, increment = 1 })

register("Combat", { type = "toggle", name = "Ragebot", flag = "rage_bot", default = false })
register("Combat", { type = "slider", name = "Ragebot radius (studs)", flag = "rage_radius", default = 25, min = 2, max = 300, increment = 1 })
register("Combat", { type = "dropdown", name = "Ragebot target priority", flag = "rage_priority", default = "Closest", options = { "Closest", "Lowest Health", "Random" } })
register("Combat", { type = "dropdown", name = "Ragebot part", flag = "rage_part", default = "Head", options = { "Head", "HumanoidRootPart" } })
register("Combat", { type = "toggle", name = "Ragebot ignore walls", flag = "rage_ignore_walls", default = true })
register("Combat", { type = "toggle", name = "Ragebot hit multiple targets in radius", flag = "rage_multi", default = false })
register("Combat", { type = "slider", name = "Ragebot fire interval (ms, uncalibrated)", flag = "rage_fire_rate", default = 120, min = 20, max = 1000, increment = 10 })
register("Combat", { type = "toggle", name = "Ragebot auto re-target", flag = "rage_auto_retarget", default = true })

register("Combat", { type = "toggle", name = "Ignore teammates (applies to all of the above)", flag = "team_check", default = true })
register("Combat", { type = "toggle", name = "Wall check (aimbot / silent aim)", flag = "wall_check", default = true })

-- Void: teleports the root part away ("hide") or does a timed dip-and-strike cycle
-- ("attack"). This only does anything in a game whose server trusts the client's
-- HumanoidRootPart CFrame with no distance/teleport validation — most games with a
-- real anti-cheat will reject or rubber-band this. The ten patterns are one routine
-- with different timings, not ten separate verified exploits; tune the sliders per game.
register("Combat", { type = "toggle", name = "Void hide", flag = "void_hide", default = false })
register("Combat", { type = "slider", name = "Void depth (studs below spawn)", flag = "void_depth", default = 500, min = 100, max = 5000, increment = 50 })
register("Combat", { type = "toggle", name = "Void auto attack (loops while on)", flag = "void_attack", default = false })
register("Combat", {
	type = "dropdown", name = "Void attack pattern (uncalibrated timings)", flag = "void_pattern", default = "Quick Dip",
	options = { "Quick Dip", "Peek Strike", "Double Tap", "Ghost Swing", "Phase Hit",
		"Blink Strike", "Submarine", "Ambush", "Rapid Surface", "Full Cycle" },
})
register("Combat", { type = "slider", name = "Void surface time (ms)", flag = "void_surface_ms", default = 150, min = 20, max = 1000, increment = 10 })
register("Combat", { type = "slider", name = "Void return delay (ms)", flag = "void_return_ms", default = 100, min = 0, max = 1000, increment = 10 })
register("Combat", { type = "slider", name = "Void strike radius (studs)", flag = "void_radius", default = 15, min = 2, max = 100, increment = 1 })
register("Combat", { type = "keybind", name = "Void manual strike key", flag = "void_key", default = "V" })

----------------------------------------------------------------------
-- Specs: Visual — camera FOV + 20-option ESP
----------------------------------------------------------------------

register("Visual", {
	type = "toggle", name = "Custom camera FOV", flag = "fov_on", default = false,
	onChange = function(on)
		local cam = getCamera()
		if on then
			originals[cam] = originals[cam] or {}
			originals[cam].FieldOfView = cam.FieldOfView
		else
			restoreProp(cam, "FieldOfView")
		end
	end,
})
register("Visual", { type = "slider", name = "Camera FOV", flag = "fov_value", default = 70, min = 30, max = 120, increment = 1 })

-- 20 independently togglable ESP options, feeding one render routine (see updateEsp).
register("Visual", { type = "toggle", name = "ESP enabled", flag = "esp_enabled", default = false })                         -- 1
register("Visual", { type = "toggle", name = "Box", flag = "esp_box", default = true })                                     -- 2
register("Visual", { type = "dropdown", name = "Box style", flag = "esp_box_style", default = "Corner", options = { "Corner", "Full" } }) -- 3
register("Visual", { type = "toggle", name = "Skeleton", flag = "esp_skeleton", default = false })                          -- 4
register("Visual", { type = "toggle", name = "Health bar", flag = "esp_health_bar", default = true })                       -- 5
register("Visual", { type = "toggle", name = "Health text", flag = "esp_health_text", default = true })                     -- 6
register("Visual", { type = "toggle", name = "Name", flag = "esp_name", default = true })                                   -- 7
register("Visual", { type = "toggle", name = "Distance", flag = "esp_distance", default = true })                          -- 8
register("Visual", { type = "toggle", name = "Held tool name", flag = "esp_tool", default = false })                        -- 9
register("Visual", { type = "toggle", name = "Tracers", flag = "esp_tracer", default = false })                             -- 10
register("Visual", { type = "dropdown", name = "Tracer origin", flag = "esp_tracer_origin", default = "Bottom", options = { "Bottom", "Center", "Mouse" } }) -- 11
register("Visual", { type = "toggle", name = "Off-screen arrows", flag = "esp_offscreen", default = false })                -- 12
register("Visual", { type = "toggle", name = "Chams", flag = "esp_chams", default = false })                                -- 13
register("Visual", { type = "dropdown", name = "Chams mode", flag = "esp_chams_mode", default = "Outline", options = { "Fill", "Outline", "Both" } }) -- 14
register("Visual", { type = "toggle", name = "View cone", flag = "esp_view_cone", default = false })                        -- 15
register("Visual", { type = "toggle", name = "Velocity arrow", flag = "esp_velocity", default = false })                    -- 16
register("Visual", { type = "toggle", name = "Use team color", flag = "esp_team_color", default = true })                   -- 17
register("Visual", { type = "colorpicker", name = "ESP color (when not team color)", flag = "esp_color", default = Color3.fromRGB(255, 70, 70) }) -- 18
register("Visual", { type = "toggle", name = "Hide teammates", flag = "esp_team_only", default = false })                   -- 19
register("Visual", { type = "slider", name = "ESP max distance (studs)", flag = "esp_max_distance", default = 1000, min = 50, max = 3000, increment = 10 }) -- 20

----------------------------------------------------------------------
-- Specs: World
----------------------------------------------------------------------

local lightingKeys = {
	fullbright = { "Brightness", "GlobalShadows", "Ambient", "OutdoorAmbient" },
	no_fog = { "FogStart", "FogEnd" },
	time_lock = { "ClockTime" },
}
local lightingSaved = {}

local function lightingToggle(flag)
	return function(on)
		for _, key in ipairs(lightingKeys[flag]) do
			if on then
				lightingSaved[key] = Lighting[key]
			elseif lightingSaved[key] ~= nil then
				Lighting[key] = lightingSaved[key]
				lightingSaved[key] = nil
			end
		end
	end
end

local savedGravity

register("World", { type = "toggle", name = "Fullbright", flag = "fullbright", default = false, onChange = lightingToggle("fullbright") })
register("World", { type = "toggle", name = "No fog", flag = "no_fog", default = false, onChange = lightingToggle("no_fog") })
register("World", { type = "toggle", name = "Lock time of day", flag = "time_lock", default = false, onChange = lightingToggle("time_lock") })
register("World", { type = "slider", name = "Clock time (hours)", flag = "time_value", default = 14, min = 0, max = 24, increment = 0.5 })
register("World", {
	type = "toggle", name = "Custom gravity", flag = "gravity_on", default = false,
	onChange = function(on)
		if on then
			savedGravity = Workspace.Gravity
		elseif savedGravity then
			Workspace.Gravity = savedGravity
			savedGravity = nil
		end
	end,
})
register("World", { type = "slider", name = "Gravity", flag = "gravity_value", default = 196.2, min = 0, max = 400, increment = 1 })

----------------------------------------------------------------------
-- Specs: Misc
----------------------------------------------------------------------

local noclipParts = {}
local flyActive = false

local function stopFly()
	if not flyActive then
		return
	end
	flyActive = false
	local hum = getHumanoid()
	if hum then
		hum.PlatformStand = false
	end
	local char = LocalPlayer.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if root then
		root.AssemblyLinearVelocity = Vector3.zero
	end
end

register("Misc", {
	type = "toggle", name = "Walk speed", flag = "speed_on", default = false,
	onChange = function(on)
		if not on then
			local hum = getHumanoid()
			if hum then
				restoreProp(hum, "WalkSpeed")
			end
		end
	end,
})
register("Misc", { type = "slider", name = "Walk speed value", flag = "speed_value", default = 32, min = 1, max = 200, increment = 1 })
register("Misc", {
	type = "toggle", name = "Jump power", flag = "jump_on", default = false,
	onChange = function(on)
		if not on then
			local hum = getHumanoid()
			if hum then
				restoreProp(hum, "JumpPower")
				restoreProp(hum, "JumpHeight")
			end
		end
	end,
})
register("Misc", { type = "slider", name = "Jump power value (50 = default)", flag = "jump_value", default = 80, min = 10, max = 300, increment = 1 })
register("Misc", { type = "toggle", name = "Infinite jump", flag = "infinite_jump", default = false })
register("Misc", {
	type = "toggle", name = "Noclip", flag = "noclip", default = false,
	onChange = function(on)
		if not on then
			for part in pairs(noclipParts) do
				if part.Parent then
					part.CanCollide = true
				end
				noclipParts[part] = nil
			end
		end
	end,
})
register("Misc", {
	type = "toggle", name = "Fly (WASD, Space, Shift)", flag = "fly_on", default = false,
	onChange = function(on)
		if not on then
			stopFly()
		end
	end,
})
register("Misc", { type = "slider", name = "Fly speed", flag = "fly_speed", default = 60, min = 10, max = 300, increment = 5 })
register("Misc", { type = "toggle", name = "Anti-AFK", flag = "anti_afk", default = false })
register("Misc", {
	type = "button", name = "Rejoin now (new server)",
	onClick = function()
		TeleportService:Teleport(game.PlaceId, LocalPlayer)
	end,
})

-- Aspect ratio lock: draws black bars to simulate a narrower/wider viewport. This is
-- a visual letterbox, not an actual render-resolution change — Roblox gives scripts
-- no API to change the real output aspect ratio.
register("Misc", { type = "toggle", name = "Lock aspect ratio", flag = "aspect_on", default = false })
register("Misc", { type = "dropdown", name = "Aspect ratio", flag = "aspect_ratio", default = "16:9", options = { "16:9", "4:3", "21:9", "32:9", "Custom" } })
register("Misc", { type = "slider", name = "Custom ratio (width / height)", flag = "aspect_custom", default = 1.78, min = 1.0, max = 3.2, increment = 0.01 })

-- Generic hook points: these fire on schedule/trigger, but ApplyLoadout and Queue do
-- nothing by themselves until you set Hub.Hooks to call your game's real remotes.
register("Misc", { type = "toggle", name = "Auto loadout on spawn", flag = "auto_loadout", default = false })
register("Misc", { type = "slider", name = "Loadout slot", flag = "loadout_slot", default = 1, min = 1, max = 9, increment = 1 })
register("Misc", { type = "toggle", name = "Auto queue (periodic, needs Hooks.Queue)", flag = "auto_queue", default = false })
register("Misc", { type = "slider", name = "Queue check interval (s)", flag = "queue_interval", default = 5, min = 1, max = 60, increment = 1 })
register("Misc", { type = "toggle", name = "Auto rejoin on death", flag = "auto_rejoin_death", default = false })
register("Misc", { type = "slider", name = "Rejoin delay after death (s)", flag = "rejoin_delay", default = 3, min = 0, max = 30, increment = 1 })
register("Misc", { type = "toggle", name = "Auto rejoin on teleport failure", flag = "auto_rejoin_fail", default = true })

-- Game-specific: Rivals cosmetic unlock-all, from the script you gave me. See
-- Hub.RunRivalsUnlockAll below for exactly what it does and what it doesn't.
register("Misc", {
	type = "toggle", name = "Unlock all cosmetics (Rivals only, one-way, client-side)", flag = "rivals_unlock_all", default = false,
	onChange = function(on)
		if on then
			Hub.RunRivalsUnlockAll()
		end
	end,
})

----------------------------------------------------------------------
-- Overlay root + FOV circle + aspect-ratio letterbox
----------------------------------------------------------------------

local overlay = Instance.new("ScreenGui")
overlay.Name = "RHubOverlay"
overlay.IgnoreGuiInset = true
overlay.ResetOnSpawn = false
overlay.DisplayOrder = 10
overlay.Parent = guiParent

local fovCircle = Instance.new("Frame")
fovCircle.AnchorPoint = Vector2.new(0.5, 0.5)
fovCircle.BackgroundTransparency = 1
fovCircle.Visible = false
fovCircle.Parent = overlay
local fovCorner = Instance.new("UICorner")
fovCorner.CornerRadius = UDim.new(1, 0)
fovCorner.Parent = fovCircle
local fovStroke = Instance.new("UIStroke")
fovStroke.Thickness = 1
fovStroke.Color = Color3.new(1, 1, 1)
fovStroke.Parent = fovCircle

local letterbox = {}
for _, side in ipairs({ "Top", "Bottom", "Left", "Right" }) do
	local bar = Instance.new("Frame")
	bar.Name = "Bar" .. side
	bar.BackgroundColor3 = Color3.new(0, 0, 0)
	bar.BorderSizePixel = 0
	bar.Visible = false
	bar.ZIndex = 100
	bar.Parent = overlay
	letterbox[side] = bar
end

local ASPECT_RATIOS = { ["16:9"] = 16 / 9, ["4:3"] = 4 / 3, ["21:9"] = 21 / 9, ["32:9"] = 32 / 9 }

local function updateAspect()
	local on = Flags.aspect_on
	for _, bar in pairs(letterbox) do
		bar.Visible = false
	end
	if not on then
		return
	end
	local camera = getCamera()
	local vp = camera.ViewportSize
	if vp.X <= 0 or vp.Y <= 0 then
		return
	end
	local target = ASPECT_RATIOS[Flags.aspect_ratio] or Flags.aspect_custom
	local current = vp.X / vp.Y
	if target > current then
		-- Wider than the screen: bars on top and bottom.
		local barHeight = math.max(0, (vp.Y - vp.X / target) / 2)
		letterbox.Top.Size = UDim2.fromOffset(vp.X, barHeight)
		letterbox.Top.Position = UDim2.fromOffset(0, 0)
		letterbox.Bottom.Size = UDim2.fromOffset(vp.X, barHeight)
		letterbox.Bottom.Position = UDim2.fromOffset(0, vp.Y - barHeight)
		letterbox.Top.Visible = true
		letterbox.Bottom.Visible = true
	else
		-- Narrower than the screen: bars on left and right.
		local barWidth = math.max(0, (vp.X - vp.Y * target) / 2)
		letterbox.Left.Size = UDim2.fromOffset(barWidth, vp.Y)
		letterbox.Left.Position = UDim2.fromOffset(0, 0)
		letterbox.Right.Size = UDim2.fromOffset(barWidth, vp.Y)
		letterbox.Right.Position = UDim2.fromOffset(vp.X - barWidth, 0)
		letterbox.Left.Visible = true
		letterbox.Right.Visible = true
	end
end

----------------------------------------------------------------------
-- Combat logic: aimbot, silent aim, triggerbot
----------------------------------------------------------------------

local RENDER_NAME = "RHubCamera"

local function performSilentAim()
	local camera = getCamera()
	local mouse = UserInputService:GetMouseLocation()
	local target = findScreenTarget(camera, mouse, Flags.silent_part, Flags.silent_radius, Flags.wall_check)
	if not target then
		return
	end
	local original = camera.CFrame
	camera.CFrame = CFrame.lookAt(camera.CFrame.Position, target.Position)
	if mouse1click then
		pcall(mouse1click)
	end
	task.defer(function()
		camera.CFrame = original
	end)
end

connect(UserInputService.InputBegan, function(input, processed)
	if processed or UserInputService:GetFocusedTextBox() then
		return
	end
	if Flags.silent_aim and input.KeyCode == toKeyCode(Flags.silent_key) then
		performSilentAim()
	end
	if input.KeyCode == toKeyCode(Flags.void_key) then
		Hub.VoidStrikeOnce()
	end
end)

local lastTrigger = 0

local function updateTriggerbot(camera, mouse)
	if not Flags.trigger_bot or not mouse1click then
		return
	end
	if UserInputService:GetFocusedTextBox() then
		return
	end
	if (os.clock() - lastTrigger) * 1000 < Flags.trigger_delay then
		return
	end
	local ignore = {}
	if LocalPlayer.Character then
		table.insert(ignore, LocalPlayer.Character)
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = ignore
	local ray = camera:ViewportPointToRay(mouse.X, mouse.Y)
	local hit = Workspace:Raycast(ray.Origin, ray.Direction * 1000, params)
	if not hit then
		return
	end
	local model = hit.Instance:FindFirstAncestorOfClass("Model")
	local player = model and Players:GetPlayerFromCharacter(model)
	if not player or player == LocalPlayer or not isEnemy(player) then
		return
	end
	local myRoot = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
	if not myRoot or (hit.Position - myRoot.Position).Magnitude > Flags.trigger_distance then
		return
	end
	if getParts(player) then
		lastTrigger = os.clock()
		mouse1click()
	end
end

local lastRageFire = 0

local function updateRagebot()
	if not Flags.rage_bot then
		return
	end
	local now = os.clock()
	if (now - lastRageFire) * 1000 < Flags.rage_fire_rate then
		return
	end
	local targets = findWorldTargets(Flags.rage_radius, Flags.rage_priority, not Flags.rage_ignore_walls, Flags.rage_part)
	if #targets == 0 then
		return
	end
	if not Flags.rage_auto_retarget then
		targets = { targets[1] }
	elseif not Flags.rage_multi then
		targets = { targets[1] }
	end
	local camera = getCamera()
	local original = camera.CFrame
	for _, t in ipairs(targets) do
		camera.CFrame = CFrame.lookAt(camera.CFrame.Position, t.part.Position)
		if mouse1click then
			pcall(mouse1click)
		end
	end
	camera.CFrame = original
	lastRageFire = now
end

RunService:BindToRenderStep(RENDER_NAME, Enum.RenderPriority.Camera.Value + 1, function(dt)
	local camera = getCamera()
	if not camera then
		return
	end
	local mouse = UserInputService:GetMouseLocation()

	fovCircle.Visible = Flags.show_fov
	if Flags.show_fov then
		fovCircle.Size = UDim2.fromOffset(Flags.aim_radius * 2, Flags.aim_radius * 2)
		fovCircle.Position = UDim2.fromOffset(mouse.X, mouse.Y)
	end

	if Flags.fov_on then
		camera.FieldOfView = Flags.fov_value
	end

	if Flags.aim_assist
		and UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
		and not UserInputService:GetFocusedTextBox()
	then
		local target = findScreenTarget(camera, mouse, Flags.aim_part, Flags.aim_radius, Flags.wall_check)
		if target then
			local alpha = 1 - (1 - 1 / math.max(1, Flags.aim_smooth)) ^ (dt * 60)
			local origin = camera.CFrame.Position
			camera.CFrame = camera.CFrame:Lerp(CFrame.lookAt(origin, target.Position), math.clamp(alpha, 0, 1))
		end
	end

	updateTriggerbot(camera, mouse)
	updateRagebot()
	updateAspect()
end)
onCleanup(function()
	RunService:UnbindFromRenderStep(RENDER_NAME)
end)

----------------------------------------------------------------------
-- Void: hide and timed dip-and-strike cycles
----------------------------------------------------------------------

local VOID_PRESETS = {
	["Quick Dip"]    = { surfaceMs = 120, returnMs = 80,  repeatCount = 1 },
	["Peek Strike"]  = { surfaceMs = 200, returnMs = 150, repeatCount = 1 },
	["Double Tap"]   = { surfaceMs = 150, returnMs = 100, repeatCount = 2 },
	["Ghost Swing"]  = { surfaceMs = 90,  returnMs = 60,  repeatCount = 1 },
	["Phase Hit"]    = { surfaceMs = 180, returnMs = 120, repeatCount = 1 },
	["Blink Strike"] = { surfaceMs = 60,  returnMs = 40,  repeatCount = 1 },
	["Submarine"]    = { surfaceMs = 250, returnMs = 200, repeatCount = 1 },
	["Ambush"]       = { surfaceMs = 130, returnMs = 90,  repeatCount = 1 },
	["Rapid Surface"]= { surfaceMs = 80,  returnMs = 50,  repeatCount = 3 },
	["Full Cycle"]   = { surfaceMs = 300, returnMs = 250, repeatCount = 1 },
}

local voidSavedCFrame
local voidBusy = false

local function voidDepthCFrame()
	local root = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
	if not root then
		return nil
	end
	return root.CFrame - Vector3.new(0, Flags.void_depth, 0)
end

specByFlag.void_hide.onChange = function(on)
	local root = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
	if not root then
		return
	end
	if on then
		voidSavedCFrame = root.CFrame
		local depthCF = voidDepthCFrame()
		if depthCF then
			root.CFrame = depthCF
		end
	elseif voidSavedCFrame then
		root.CFrame = voidSavedCFrame
		voidSavedCFrame = nil
	end
end

-- One strike cycle: surface near the best ragebot-style target (or in place if none),
-- wait, attempt an attack via Hooks.VoidStrike (defaults to mouse1click), then return
-- to the void depth (if void_hide is on) or back to where it started.
local function voidCycleOnce()
	if voidBusy then
		return
	end
	local root = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
	if not root then
		return
	end
	local preset = VOID_PRESETS[Flags.void_pattern] or VOID_PRESETS["Quick Dip"]
	voidBusy = true
	local startCF = root.CFrame
	for _ = 1, preset.repeatCount do
		local targets = findWorldTargets(Flags.void_radius, "Closest", true, "HumanoidRootPart")
		local surfaceCF = startCF
		if #targets > 0 then
			surfaceCF = CFrame.new(targets[1].part.Position - targets[1].part.CFrame.LookVector * 4)
		end
		root.CFrame = surfaceCF
		task.wait(Flags.void_surface_ms / 1000)
		if Hub.Hooks.VoidStrike then
			callHook("VoidStrike", targets[1] and targets[1].char)
		elseif mouse1click then
			pcall(mouse1click)
		end
		task.wait(Flags.void_return_ms / 1000)
		local depthCF = Flags.void_hide and voidDepthCFrame() or startCF
		if root.Parent then
			root.CFrame = depthCF or startCF
		end
	end
	voidBusy = false
end

function Hub.VoidStrikeOnce()
	task.spawn(voidCycleOnce)
end

connect(RunService.Heartbeat, function()
	if Flags.void_attack and not voidBusy then
		task.spawn(voidCycleOnce)
	end
end)

----------------------------------------------------------------------
-- Visual logic: 20-option ESP
----------------------------------------------------------------------

local espFolder = Instance.new("Folder")
espFolder.Name = "RHubESP"
espFolder.Parent = guiParent

local R15_BONES = {
	{ "Head", "UpperTorso" }, { "UpperTorso", "LowerTorso" },
	{ "UpperTorso", "LeftUpperArm" }, { "LeftUpperArm", "LeftLowerArm" }, { "LeftLowerArm", "LeftHand" },
	{ "UpperTorso", "RightUpperArm" }, { "RightUpperArm", "RightLowerArm" }, { "RightLowerArm", "RightHand" },
	{ "LowerTorso", "LeftUpperLeg" }, { "LeftUpperLeg", "LeftLowerLeg" }, { "LeftLowerLeg", "LeftFoot" },
	{ "LowerTorso", "RightUpperLeg" }, { "RightUpperLeg", "RightLowerLeg" }, { "RightLowerLeg", "RightFoot" },
}
local R6_BONES = {
	{ "Head", "Torso" }, { "Torso", "Left Arm" }, { "Torso", "Right Arm" },
	{ "Torso", "Left Leg" }, { "Torso", "Right Leg" },
}

local espEntries = {}

local function newLine(parent)
	local f = Instance.new("Frame")
	f.BorderSizePixel = 0
	f.AnchorPoint = Vector2.new(0.5, 0.5)
	f.ZIndex = 5
	f.Parent = parent
	return f
end

local function setLine(pool, folder, key, p1, p2, color, thickness)
	local line = pool[key]
	if not line then
		line = newLine(folder)
		pool[key] = line
	end
	local delta = p2 - p1
	local length = delta.Magnitude
	if length < 0.5 then
		line.Visible = false
		return
	end
	line.Visible = true
	line.Size = UDim2.fromOffset(length, thickness)
	line.Position = UDim2.fromOffset((p1.X + p2.X) / 2, (p1.Y + p2.Y) / 2)
	line.Rotation = math.deg(math.atan2(delta.Y, delta.X))
	line.BackgroundColor3 = color
end

local function hideAllLines(pool)
	for _, line in pairs(pool) do
		line.Visible = false
	end
end

local function clearEsp(player)
	local entry = espEntries[player]
	if entry then
		entry.highlight:Destroy()
		entry.billboard:Destroy()
		entry.linesFolder:Destroy()
		espEntries[player] = nil
	end
end

local function buildEsp(player, char)
	local head = char:FindFirstChild("Head") or char:FindFirstChild("HumanoidRootPart")
	if not head then
		return nil
	end
	local highlight = Instance.new("Highlight")
	highlight.Adornee = char
	highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	highlight.Parent = espFolder

	local billboard = Instance.new("BillboardGui")
	billboard.Adornee = head
	billboard.AlwaysOnTop = true
	billboard.Size = UDim2.fromOffset(220, 56)
	billboard.StudsOffset = Vector3.new(0, 2.6, 0)
	billboard.Parent = espFolder

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	layout.Parent = billboard

	local function makeLabel(order)
		local l = Instance.new("TextLabel")
		l.BackgroundTransparency = 1
		l.Size = UDim2.new(1, 0, 0, 14)
		l.Font = Enum.Font.GothamBold
		l.TextSize = 13
		l.TextStrokeTransparency = 0.4
		l.LayoutOrder = order
		l.Parent = billboard
		return l
	end

	local nameLabel = makeLabel(1)
	local infoLabel = makeLabel(2) -- health / distance / tool, one combined line
	local healthBarBg = Instance.new("Frame")
	healthBarBg.Size = UDim2.new(0, 60, 0, 4)
	healthBarBg.BackgroundColor3 = Color3.fromRGB(40, 40, 40)
	healthBarBg.BorderSizePixel = 0
	healthBarBg.LayoutOrder = 3
	healthBarBg.Parent = billboard
	local healthBarFill = Instance.new("Frame")
	healthBarFill.BackgroundColor3 = Color3.fromRGB(80, 220, 100)
	healthBarFill.BorderSizePixel = 0
	healthBarFill.Size = UDim2.new(1, 0, 1, 0)
	healthBarFill.Parent = healthBarBg

	local linesFolder = Instance.new("Folder")
	linesFolder.Name = "Lines"
	linesFolder.Parent = espFolder

	return {
		char = char, highlight = highlight, billboard = billboard,
		nameLabel = nameLabel, infoLabel = infoLabel,
		healthBarBg = healthBarBg, healthBarFill = healthBarFill,
		linesFolder = linesFolder, boxPool = {}, bonePool = {},
	}
end

local function updateEsp()
	local camera = getCamera()
	local screenCenter = Vector2.new(camera.ViewportSize.X / 2, camera.ViewportSize.Y / 2)
	local mouse = UserInputService:GetMouseLocation()
	local origin
	if Flags.esp_tracer_origin == "Center" then
		origin = screenCenter
	elseif Flags.esp_tracer_origin == "Mouse" then
		origin = mouse
	else
		origin = Vector2.new(screenCenter.X, camera.ViewportSize.Y)
	end

	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer then
			local char, hum, root
			if Flags.esp_enabled and not (Flags.esp_team_only and not isEnemy(player)) then
				char, hum, root = getParts(player)
			end
			local entry = espEntries[player]
			local dist = char and root and (root.Position - camera.CFrame.Position).Magnitude
			if not char or not dist or dist > Flags.esp_max_distance then
				clearEsp(player)
			else
				if entry and entry.char ~= char then
					clearEsp(player)
					entry = nil
				end
				entry = entry or buildEsp(player, char)
				if entry then
					local color = Flags.esp_team_color and player.Team and player.TeamColor.Color or Flags.esp_color

					-- Chams (1, 2)
					entry.highlight.Enabled = Flags.esp_chams
					local mode = Flags.esp_chams_mode
					entry.highlight.FillTransparency = (mode == "Fill" or mode == "Both") and 0.55 or 1
					entry.highlight.OutlineTransparency = (mode == "Outline" or mode == "Both") and 0 or 1
					entry.highlight.FillColor = color
					entry.highlight.OutlineColor = color

					-- Name / health / distance / tool text (7, 6, 8, 9)
					entry.nameLabel.Visible = Flags.esp_name
					entry.nameLabel.Text = player.DisplayName
					entry.nameLabel.TextColor3 = color

					local infoParts = {}
					if Flags.esp_health_text then
						table.insert(infoParts, string.format("%d HP", math.floor(hum.Health + 0.5)))
					end
					if Flags.esp_distance then
						table.insert(infoParts, string.format("%d studs", math.floor(dist + 0.5)))
					end
					if Flags.esp_tool then
						local tool = char:FindFirstChildOfClass("Tool")
						table.insert(infoParts, tool and tool.Name or "unarmed")
					end
					entry.infoLabel.Visible = #infoParts > 0
					entry.infoLabel.Text = table.concat(infoParts, " | ")
					entry.infoLabel.TextColor3 = color

					entry.healthBarBg.Visible = Flags.esp_health_bar
					local pct = math.clamp(hum.Health / math.max(1, hum.MaxHealth), 0, 1)
					entry.healthBarFill.Size = UDim2.new(pct, 0, 1, 0)
					entry.healthBarFill.BackgroundColor3 = Color3.fromRGB(255 * (1 - pct), 220 * pct, 60)

					-- Box (2, 3) via the model's bounding box
					hideAllLines(entry.boxPool)
					if Flags.esp_box then
						local ok, cf, size = pcall(function() return char:GetBoundingBox() end)
						if ok then
							local half = size / 2
							local corners = {}
							for _, sx in ipairs({ -1, 1 }) do
								for _, sy in ipairs({ -1, 1 }) do
									for _, sz in ipairs({ -1, 1 }) do
										local world = cf * CFrame.new(half.X * sx, half.Y * sy, half.Z * sz)
										local screen, onScreen = camera:WorldToViewportPoint(world.Position)
										if onScreen then
											table.insert(corners, Vector2.new(screen.X, screen.Y))
										end
									end
								end
							end
							if #corners >= 2 then
								local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
								for _, c in ipairs(corners) do
									minX, maxX = math.min(minX, c.X), math.max(maxX, c.X)
									minY, maxY = math.min(minY, c.Y), math.max(maxY, c.Y)
								end
								local tl, tr = Vector2.new(minX, minY), Vector2.new(maxX, minY)
								local bl, br = Vector2.new(minX, maxY), Vector2.new(maxX, maxY)
								if Flags.esp_box_style == "Full" then
									setLine(entry.boxPool, entry.linesFolder, "top", tl, tr, color, 1)
									setLine(entry.boxPool, entry.linesFolder, "bottom", bl, br, color, 1)
									setLine(entry.boxPool, entry.linesFolder, "left", tl, bl, color, 1)
									setLine(entry.boxPool, entry.linesFolder, "right", tr, br, color, 1)
								else
									local cl = (maxX - minX) * 0.25
									setLine(entry.boxPool, entry.linesFolder, "tl1", tl, tl + Vector2.new(cl, 0), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "tl2", tl, tl + Vector2.new(0, cl), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "tr1", tr, tr - Vector2.new(cl, 0), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "tr2", tr, tr + Vector2.new(0, cl), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "bl1", bl, bl + Vector2.new(cl, 0), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "bl2", bl, bl - Vector2.new(0, cl), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "br1", br, br - Vector2.new(cl, 0), color, 2)
									setLine(entry.boxPool, entry.linesFolder, "br2", br, br - Vector2.new(0, cl), color, 2)
								end
							end
						end
					end

					-- Skeleton (4)
					hideAllLines(entry.bonePool)
					if Flags.esp_skeleton then
						local bones = char:FindFirstChild("UpperTorso") and R15_BONES or R6_BONES
						for _, pair in ipairs(bones) do
							local a, b = char:FindFirstChild(pair[1]), char:FindFirstChild(pair[2])
							if a and b then
								local sa, onA = camera:WorldToViewportPoint(a.Position)
								local sb, onB = camera:WorldToViewportPoint(b.Position)
								if onA and onB then
									setLine(entry.bonePool, entry.linesFolder, pair[1] .. pair[2],
										Vector2.new(sa.X, sa.Y), Vector2.new(sb.X, sb.Y), color, 1)
								end
							end
						end
					end

					-- Tracer (10, 11)
					if Flags.esp_tracer then
						local screen, onScreen = camera:WorldToViewportPoint(root.Position)
						if onScreen then
							setLine(entry.boxPool, entry.linesFolder, "tracer", origin, Vector2.new(screen.X, screen.Y), color, 1)
						end
					else
						hideAllLines({ tracer = entry.boxPool.tracer })
					end

					-- View cone (15): two lines from the root out along +/- 30 degrees of facing.
					if Flags.esp_view_cone then
						local rootScreen, onRoot = camera:WorldToViewportPoint(root.Position)
						if onRoot then
							local p0 = Vector2.new(rootScreen.X, rootScreen.Y)
							for _, deg in ipairs({ -30, 30 }) do
								local dir = (root.CFrame * CFrame.Angles(0, math.rad(deg), 0)).LookVector
								local tip = root.Position + dir * 6
								local sp, onTip = camera:WorldToViewportPoint(tip)
								if onTip then
									setLine(entry.bonePool, entry.linesFolder, "cone" .. deg, p0, Vector2.new(sp.X, sp.Y), color, 1)
								end
							end
						end
					end

					-- Velocity arrow (16): a short line from the root in the movement direction.
					if Flags.esp_velocity then
						local vel = root.AssemblyLinearVelocity
						if vel.Magnitude > 1 then
							local rootScreen, onRoot = camera:WorldToViewportPoint(root.Position)
							local tipScreen, onTip = camera:WorldToViewportPoint(root.Position + vel.Unit * 5)
							if onRoot and onTip then
								setLine(entry.bonePool, entry.linesFolder, "velocity",
									Vector2.new(rootScreen.X, rootScreen.Y), Vector2.new(tipScreen.X, tipScreen.Y), color, 2)
							end
						end
					end

					-- Off-screen arrow (12)
					if Flags.esp_offscreen then
						local _, onScreen = camera:WorldToViewportPoint(root.Position)
						if not onScreen then
							local toTarget = (root.Position - camera.CFrame.Position)
							local local3 = camera.CFrame:VectorToObjectSpace(toTarget)
							local angle = math.atan2(local3.X, -local3.Z)
							local edgeRadius = math.min(screenCenter.X, screenCenter.Y) - 24
							local arrowPos = screenCenter + Vector2.new(math.sin(angle), -math.cos(angle)) * edgeRadius
							setLine(entry.bonePool, entry.linesFolder, "offscreen", screenCenter, arrowPos, color, 3)
						else
							hideAllLines({ offscreen = entry.bonePool.offscreen })
						end
					end
				end
			end
		end
	end
end

connect(Players.PlayerRemoving, clearEsp)
onCleanup(function()
	for player in pairs(espEntries) do
		clearEsp(player)
	end
	espFolder:Destroy()
	overlay:Destroy()
end)

----------------------------------------------------------------------
-- World / Misc logic
----------------------------------------------------------------------

local FULLBRIGHT_COLOR = Color3.fromRGB(178, 178, 178)

local function applyWorld()
	if Flags.fullbright then
		Lighting.Brightness = 2
		Lighting.GlobalShadows = false
		Lighting.Ambient = FULLBRIGHT_COLOR
		Lighting.OutdoorAmbient = FULLBRIGHT_COLOR
	end
	if Flags.no_fog then
		Lighting.FogStart = 9e8
		Lighting.FogEnd = 9e9
	end
	if Flags.time_lock then
		Lighting.ClockTime = Flags.time_value
	end
	if Flags.gravity_on then
		Workspace.Gravity = Flags.gravity_value
	end
end

local function applyFly(hum)
	local char = LocalPlayer.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if Flags.fly_on and hum and root then
		flyActive = true
		hum.PlatformStand = true
		local cam = getCamera().CFrame
		local dir = Vector3.zero
		if not UserInputService:GetFocusedTextBox() then
			if UserInputService:IsKeyDown(Enum.KeyCode.W) then dir += cam.LookVector end
			if UserInputService:IsKeyDown(Enum.KeyCode.S) then dir -= cam.LookVector end
			if UserInputService:IsKeyDown(Enum.KeyCode.D) then dir += cam.RightVector end
			if UserInputService:IsKeyDown(Enum.KeyCode.A) then dir -= cam.RightVector end
			if UserInputService:IsKeyDown(Enum.KeyCode.Space) then dir += Vector3.yAxis end
			if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) then dir -= Vector3.yAxis end
		end
		root.AssemblyLinearVelocity = dir.Magnitude > 0 and dir.Unit * Flags.fly_speed or Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
	elseif flyActive then
		stopFly()
	end
end

connect(RunService.Heartbeat, function()
	local hum = getHumanoid()
	if hum then
		if Flags.speed_on then
			overrideProp(hum, "WalkSpeed", Flags.speed_value)
		end
		if Flags.jump_on then
			if hum.UseJumpPower then
				overrideProp(hum, "JumpPower", Flags.jump_value)
			else
				-- JumpHeight scales with the square of JumpPower; 7.2 studs corresponds to 50 power.
				overrideProp(hum, "JumpHeight", 7.2 * (Flags.jump_value / 50) ^ 2)
			end
		end
	end
	applyWorld()
	applyFly(hum)
	updateEsp()
end)

connect(RunService.Stepped, function()
	local char = LocalPlayer.Character
	if Flags.noclip and char then
		for _, part in ipairs(char:GetDescendants()) do
			if part:IsA("BasePart") and part.CanCollide then
				part.CanCollide = false
				noclipParts[part] = true
			end
		end
	end
end)

connect(UserInputService.JumpRequest, function()
	if Flags.infinite_jump then
		local hum = getHumanoid()
		if hum then
			hum:ChangeState(Enum.HumanoidStateType.Jumping)
		end
	end
end)

connect(LocalPlayer.Idled, function()
	if Flags.anti_afk then
		VirtualUser:CaptureController()
		VirtualUser:ClickButton2(Vector2.new())
	end
end)

----------------------------------------------------------------------
-- Auto loadout / queue / rejoin
----------------------------------------------------------------------

local lastQueueCall = 0
connect(RunService.Heartbeat, function()
	if Flags.auto_queue and (os.clock() - lastQueueCall) >= Flags.queue_interval then
		lastQueueCall = os.clock()
		callHook("Queue")
	end
end)

connect(LocalPlayer.CharacterAdded, function(char)
	if Flags.auto_loadout then
		task.delay(1, function()
			callHook("ApplyLoadout", Flags.loadout_slot)
		end)
	end
	local hum = char:WaitForChild("Humanoid", 5)
	if hum then
		connect(hum.Died, function()
			if Flags.auto_rejoin_death then
				task.delay(Flags.rejoin_delay, function()
					TeleportService:Teleport(game.PlaceId, LocalPlayer)
				end)
			end
		end)
	end
end)

connect(TeleportService.TeleportInitFailed, function(_, teleportResult)
	if Flags.auto_rejoin_fail then
		task.wait(2)
		TeleportService:Teleport(game.PlaceId, LocalPlayer)
	end
end)

----------------------------------------------------------------------
-- Config save/load (headless/manual; a Rayfield window persists on its own too)
----------------------------------------------------------------------

local CONFIG_DIR = "RHub"
local CONFIG_PATH = CONFIG_DIR .. "/config.json"

function Hub.SaveConfig()
	if not (writefile and makefolder) then
		return false, "executor has no writefile/makefolder"
	end
	pcall(makefolder, CONFIG_DIR)
	local ok, err = pcall(function()
		writefile(CONFIG_PATH, HttpService:JSONEncode(Hub.Flags))
	end)
	return ok, err
end

function Hub.LoadConfig()
	if not (readfile and isfile) then
		return false, "executor has no readfile/isfile"
	end
	if not isfile(CONFIG_PATH) then
		return false, "no saved config"
	end
	local ok, data = pcall(function()
		return HttpService:JSONDecode(readfile(CONFIG_PATH))
	end)
	if not ok or type(data) ~= "table" then
		return false, "config file is unreadable"
	end
	for flag, value in pairs(data) do
		local spec = specByFlag[flag]
		if spec then
			Hub.Set(flag, value)
		end
	end
	return true
end

----------------------------------------------------------------------
-- Game-specific: Rivals cosmetic unlock-all
----------------------------------------------------------------------
-- This loads the exact script at the URL below, which I fetched and read. What it
-- actually does: it patches CosmeticLibrary.OwnsCosmetic and DataController:Get so
-- every Skin/Charm/Dance/Emote/Wrap (it deliberately excludes Finishers) reads as
-- owned, and it hooks __namecall on the EquipCosmetic/FavoriteCosmetic remotes so
-- that equipping something you don't actually own never calls the real remote —
-- it clones the cosmetic's data into a local table and feeds that to your own
-- view-model rendering instead. That means it is client-side only: other players
-- still see whatever you legitimately own, nothing is unlocked server-side, and
-- there is no real inventory change. It also loadstrings a second, separate
-- third-party script of its own (a notification library at
-- ScriptssForRoblox/Notifica/gold_lib.lua) that I have not fetched or reviewed —
-- that happens automatically as soon as this runs, not something I added.
--
-- It patches library functions and a metamethod with no unpatch path, so once it
-- runs there is no clean "turn it back off"; toggling the flag off in the UI does
-- nothing after the fact. It only runs once per session (re-running would stack
-- duplicate overwrites of the same functions). The structural check below (do the
-- Rivals-specific modules exist) is a safety gate, not a guarantee the script
-- still matches the game's current build — that part I cannot verify without
-- running it myself.
local RIVALS_UNLOCK_URL = "https://raw.githubusercontent.com/ScriptssForRoblox/RIVALS-Unlock-All-Skins/refs/heads/main/Rivals.lua"
local rivalsUnlockRan = false

function Hub.RunRivalsUnlockAll()
	if rivalsUnlockRan then
		warn("[RHub] Rivals unlock-all already ran this session. It can't be re-applied or undone without rejoining.")
		return
	end
	local modules = ReplicatedStorage:FindFirstChild("Modules")
	if not (modules and modules:FindFirstChild("CosmeticLibrary") and modules:FindFirstChild("ItemLibrary")) then
		warn("[RHub] ReplicatedStorage.Modules.CosmeticLibrary/ItemLibrary not found — this doesn't look like Rivals. Not running the unlock-all script.")
		Hub.Set("rivals_unlock_all", false)
		return
	end
	if not hookmetamethod then
		warn("[RHub] Your executor has no hookmetamethod. The script needs it to intercept the equip remote; without it, expect it to do less than described.")
	end
	local ok, result = pcall(function()
		return loadstring(game:HttpGet(RIVALS_UNLOCK_URL))()
	end)
	if ok then
		rivalsUnlockRan = true
		print("[RHub] Rivals unlock-all result: " .. tostring(result))
	else
		warn("[RHub] Rivals unlock-all failed to load: " .. tostring(result))
		Hub.Set("rivals_unlock_all", false)
	end
end

----------------------------------------------------------------------
-- UI attachment and unload
----------------------------------------------------------------------

-- adapter fields: CreateWindow(title) -> window, CreateTab(window, name) -> tab, and one
-- function per element type: toggle, slider, dropdown, keybind, colorpicker, button,
-- label, each called as adapter.<type>(tab, spec, setValue). Only builds Hub.TabOrder
-- ("Combat", "Visual", "World", "Misc"); Settings and Update Logs need the window handle
-- directly and are built by the UI loader (see RayfieldLoader.lua).
function Hub.BuildUI(adapter)
	local window = adapter.CreateWindow("RHub " .. Hub.Version)
	local tabs = {}
	for _, name in ipairs(Hub.TabOrder) do
		tabs[name] = adapter.CreateTab(window, name)
	end
	for _, spec in ipairs(Hub.Specs) do
		local make = adapter[spec.type]
		if make and tabs[spec.tab] then
			local flag = spec.flag
			make(tabs[spec.tab], spec, function(value)
				if flag then
					Hub.Set(flag, value)
				end
			end)
		end
	end
	return window
end

local unloaded = false
function Hub.Unload()
	if unloaded then
		return
	end
	unloaded = true
	for _, spec in ipairs(Hub.Specs) do
		if spec.type == "toggle" and Flags[spec.flag] then
			Hub.Set(spec.flag, false)
		end
	end
	for _, c in ipairs(connections) do
		c:Disconnect()
	end
	table.clear(connections)
	for _, fn in ipairs(cleanups) do
		pcall(fn)
	end
	table.clear(cleanups)
	if env.__RHUB == Hub then
		env.__RHUB = nil
	end
end

env.__RHUB = Hub

-- ===== RayfieldLoader =====
local Rayfield = loadstring(game:HttpGet("https://sirius.menu/gen2"))()

local THEMES = { "default", "cobalt", "ember", "amethyst", "frost", "rose" }

----------------------------------------------------------------------
-- Adapter: Hub spec -> Rayfield Gen2 element
----------------------------------------------------------------------

local adapter = {}

function adapter.CreateWindow(title)
	return Rayfield:CreateWindow({
		name = title,
		subtitle = "Combat / Visual / World / Misc",
		sidebarLayout = true,
		theme = "default",
		configuration = {
			autoSave = true,
			autoLoad = true,
			fileName = "RHub",
		},
	})
end

function adapter.CreateTab(window, name)
	return window:CreateTab({ name = name })
end

function adapter.toggle(tab, spec, setValue)
	tab:CreateToggle({
		name = spec.name,
		value = spec.default,
		flag = spec.flag,
		callback = setValue,
	})
end

function adapter.slider(tab, spec, setValue)
	tab:CreateSlider({
		name = spec.name,
		range = { spec.min, spec.max },
		increment = spec.increment or 1,
		value = spec.default,
		flag = spec.flag,
		callback = setValue,
	})
end

function adapter.dropdown(tab, spec, setValue)
	-- Gen2 unwraps a single-select dropdown's callback to a bare string already.
	tab:CreateDropdown({
		name = spec.name,
		options = spec.options,
		value = spec.default,
		flag = spec.flag,
		callback = setValue,
	})
end

function adapter.keybind(tab, spec, setValue)
	tab:CreateKeybind({
		name = spec.name,
		value = (Enum.KeyCode :: any)[spec.default] or Enum.KeyCode.Q,
		flag = spec.flag,
		onChanged = function(key)
			setValue(key.Name)
		end,
	})
end

function adapter.colorpicker(tab, spec, setValue)
	tab:CreateColorPicker({
		name = spec.name,
		color = spec.default,
		flag = spec.flag,
		callback = function(color)
			setValue(color)
		end,
	})
end

function adapter.button(tab, spec)
	tab:CreateButton({
		name = spec.name,
		callback = spec.onClick,
	})
end

function adapter.label(tab, spec)
	tab:CreateText({ name = spec.name, text = spec.text })
end

----------------------------------------------------------------------
-- Build Combat / Visual / World / Misc from Hub.Specs
----------------------------------------------------------------------

local window = Hub.BuildUI(adapter)

----------------------------------------------------------------------
-- Settings tab: theme, UI toggle key, config, unload
----------------------------------------------------------------------

local settingsTab = window:CreateTab({ name = "Settings" })

settingsTab:CreateDropdown({
	name = "Theme",
	options = THEMES,
	value = "default",
	flag = "RHubTheme",
	callback = function(theme)
		window:ChangeTheme(theme)
	end,
})

local toggleKeyCode = Enum.KeyCode.RightShift
settingsTab:CreateKeybind({
	name = "Toggle UI visibility",
	value = toggleKeyCode,
	flag = "RHubToggleKey",
	onChanged = function(key)
		toggleKeyCode = key
	end,
})

game:GetService("UserInputService").InputBegan:Connect(function(input, processed)
	if not processed and input.KeyCode == toggleKeyCode then
		window:ToggleHide()
	end
end)

settingsTab:CreateSection({ name = "Configuration" })

settingsTab:CreateButton({
	name = "Save configuration now",
	callback = function()
		window:Save()
		window:Notify({ title = "RHub", content = "Configuration saved." })
	end,
})
settingsTab:CreateButton({
	name = "Load configuration now",
	callback = function()
		window:Load()
		window:Notify({ title = "RHub", content = "Configuration loaded." })
	end,
})
settingsTab:CreateButton({
	name = "Export legacy JSON (RHub/config.json)",
	callback = function()
		local ok, err = Hub.SaveConfig()
		window:Notify({ title = "RHub", content = ok and "Exported." or ("Failed: " .. tostring(err)) })
	end,
})
settingsTab:CreateButton({
	name = "Import legacy JSON (RHub/config.json)",
	callback = function()
		local ok, err = Hub.LoadConfig()
		window:Notify({ title = "RHub", content = ok and "Imported." or ("Failed: " .. tostring(err)) })
	end,
})

settingsTab:CreateSection({ name = "Danger zone" })
settingsTab:CreateButton({
	name = "Unload RHub",
	callback = function()
		Hub.Unload()
		window:Unload()
	end,
})

----------------------------------------------------------------------
-- Update Logs tab, rendered from Hub.Changelog
----------------------------------------------------------------------

local logsTab = window:CreateTab({ name = "Update Logs" })
for _, entry in ipairs(Hub.Changelog) do
	logsTab:CreateText({ name = "v" .. entry.version .. "  (" .. entry.date .. ")" })
	for _, note in ipairs(entry.notes) do
		logsTab:CreateText({ text = "- " .. note })
	end
	logsTab:CreateDivider()
end

window:Notify({ title = "RHub " .. Hub.Version, content = "Loaded. Toggle the UI with the Settings-tab keybind." })

