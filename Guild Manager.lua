--[[
	GUILD TRACKER UI
	------------------------------------------------------------
	Type: LocalScript
	Place in: StarterPlayerScripts (recommended) or StarterGui
	          (run via a "Run" test in Studio also works fine)

	What this does:
	  - Reads guild member data live from your ViewGuildPage UI
	  - Shows a clean tabbed interface: Home / List / View / Settings
	  - Tracks score change "Since Executed", plus estimated
	    Hourly / Daily rates (extrapolated from what it observes
	    this session)
	  - Draggable window + draggable "minimized" bubble
	  - Tween animations on open/close/minimize and buttons
	  - Settings tab: reset data (with confirmation popup),
	    update interval slider, theme toggle, sound toggle

	IMPORTANT — Persistence note:
	  A LocalScript has no file-system access in real Roblox
	  (writefile/readfile only exist in executor environments,
	  not in normal Studio/live LocalScripts). So true "remembers
	  your score across rejoining the game" persistence requires
	  a server script + DataStore. This script is built to
	  optionally talk to a RemoteEvent called "GuildTrackerSync"
	  in ReplicatedStorage if you add the companion server script
	  (see GuildTracker_ServerScript.lua). If that RemoteEvent
	  doesn't exist, this script degrades gracefully and just
	  tracks everything live from the moment it starts running.
--]]

--============================================================
-- SERVICES
--============================================================
local Players            = game:GetService("Players")
local TweenService       = game:GetService("TweenService")
local RunService         = game:GetService("RunService")
local UserInputService   = game:GetService("UserInputService")
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local SoundService       = game:GetService("SoundService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui   = LocalPlayer:WaitForChild("PlayerGui")

--============================================================
-- CONFIG — tweak paths/behaviour here
--============================================================
local CONFIG = {
	-- Path pieces to the guild member list container
	ViewGuildPageName   = "ViewGuildPage",
	MainPageName        = "MainPage",
	ContentName         = "Content",
	ScrollingFrameName   = "ScrollingFrame",
	MemberPrefix         = "Member_", -- Member_<UserId>

	-- Under each member frame:
	UsernameLabelPath   = {"ContainerFrame", "Username", "TextLabel"},

	-- Confirmed exact path to the score, same shape as UsernameLabelPath.
	-- ContainerFrame.Contributions.Weekly.TextLabel.Text
	ScorePath           = {"ContainerFrame", "Contributions", "Weekly", "TextLabel"},

	-- Confirmed exact path to a member's online/offline status indicator.
	-- We read its BackgroundColor3 and mirror that color onto our own dot.
	-- ContainerFrame.PlayerDisplay.Status
	StatusPath          = {"ContainerFrame", "PlayerDisplay", "Status"},

	-- Confirmed exact path to the guild-wide total score.
	-- Content.GuildInfo.TotalContribution.Text
	GuildTotalScorePath = {"GuildInfo", "TotalContribution"},

	-- Confirmed exact path to the online member count.
	-- Content.OnlineCount.TextLabel.Text
	OnlineCountPath     = {"OnlineCount", "TextLabel"},

	-- Header (sibling of Content, directly under MainPage) holds the
	-- weekly competition countdown.
	HeaderName          = "Header",
	-- Confirmed exact path to the weekly reset countdown text.
	-- Header.WeeklyRefreshIn.WeeklyTimer.Text
	WeeklyTimerPath     = {"WeeklyRefreshIn", "WeeklyTimer"},

	-- Names we'll *try* next (if ScorePath doesn't resolve on some
	-- member frame) when hunting for the numeric score.
	ScoreLabelGuesses   = {
		"Contributions", "ContributionsLabel",
		"Score", "ScoreLabel", "Points", "PointsLabel",
		"Amount", "Value", "ScoreText",
	},

	UpdateInterval      = 5,      -- seconds between live refreshes
	Theme               = "Dark", -- "Dark" or "Light"
	SoundEnabled        = true,
}

--============================================================
-- THEME
--============================================================
local Themes = {
	Dark = {
		Background   = Color3.fromRGB(24, 24, 30),
		Panel        = Color3.fromRGB(32, 32, 40),
		PanelAlt     = Color3.fromRGB(40, 40, 50),
		Accent       = Color3.fromRGB(120, 90, 255),
		AccentDim    = Color3.fromRGB(80, 60, 180),
		Text         = Color3.fromRGB(240, 240, 245),
		SubText      = Color3.fromRGB(170, 170, 185),
		Good         = Color3.fromRGB(90, 220, 130),
		Bad          = Color3.fromRGB(235, 90, 90),
		Stroke       = Color3.fromRGB(55, 55, 68),
	},
	Light = {
		Background   = Color3.fromRGB(245, 245, 250),
		Panel        = Color3.fromRGB(255, 255, 255),
		PanelAlt     = Color3.fromRGB(235, 235, 242),
		Accent       = Color3.fromRGB(105, 75, 230),
		AccentDim    = Color3.fromRGB(150, 130, 240),
		Text         = Color3.fromRGB(25, 25, 30),
		SubText      = Color3.fromRGB(90, 90, 100),
		Good         = Color3.fromRGB(40, 170, 90),
		Bad          = Color3.fromRGB(210, 60, 60),
		Stroke       = Color3.fromRGB(215, 215, 225),
	},
}

local State = {
	Theme = Themes[CONFIG.Theme],
	ThemeName = CONFIG.Theme,
	SoundEnabled = CONFIG.SoundEnabled,
	UpdateInterval = CONFIG.UpdateInterval,
	Minimized = false,
	CurrentTab = "Home",
	SessionStart = os.time(),
	-- memberData[userId] = {
	--   name, userId, thumb, startScore, currentScore, statusColor
	-- }
	MemberData = {},
	-- Weekly competition timing: read ONCE at script start (not
	-- resynced afterward). Everything after that — the countdown display
	-- AND how long the competition has been running — is computed by
	-- extrapolating real elapsed time from that single reading.
	CompetitionEnd = {
		initialRemainingSeconds = nil, -- WeeklyTimer's value the moment we first read it
		initialSyncTime = nil,          -- os.time() at that moment
		synced = false,
	},
	ListFilter = "", -- current search text on the List tab
	ViewSortAscending = false, -- false = High to Low (default), true = Low to High
	ViewStatusFilter = "all", -- "all" | "online" | "offline"
	LastSyncTime = nil, -- os.time() of the most recent successful refresh
}

-- Forward-declared so the List tab's search box (built further up in
-- the file than the render functions) can trigger an immediate
-- re-render when the user types, instead of waiting for the next
-- scheduled refresh.
local renderList
-- Same reasoning, for the View tab's sort/filter buttons.
local renderView

-- Forward-declared so the close button (defined before these
-- connections exist) can disconnect them cleanly on shutdown.
local dataRefreshConnection
local tickConnection
local baselinesPushConnection

--============================================================
-- SOUND (small ui click, generated procedurally so no asset id needed)
--============================================================
local function playClick()
	if not State.SoundEnabled then return end
	local ok, sound = pcall(function()
		local s = Instance.new("Sound")
		s.SoundId = "rbxassetid://876939830" -- generic UI click, safe fallback
		s.Volume = 0.4
		s.Parent = SoundService
		return s
	end)
	if ok and sound then
		sound:Play()
		game:GetService("Debris"):AddItem(sound, 2)
	end
end

--============================================================
-- UTILITY
--============================================================
local function tween(obj, props, time, style, dir)
	time = time or 0.25
	style = style or Enum.EasingStyle.Quad
	dir = dir or Enum.EasingDirection.Out
	local t = TweenService:Create(obj, TweenInfo.new(time, style, dir), props)
	t:Play()
	return t
end

local function corner(obj, radius)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius or 10)
	c.Parent = obj
	return c
end

local function stroke(obj, color, thickness)
	local s = Instance.new("UIStroke")
	s.Color = color or State.Theme.Stroke
	s.Thickness = thickness or 1
	s.Parent = obj
	return s
end

local function padding(obj, all)
	local p = Instance.new("UIPadding")
	p.PaddingTop = UDim.new(0, all)
	p.PaddingBottom = UDim.new(0, all)
	p.PaddingLeft = UDim.new(0, all)
	p.PaddingRight = UDim.new(0, all)
	p.Parent = obj
	return p
end

local function formatNumber(n)
	n = math.floor(n + 0.5)
	local formatted = tostring(n)
	local minus = ""
	if formatted:sub(1,1) == "-" then
		minus = "-"
		formatted = formatted:sub(2)
	end
	local k
	while true do
		formatted, k = formatted:gsub("^(%d+)(%d%d%d)", '%1,%2')
		if k == 0 then break end
	end
	return minus .. formatted
end

local function formatSigned(n)
	if n > 0 then
		return "+" .. formatNumber(n)
	end
	return formatNumber(n)
end

local function safeThumb(userId)
	local ok, content = pcall(function()
		return Players:GetUserThumbnailAsync(userId, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size100x100)
	end)
	if ok then return content end
	return "rbxasset://textures/ui/GuiImagePlaceholder.png"
end

--============================================================
-- DATA READING
--============================================================
local function getScrollingFrame()
	local vgp = PlayerGui:FindFirstChild(CONFIG.ViewGuildPageName)
	if not vgp then return nil end
	local mainPage = vgp:FindFirstChild(CONFIG.MainPageName)
	if not mainPage then return nil end
	local content = mainPage:FindFirstChild(CONFIG.ContentName)
	if not content then return nil end
	local scrollFrame = content:FindFirstChild(CONFIG.ScrollingFrameName)
	return scrollFrame
end

local function extractUserId(memberInstanceName)
	local idStr = memberInstanceName:match(CONFIG.MemberPrefix .. "(%d+)")
	return idStr and tonumber(idStr) or nil
end

local function getUsername(memberFrame)
	local container = memberFrame:FindFirstChild("ContainerFrame")
	if not container then return nil end
	local usernameObj = container:FindFirstChild("Username")
	if not usernameObj then return nil end

	-- Case A: Username IS the TextLabel directly (confirmed real shape)
	if usernameObj:IsA("TextLabel") then
		return usernameObj.Text
	end

	-- Case B: Username is a folder/frame containing a TextLabel child
	local nested = usernameObj:FindFirstChild("TextLabel")
	if nested and nested:IsA("TextLabel") then
		return nested.Text
	end

	return nil
end

-- Pulls a number out of a TextLabel's .Text, stripping rich-text tags,
-- commas, and whitespace. Returns nil if what's left isn't numeric
-- (e.g. it's a rank like "#3"). Use this for values that should be
-- PURELY numeric (nothing else in the string).
local function parseNumericText(text)
	if not text then return nil end
	-- strip rich text tags first, e.g. <font color="#F9D100">61,675</font>
	local cleaned = text:gsub("<[^>]->", "")
	cleaned = cleaned:gsub(",", ""):gsub("%s", "")
	-- reject strings with letters (so "Lv.12" or "#3" don't get misread)
	if cleaned:match("%a") then return nil end
	return tonumber(cleaned)
end

-- Pulls the FIRST number out of a text label, ignoring any
-- surrounding label text or units — e.g. "Weekly: 1,500,000¢" -> 1500000,
-- "Members (25 Online)" -> 25. Use this for values embedded in a
-- larger sentence/label, where parseNumericText's strict "reject any
-- letters" rule would throw the whole thing out.
local function extractFirstNumber(text)
	if not text then return nil end
	local cleaned = text:gsub("<[^>]->", "") -- strip rich text tags first
	local numStr = cleaned:match("%d[%d,]*")
	if not numStr then return nil end
	return tonumber((numStr:gsub(",", "")))
end

local function getContentFrame()
	local vgp = PlayerGui:FindFirstChild(CONFIG.ViewGuildPageName)
	if not vgp then return nil end
	local mainPage = vgp:FindFirstChild(CONFIG.MainPageName)
	if not mainPage then return nil end
	return mainPage:FindFirstChild(CONFIG.ContentName)
end

local function getHeaderFrame()
	local vgp = PlayerGui:FindFirstChild(CONFIG.ViewGuildPageName)
	if not vgp then return nil end
	local mainPage = vgp:FindFirstChild(CONFIG.MainPageName)
	if not mainPage then return nil end
	return mainPage:FindFirstChild(CONFIG.HeaderName)
end

-- Pulls .Text from an object whether it IS a TextLabel itself or
-- wraps one as a child (matches the flexible shape we found elsewhere).
local function readLabelText(obj)
	if not obj then return nil end
	if obj:IsA("TextLabel") then return obj.Text end
	local nested = obj:FindFirstChild("TextLabel", true)
	if nested and nested:IsA("TextLabel") then return nested.Text end
	return nil
end

-- Converts a countdown-style duration string into total seconds.
-- Handles the common shapes a Roblox countdown label might use:
--   "2:14:32:10" or "14:32:10" or "32:10" (colon-separated, largest-first)
--   "2d 14h 32m 10s" or "14h 32m" (letter-suffixed, any subset/order)
--   "12345" (already a raw number of seconds)
local function parseDurationToSeconds(text)
	if not text then return nil end
	local cleaned = text:gsub("<[^>]->", "") -- strip rich text tags first

	if cleaned:match(":") then
		local parts = {}
		for numStr in cleaned:gmatch("%d+") do
			table.insert(parts, tonumber(numStr))
		end
		local n = #parts
		if n == 0 then return nil end
		local multipliers = {1, 60, 3600, 86400} -- seconds, minutes, hours, days
		local total = 0
		for i = 0, n - 1 do
			local value = parts[n - i]
			local mult = multipliers[i + 1] or (86400 * 7) -- weeks+ as a fallback
			total = total + (value or 0) * mult
		end
		return total
	end

	if cleaned:match("%a") then
		local total = 0
		local foundAny = false
		for numStr, unit in cleaned:gmatch("(%d+)%s-(%a)") do
			foundAny = true
			local value = tonumber(numStr) or 0
			local u = unit:lower()
			if u == "w" then total += value * 604800
			elseif u == "d" then total += value * 86400
			elseif u == "h" then total += value * 3600
			elseif u == "m" then total += value * 60
			elseif u == "s" then total += value
			end
		end
		if foundAny then return total end
		return nil
	end

	local rawNumber = tonumber(cleaned:gsub("%s", ""))
	return rawNumber
end

-- Reads the weekly competition countdown from the confirmed path:
--   Header.WeeklyRefreshIn.WeeklyTimer.Text
-- Falls back to a recursive search under Header if the exact nested
-- path doesn't resolve. Returns (seconds, rawText).
local function getWeeklyTimerSeconds()
	local header = getHeaderFrame()
	if not header then return nil, nil end

	local obj = header
	for _, childName in ipairs(CONFIG.WeeklyTimerPath) do
		obj = obj and obj:FindFirstChild(childName)
	end
	if not obj then
		local lastName = CONFIG.WeeklyTimerPath[#CONFIG.WeeklyTimerPath]
		obj = header:FindFirstChild(lastName, true)
	end

	local text = readLabelText(obj)
	return parseDurationToSeconds(text), text
end

-- Formats a count of seconds as a compact human-readable duration,
-- always including seconds, e.g. "2d 4h 12m 30s", "3h 05m 10s", "4m 32s".
local function formatDuration(totalSeconds)
	totalSeconds = math.max(0, math.floor(totalSeconds or 0))
	local days = math.floor(totalSeconds / 86400)
	local rem = totalSeconds % 86400
	local hours = math.floor(rem / 3600)
	rem = rem % 3600
	local minutes = math.floor(rem / 60)
	local seconds = rem % 60

	if days > 0 then
		return string.format("%dd %dh %02dm %02ds", days, hours, minutes, seconds)
	elseif hours > 0 then
		return string.format("%dh %02dm %02ds", hours, minutes, seconds)
	else
		return string.format("%dm %02ds", minutes, seconds)
	end
end

-- Reads the game's WeeklyTimer text exactly ONCE — the moment this
-- succeeds, we lock in that reading as our baseline and never read
-- the game's timer text again. Everything after that (the live
-- countdown, and how long the competition has already been running)
-- is computed purely from elapsed real time since that one reading.
-- Safe to call repeatedly — it's a no-op once synced.
local function syncCompetitionStartOnce()
	if State.CompetitionEnd.synced then return true end
	local seconds = getWeeklyTimerSeconds()
	if seconds then
		State.CompetitionEnd.initialRemainingSeconds = seconds
		State.CompetitionEnd.initialSyncTime = os.time()
		State.CompetitionEnd.synced = true
		return true
	end
	return false -- game UI probably wasn't ready yet; caller can retry later
end

local WEEK_SECONDS = 7 * 86400

local function getCompetitionRemainingSeconds()
	if not State.CompetitionEnd.synced then return nil end
	local sinceSync = os.time() - State.CompetitionEnd.initialSyncTime
	return math.max(0, State.CompetitionEnd.initialRemainingSeconds - sinceSync)
end

-- How long (in seconds) the weekly competition has been running in
-- total — i.e. (7 days - remaining time at our first read) + however
-- long it's been since we made that read. This is what lets us turn
-- each member's current score into a real Hourly/Daily *average*
-- instead of a noisy live derivative.
local function getCompetitionElapsedSeconds()
	if not State.CompetitionEnd.synced then return nil end
	local elapsedBeforeWeJoined = WEEK_SECONDS - State.CompetitionEnd.initialRemainingSeconds
	local sinceSync = os.time() - State.CompetitionEnd.initialSyncTime
	return math.max(1, elapsedBeforeWeJoined + sinceSync) -- floor at 1s to avoid divide-by-zero
end

-- Reads the guild's total score and online member count from the
-- confirmed paths:
--   Content.GuildInfo.TotalContribution.Text
--   Content.OnlineCount.TextLabel.Text
-- Falls back to a recursive search for the final element's name if
-- the exact nested path doesn't resolve (e.g. the game restructures
-- GuildInfo, or Content hasn't finished populating on first read).
local guildStatsDebugPrinted = false

local function getGuildStats()
	local content = getContentFrame()
	if not content then return nil, nil end

	local totalObj = content
	for _, childName in ipairs(CONFIG.GuildTotalScorePath) do
		totalObj = totalObj and totalObj:FindFirstChild(childName)
	end
	if not totalObj then
		local lastName = CONFIG.GuildTotalScorePath[#CONFIG.GuildTotalScorePath]
		totalObj = content:FindFirstChild(lastName, true)
	end
	local totalScore = extractFirstNumber(readLabelText(totalObj))

	local onlineObj = content
	for _, childName in ipairs(CONFIG.OnlineCountPath) do
		onlineObj = onlineObj and onlineObj:FindFirstChild(childName)
	end
	if not onlineObj then
		local lastName = CONFIG.OnlineCountPath[#CONFIG.OnlineCountPath]
		onlineObj = content:FindFirstChild(lastName, true)
	end
	local onlineCount = extractFirstNumber(readLabelText(onlineObj))

	-- One-time diagnostic if either value still isn't resolving, so we
	-- can see exactly what was (or wasn't) found in the Output window.
	if not guildStatsDebugPrinted and (not totalScore or not onlineCount) then
		guildStatsDebugPrinted = true
		warn(string.format(
			"[GuildTracker] guild stats debug — totalObj: %s (text: %s) | onlineObj: %s (text: %s)",
			totalObj and totalObj:GetFullName() or "NOT FOUND",
			totalObj and tostring(readLabelText(totalObj)) or "n/a",
			onlineObj and onlineObj:GetFullName() or "NOT FOUND",
			onlineObj and tostring(readLabelText(onlineObj)) or "n/a"
		))
	end

	return totalScore, onlineCount
end

-- Attempts to find a plausible numeric score inside a member frame.
-- Confirmed structure: score is the .Text of a TextLabel, nested the
-- same way Username is (Username -> TextLabel).
--
-- Names we know are NOT the score, so the sibling scan skips them
-- even if their text happens to be numeric (e.g. a rank of "3").
local NonScoreSiblingNames = {
	Username = true, Rank = true, Position = true, Level = true,
	Icon = true, Avatar = true, Id = true, UserId = true,
}

local function getScore(memberFrame)
	local container = memberFrame:FindFirstChild("ContainerFrame")

	-- 1) Try the exact confirmed path first — most reliable.
	--    ContainerFrame.Contributions.Weekly.TextLabel
	local scorePathObj = memberFrame
	for _, childName in ipairs(CONFIG.ScorePath) do
		scorePathObj = scorePathObj and scorePathObj:FindFirstChild(childName)
	end
	if scorePathObj and scorePathObj:IsA("TextLabel") then
		local num = parseNumericText(scorePathObj.Text)
		if num then return num end
	end

	-- 2) Try known label names next — still reliable when they match.
	for _, guess in ipairs(CONFIG.ScoreLabelGuesses) do
		local found = memberFrame:FindFirstChild(guess, true)
		if found then
			local label = found:IsA("TextLabel") and found or found:FindFirstChild("TextLabel", true)
			if label and label:IsA("TextLabel") then
				local num = parseNumericText(label.Text)
				if num then return num end
			elseif found:IsA("NumberValue") or found:IsA("IntValue") then
				return found.Value
			end
		end
	end

	-- 3) Check ContainerFrame's other children (siblings of Username)
	--    for the same FolderName -> TextLabel pattern, skipping names
	--    we know aren't the score (Rank, Level, etc).
	if container then
		for _, sibling in ipairs(container:GetChildren()) do
			if not NonScoreSiblingNames[sibling.Name] then
				local label = sibling:IsA("TextLabel") and sibling or sibling:FindFirstChild("TextLabel", true)
				if label and label:IsA("TextLabel") then
					local num = parseNumericText(label.Text)
					if num then return num end
				end
			end
		end
	end

	-- 4) Fallback: scan all descendants for any TextLabel whose text
	--    is purely numeric (allow commas), skipping known non-score names.
	for _, desc in ipairs(memberFrame:GetDescendants()) do
		if desc:IsA("TextLabel") and not NonScoreSiblingNames[desc.Name] then
			local num = parseNumericText(desc.Text)
			if num then return num end
		elseif desc:IsA("IntValue") or desc:IsA("NumberValue") then
			return desc.Value
		end
	end

	return nil
end

local function getStatusColor(memberFrame)
	local obj = memberFrame
	for _, childName in ipairs(CONFIG.StatusPath) do
		obj = obj and obj:FindFirstChild(childName)
	end
	if obj then
		local ok, color = pcall(function() return obj.BackgroundColor3 end)
		if ok then return color end
	end
	return nil
end

local function scanGuildMembers()
	local scrollFrame = getScrollingFrame()
	local results = {}
	if not scrollFrame then return results end

	for _, child in ipairs(scrollFrame:GetChildren()) do
		if child.Name:match("^" .. CONFIG.MemberPrefix .. "%d+$") then
			local userId = extractUserId(child.Name)
			local username = getUsername(child)
			local score = getScore(child) -- may be nil if this read failed/glitched
			local statusColor = getStatusColor(child)
			if userId and username then
				table.insert(results, {
					userId = userId,
					name = username,
					score = score, -- IMPORTANT: stays nil on failure, never defaulted to 0
					statusColor = statusColor,
				})
			end
		end
	end
	return results
end

--============================================================
-- MEMBER DATA
--============================================================
local function ingestScan()
	local scanned = scanGuildMembers()
	local seenThisScan = {}

	for _, entry in ipairs(scanned) do
		seenThisScan[entry.userId] = true
		local rec = State.MemberData[entry.userId]
		if not rec then
			if entry.score then
				rec = {
					userId = entry.userId,
					name = entry.name,
					thumb = safeThumb(entry.userId),
					startScore = entry.score, -- baseline for "since executed"
					currentScore = entry.score,
					statusColor = entry.statusColor,
				}
				State.MemberData[entry.userId] = rec
			end
			-- if entry.score is nil on first sight, skip until a clean read comes in
		else
			rec.name = entry.name
			if entry.statusColor then
				rec.statusColor = entry.statusColor
			end
			-- Trust every successfully-parsed reading immediately — no
			-- rate-of-change gating here. (Hourly/Daily are computed
			-- separately from total elapsed competition time, so there's
			-- nothing here that needs a "plausible jump" filter, and
			-- gating currentScore updates on one was what caused the
			-- display to permanently freeze after a single false flag.)
			if entry.score then
				rec.currentScore = entry.score
			end
			-- if entry.score is nil this tick, keep showing rec.currentScore
			-- from the last good read instead of zeroing it out
		end
	end

	-- Prune anyone who no longer shows up in the live scan (e.g. left
	-- the guild) — otherwise their row lingers forever with stale data.
	for userId in pairs(State.MemberData) do
		if not seenThisScan[userId] then
			State.MemberData[userId] = nil
		end
	end
end

local function getSinceExecuted(rec)
	return rec.currentScore - rec.startScore
end

-- Hourly/Daily represent each member's AVERAGE pace since the weekly
-- competition began — currentScore divided by how long the
-- competition has actually been running (not how long this script has
-- been open). This is what fixes the "daily bigger than total score"
-- problem: a session-based version divides by however many seconds
-- you've had the UI open, so one early lucky burst (say +75 in the
-- first 20 seconds) gets linearly projected out to a full day —
-- 75 * (86400/20) is a huge, meaningless number. The competition has
-- typically already been running for many hours (often days) by the
-- time we read the countdown, so dividing by THAT is far more stable:
-- one burst gets diluted across all those hours instead of dominating
-- a tiny window.
--
-- Returns nil until we've successfully synced the competition timer
-- (see syncCompetitionStartOnce) — there's no reliable elapsed time
-- to divide by before that.
local function getHourlyEstimate(rec)
	local elapsed = getCompetitionElapsedSeconds()
	if not elapsed then return nil end
	local elapsedHours = elapsed / 3600
	if elapsedHours <= 0 then return nil end
	return rec.currentScore / elapsedHours
end

local function getDailyEstimate(rec)
	local elapsed = getCompetitionElapsedSeconds()
	if not elapsed then return nil end
	local elapsedDays = elapsed / 86400
	if elapsedDays <= 0 then return nil end
	return rec.currentScore / elapsedDays
end

--============================================================
-- OPTIONAL SERVER SYNC (graceful no-op if not present)
--============================================================
local SyncRemote = ReplicatedStorage:FindFirstChild("GuildTrackerSync")

local function requestSavedBaselines()
	if not SyncRemote then return end
	local ok, saved = pcall(function()
		return SyncRemote:InvokeServer("GetBaselines")
	end)
	if ok and typeof(saved) == "table" then
		for userIdStr, savedScore in pairs(saved) do
			local userId = tonumber(userIdStr)
			if userId and State.MemberData[userId] then
				State.MemberData[userId].startScore = savedScore
			end
		end
	end
end

local function pushBaselines()
	if not SyncRemote then return end
	local payload = {}
	for userId, rec in pairs(State.MemberData) do
		payload[tostring(userId)] = rec.currentScore
	end
	pcall(function()
		SyncRemote:InvokeServer("SaveBaselines", payload)
	end)
end

--============================================================
-- SCREEN GUI ROOT
--============================================================
local existing = PlayerGui:FindFirstChild("GuildTrackerUI")
if existing then existing:Destroy() end

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "GuildTrackerUI"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.IgnoreGuiInset = true
ScreenGui.DisplayOrder = 999
ScreenGui.Parent = PlayerGui

--============================================================
-- MAIN WINDOW
--============================================================
local MainFrame = Instance.new("Frame")
MainFrame.Name = "MainFrame"
MainFrame.Size = UDim2.new(0, 560, 0, 420)
MainFrame.Position = UDim2.new(0.5, -280, 0.5, -210)
MainFrame.BackgroundColor3 = State.Theme.Background
MainFrame.BorderSizePixel = 0
MainFrame.ClipsDescendants = true
MainFrame.Parent = ScreenGui
corner(MainFrame, 14)
stroke(MainFrame, State.Theme.Stroke, 1)

-- Responsive sizing for mobile
-- IMPORTANT: MainFrame.Size gets tweened down to (0,0,0,0) when
-- minimized, and Tweens actually mutate the real property value —
-- so MainFrame.Size can NOT be trusted afterward to know what size
-- to restore to. We track the real "expanded" size here instead.
local ExpandedMainFrameSize = UDim2.new(0, 560, 0, 420)

local function applyResponsiveSize()
	local viewport = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(1280, 720)
	if viewport.X < 600 then
		ExpandedMainFrameSize = UDim2.new(0.94, 0, 0.7, 0)
		MainFrame.Position = UDim2.new(0.03, 0, 0.15, 0)
	else
		ExpandedMainFrameSize = UDim2.new(0, 560, 0, 420)
		MainFrame.Position = UDim2.new(0.5, -280, 0.5, -210)
	end
	-- Only actually resize the live frame if it's not currently
	-- minimized — otherwise this would pop it back to full size
	-- (invisibly, since Visible is false) and fight with the
	-- minimize/restore tweens.
	if not State.Minimized then
		MainFrame.Size = ExpandedMainFrameSize
	end
end
applyResponsiveSize()
if workspace.CurrentCamera then
	workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(applyResponsiveSize)
end

-- Drop shadow
local Shadow = Instance.new("ImageLabel")
Shadow.Name = "Shadow"
Shadow.BackgroundTransparency = 1
Shadow.Image = "rbxasset://textures/ui/TextBox/dropshadow.png"
Shadow.ScaleType = Enum.ScaleType.Slice
Shadow.SliceCenter = Rect.new(10, 10, 118, 118)
Shadow.Size = UDim2.new(1, 40, 1, 40)
Shadow.Position = UDim2.new(0, -20, 0, -20)
Shadow.ImageTransparency = 0.5
Shadow.ImageColor3 = Color3.new(0, 0, 0)
Shadow.ZIndex = 0
Shadow.Parent = MainFrame

--============================================================
-- TITLE BAR
--============================================================
local TitleBar = Instance.new("Frame")
TitleBar.Name = "TitleBar"
TitleBar.Size = UDim2.new(1, 0, 0, 46)
TitleBar.BackgroundColor3 = State.Theme.Panel
TitleBar.BorderSizePixel = 0
TitleBar.Parent = MainFrame
corner(TitleBar, 14)

-- mask the bottom corners of the title bar so it looks flush
local TitleMask = Instance.new("Frame")
TitleMask.Size = UDim2.new(1, 0, 0, 14)
TitleMask.Position = UDim2.new(0, 0, 1, -14)
TitleMask.BackgroundColor3 = State.Theme.Panel
TitleMask.BorderSizePixel = 0
TitleMask.ZIndex = TitleBar.ZIndex
TitleMask.Parent = TitleBar

local TitleLabel = Instance.new("TextLabel")
TitleLabel.BackgroundTransparency = 1
TitleLabel.Position = UDim2.new(0, 16, 0, 0)
TitleLabel.Size = UDim2.new(1, -140, 1, 0)
TitleLabel.Font = Enum.Font.GothamBold
TitleLabel.Text = "Guild Tracker"
TitleLabel.TextColor3 = State.Theme.Text
TitleLabel.TextSize = 18
TitleLabel.TextXAlignment = Enum.TextXAlignment.Left
TitleLabel.Parent = TitleBar

local function makeTitleButton(name, glyph, xOffset)
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = UDim2.new(0, 30, 0, 30)
	btn.Position = UDim2.new(1, xOffset, 0.5, -15)
	btn.BackgroundColor3 = State.Theme.PanelAlt
	btn.Text = glyph
	btn.Font = Enum.Font.GothamBold
	btn.TextSize = 16
	btn.TextColor3 = State.Theme.Text
	btn.AutoButtonColor = false
	btn.Parent = TitleBar
	corner(btn, 8)
	return btn
end

local CloseButton    = makeTitleButton("CloseButton", "X", -40)
local MinimizeButton = makeTitleButton("MinimizeButton", "-", -78)

for _, btn in ipairs({CloseButton, MinimizeButton}) do
	btn.MouseEnter:Connect(function() tween(btn, {BackgroundColor3 = State.Theme.Accent}, 0.15) end)
	btn.MouseLeave:Connect(function() tween(btn, {BackgroundColor3 = State.Theme.PanelAlt}, 0.15) end)
	btn.MouseButton1Down:Connect(function() tween(btn, {Size = UDim2.new(0, 26, 0, 26)}, 0.08) end)
	btn.MouseButton1Up:Connect(function() tween(btn, {Size = UDim2.new(0, 30, 0, 30)}, 0.08) end)
end

--============================================================
-- TAB BAR
--============================================================
local TabBar = Instance.new("Frame")
TabBar.Name = "TabBar"
TabBar.Size = UDim2.new(1, -20, 0, 38)
TabBar.Position = UDim2.new(0, 10, 0, 54)
TabBar.BackgroundColor3 = State.Theme.PanelAlt
TabBar.BorderSizePixel = 0
TabBar.Parent = MainFrame
corner(TabBar, 10)

local TabLayout = Instance.new("UIListLayout")
TabLayout.FillDirection = Enum.FillDirection.Horizontal
TabLayout.SortOrder = Enum.SortOrder.LayoutOrder
TabLayout.Padding = UDim.new(0, 4)
TabLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
TabLayout.VerticalAlignment = Enum.VerticalAlignment.Center
TabLayout.Parent = TabBar
padding(TabBar, 4)

local TabButtons = {}
local Pages = {}

local TabNames = {"Home", "List", "View", "Settings"}

--============================================================
-- CONTENT AREA
--============================================================
local ContentArea = Instance.new("Frame")
ContentArea.Name = "ContentArea"
ContentArea.Size = UDim2.new(1, -20, 1, -104)
ContentArea.Position = UDim2.new(0, 10, 0, 100)
ContentArea.BackgroundTransparency = 1
ContentArea.ClipsDescendants = true
ContentArea.Parent = MainFrame

local function createTabButton(tabName, order)
	local btn = Instance.new("TextButton")
	btn.Name = tabName .. "Tab"
	btn.Size = UDim2.new(0, 0, 1, 0)
	btn.AutomaticSize = Enum.AutomaticSize.X
	btn.LayoutOrder = order
	btn.BackgroundColor3 = State.Theme.PanelAlt
	btn.AutoButtonColor = false
	btn.Text = ""
	btn.Parent = TabBar
	corner(btn, 8)

	local lbl = Instance.new("TextLabel")
	lbl.BackgroundTransparency = 1
	lbl.Size = UDim2.new(1, 0, 1, 0)
	lbl.Font = Enum.Font.GothamMedium
	lbl.Text = tabName
	lbl.TextSize = 14
	lbl.TextColor3 = State.Theme.SubText
	lbl.Parent = btn
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 16)
	pad.PaddingRight = UDim.new(0, 16)
	pad.Parent = btn

	TabButtons[tabName] = {button = btn, label = lbl}
	return btn
end

for i, name in ipairs(TabNames) do
	createTabButton(name, i)
end

local function setActiveTab(tabName, silent)
	State.CurrentTab = tabName
	for name, refs in pairs(TabButtons) do
		local active = name == tabName
		tween(refs.button, {BackgroundColor3 = active and State.Theme.Accent or State.Theme.PanelAlt}, 0.15)
		tween(refs.label, {TextColor3 = active and Color3.new(1,1,1) or State.Theme.SubText}, 0.15)
	end
	for name, page in pairs(Pages) do
		page.Visible = (name == tabName)
	end
	if not silent then
		playClick()
	end
end

--============================================================
-- SCROLLING LIST HELPER (used by List + View tabs)
--============================================================
local function newScrollingPage(name)
	local page = Instance.new("ScrollingFrame")
	page.Name = name .. "Page"
	page.Size = UDim2.new(1, 0, 1, 0)
	page.BackgroundTransparency = 1
	page.BorderSizePixel = 0
	page.ScrollBarThickness = 5
	page.ScrollBarImageColor3 = State.Theme.Accent
	page.CanvasSize = UDim2.new(0, 0, 0, 0)
	page.AutomaticCanvasSize = Enum.AutomaticSize.Y
	page.Visible = false
	page.Parent = ContentArea

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 8)
	layout.Parent = page

	Pages[name] = page
	return page, layout
end

--============================================================
-- HOME TAB
--============================================================
local HomePage, HomeLayout = newScrollingPage("Home")
HomeLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center

local WelcomeCard = Instance.new("Frame")
WelcomeCard.Name = "WelcomeCard"
WelcomeCard.Size = UDim2.new(1, 0, 0, 130)
WelcomeCard.BackgroundColor3 = State.Theme.Panel
WelcomeCard.BorderSizePixel = 0
WelcomeCard.LayoutOrder = 1
WelcomeCard.Parent = HomePage
corner(WelcomeCard, 12)
stroke(WelcomeCard, State.Theme.Stroke)

local ProfileImage = Instance.new("ImageLabel")
ProfileImage.Name = "ProfileImage"
ProfileImage.Size = UDim2.new(0, 84, 0, 84)
ProfileImage.Position = UDim2.new(0, 16, 0.5, -42)
ProfileImage.BackgroundColor3 = State.Theme.PanelAlt
ProfileImage.Image = safeThumb(LocalPlayer.UserId)
ProfileImage.Parent = WelcomeCard
corner(ProfileImage, 42)
stroke(ProfileImage, State.Theme.Accent, 2)

local WelcomeLabel = Instance.new("TextLabel")
WelcomeLabel.BackgroundTransparency = 1
WelcomeLabel.Position = UDim2.new(0, 116, 0, 18)
WelcomeLabel.Size = UDim2.new(1, -132, 0, 30)
WelcomeLabel.Font = Enum.Font.GothamBold
WelcomeLabel.TextSize = 20
WelcomeLabel.TextColor3 = State.Theme.Text
WelcomeLabel.TextXAlignment = Enum.TextXAlignment.Left
WelcomeLabel.Text = "Welcome back, " .. LocalPlayer.DisplayName .. "!"
WelcomeLabel.Parent = WelcomeCard

local SubWelcome = Instance.new("TextLabel")
SubWelcome.BackgroundTransparency = 1
SubWelcome.Position = UDim2.new(0, 116, 0, 48)
SubWelcome.Size = UDim2.new(1, -132, 0, 22)
SubWelcome.Font = Enum.Font.Gotham
SubWelcome.TextSize = 14
SubWelcome.TextColor3 = State.Theme.SubText
SubWelcome.TextXAlignment = Enum.TextXAlignment.Left
SubWelcome.Text = "@" .. LocalPlayer.Name
SubWelcome.Parent = WelcomeCard

local ScoreLabel = Instance.new("TextLabel")
ScoreLabel.Name = "ScoreLabel"
ScoreLabel.BackgroundTransparency = 1
ScoreLabel.Position = UDim2.new(0, 116, 0, 76)
ScoreLabel.Size = UDim2.new(1, -132, 0, 36)
ScoreLabel.Font = Enum.Font.GothamBold
ScoreLabel.TextSize = 26
ScoreLabel.TextColor3 = State.Theme.Accent
ScoreLabel.TextXAlignment = Enum.TextXAlignment.Left
ScoreLabel.Text = "Score: —"
ScoreLabel.Parent = WelcomeCard

local StatsRow = Instance.new("Frame")
StatsRow.Name = "StatsRow"
StatsRow.Size = UDim2.new(1, 0, 0, 90)
StatsRow.BackgroundTransparency = 1
StatsRow.LayoutOrder = 2
StatsRow.Parent = HomePage

local StatsLayout = Instance.new("UIListLayout")
StatsLayout.FillDirection = Enum.FillDirection.Horizontal
StatsLayout.Padding = UDim.new(0, 8)
StatsLayout.Parent = StatsRow

local function makeStatCard(labelText)
	local card = Instance.new("Frame")
	card.Size = UDim2.new(0.333, -6, 1, 0)
	card.BackgroundColor3 = State.Theme.Panel
	card.Parent = StatsRow
	corner(card, 10)
	stroke(card, State.Theme.Stroke)

	local title = Instance.new("TextLabel")
	title.BackgroundTransparency = 1
	title.Size = UDim2.new(1, -16, 0, 20)
	title.Position = UDim2.new(0, 8, 0, 10)
	title.Font = Enum.Font.GothamMedium
	title.TextSize = 12
	title.TextColor3 = State.Theme.SubText
	title.Text = labelText
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Parent = card

	local value = Instance.new("TextLabel")
	value.Name = "Value"
	value.BackgroundTransparency = 1
	value.Size = UDim2.new(1, -16, 0, 34)
	value.Position = UDim2.new(0, 8, 0, 32)
	value.Font = Enum.Font.GothamBold
	value.TextSize = 18
	value.TextColor3 = State.Theme.Text
	value.Text = "—"
	value.TextXAlignment = Enum.TextXAlignment.Left
	value.Parent = card

	return card, value
end

local _, SinceExecValue = makeStatCard("Since Executed")
local _, HourlyValue    = makeStatCard("Hourly (week avg)")
local _, DailyValue     = makeStatCard("Daily (week avg)")

--============================================================
-- HOME TAB — Guild-wide stats (total score + online count)
--============================================================
local GuildStatsRow = Instance.new("Frame")
GuildStatsRow.Name = "GuildStatsRow"
GuildStatsRow.Size = UDim2.new(1, 0, 0, 78)
GuildStatsRow.BackgroundTransparency = 1
GuildStatsRow.LayoutOrder = 3
GuildStatsRow.Parent = HomePage

local GuildStatsLayout = Instance.new("UIListLayout")
GuildStatsLayout.FillDirection = Enum.FillDirection.Horizontal
GuildStatsLayout.Padding = UDim.new(0, 8)
GuildStatsLayout.Parent = GuildStatsRow

-- Guild total score card — decorated with a trophy glyph + a subtle
-- gold gradient accent bar along the top.
local GuildScoreCard = Instance.new("Frame")
GuildScoreCard.Size = UDim2.new(0.5, -4, 1, 0)
GuildScoreCard.BackgroundColor3 = State.Theme.Panel
GuildScoreCard.Parent = GuildStatsRow
corner(GuildScoreCard, 10)
stroke(GuildScoreCard, State.Theme.Stroke)

local GuildScoreAccent = Instance.new("Frame")
GuildScoreAccent.Size = UDim2.new(1, 0, 0, 3)
GuildScoreAccent.BorderSizePixel = 0
GuildScoreAccent.BackgroundColor3 = Color3.fromRGB(249, 209, 0) -- gold
GuildScoreAccent.Parent = GuildScoreCard
corner(GuildScoreAccent, 2)

local GuildScoreIcon = Instance.new("TextLabel")
GuildScoreIcon.BackgroundTransparency = 1
GuildScoreIcon.Position = UDim2.new(0, 10, 0, 12)
GuildScoreIcon.Size = UDim2.new(0, 28, 0, 28)
GuildScoreIcon.Font = Enum.Font.GothamBold
GuildScoreIcon.TextSize = 20
GuildScoreIcon.Text = "🏆"
GuildScoreIcon.Parent = GuildScoreCard

local GuildScoreTitle = Instance.new("TextLabel")
GuildScoreTitle.BackgroundTransparency = 1
GuildScoreTitle.Position = UDim2.new(0, 42, 0, 10)
GuildScoreTitle.Size = UDim2.new(1, -52, 0, 18)
GuildScoreTitle.Font = Enum.Font.GothamMedium
GuildScoreTitle.TextSize = 12
GuildScoreTitle.TextColor3 = State.Theme.SubText
GuildScoreTitle.TextXAlignment = Enum.TextXAlignment.Left
GuildScoreTitle.Text = "Guild Total Score"
GuildScoreTitle.Parent = GuildScoreCard

local GuildScoreValue = Instance.new("TextLabel")
GuildScoreValue.BackgroundTransparency = 1
GuildScoreValue.Position = UDim2.new(0, 42, 0, 28)
GuildScoreValue.Size = UDim2.new(1, -52, 0, 26)
GuildScoreValue.Font = Enum.Font.GothamBold
GuildScoreValue.TextSize = 18
GuildScoreValue.TextColor3 = State.Theme.Text
GuildScoreValue.TextXAlignment = Enum.TextXAlignment.Left
GuildScoreValue.Text = "—"
GuildScoreValue.Parent = GuildScoreCard

-- Online count card — decorated with a pulsing green status dot.
local OnlineCard = Instance.new("Frame")
OnlineCard.Size = UDim2.new(0.5, -4, 1, 0)
OnlineCard.BackgroundColor3 = State.Theme.Panel
OnlineCard.Parent = GuildStatsRow
corner(OnlineCard, 10)
stroke(OnlineCard, State.Theme.Stroke)

local OnlineDot = Instance.new("Frame")
OnlineDot.Size = UDim2.new(0, 12, 0, 12)
OnlineDot.Position = UDim2.new(0, 12, 0, 14)
OnlineDot.BackgroundColor3 = State.Theme.Good
OnlineDot.Parent = OnlineCard
corner(OnlineDot, 6)
stroke(OnlineDot, Color3.new(1, 1, 1), 1)

-- gentle pulse animation to draw the eye, like a "live" indicator
task.spawn(function()
	while OnlineDot.Parent do
		tween(OnlineDot, {BackgroundTransparency = 0.4}, 0.9, Enum.EasingStyle.Sine)
		task.wait(0.9)
		tween(OnlineDot, {BackgroundTransparency = 0}, 0.9, Enum.EasingStyle.Sine)
		task.wait(0.9)
	end
end)

local OnlineTitle = Instance.new("TextLabel")
OnlineTitle.BackgroundTransparency = 1
OnlineTitle.Position = UDim2.new(0, 34, 0, 10)
OnlineTitle.Size = UDim2.new(1, -44, 0, 18)
OnlineTitle.Font = Enum.Font.GothamMedium
OnlineTitle.TextSize = 12
OnlineTitle.TextColor3 = State.Theme.SubText
OnlineTitle.TextXAlignment = Enum.TextXAlignment.Left
OnlineTitle.Text = "Members Online"
OnlineTitle.Parent = OnlineCard

local OnlineValue = Instance.new("TextLabel")
OnlineValue.BackgroundTransparency = 1
OnlineValue.Position = UDim2.new(0, 34, 0, 28)
OnlineValue.Size = UDim2.new(1, -44, 0, 26)
OnlineValue.Font = Enum.Font.GothamBold
OnlineValue.TextSize = 18
OnlineValue.TextColor3 = State.Theme.Text
OnlineValue.TextXAlignment = Enum.TextXAlignment.Left
OnlineValue.Text = "—"
OnlineValue.Parent = OnlineCard

--============================================================
-- HOME TAB — Elapsed session time + Weekly competition countdown
--============================================================
local SessionRow = Instance.new("Frame")
SessionRow.Name = "SessionRow"
SessionRow.Size = UDim2.new(1, 0, 0, 78)
SessionRow.BackgroundTransparency = 1
SessionRow.LayoutOrder = 4
SessionRow.Parent = HomePage

local SessionLayout = Instance.new("UIListLayout")
SessionLayout.FillDirection = Enum.FillDirection.Horizontal
SessionLayout.Padding = UDim.new(0, 8)
SessionLayout.Parent = SessionRow

-- Elapsed time card
local ElapsedCard = Instance.new("Frame")
ElapsedCard.Size = UDim2.new(0.5, -4, 1, 0)
ElapsedCard.BackgroundColor3 = State.Theme.Panel
ElapsedCard.Parent = SessionRow
corner(ElapsedCard, 10)
stroke(ElapsedCard, State.Theme.Stroke)

local ElapsedIcon = Instance.new("TextLabel")
ElapsedIcon.BackgroundTransparency = 1
ElapsedIcon.Position = UDim2.new(0, 10, 0, 12)
ElapsedIcon.Size = UDim2.new(0, 28, 0, 28)
ElapsedIcon.Font = Enum.Font.GothamBold
ElapsedIcon.TextSize = 20
ElapsedIcon.Text = "⏱️"
ElapsedIcon.Parent = ElapsedCard

local ElapsedTitle = Instance.new("TextLabel")
ElapsedTitle.BackgroundTransparency = 1
ElapsedTitle.Position = UDim2.new(0, 42, 0, 10)
ElapsedTitle.Size = UDim2.new(1, -52, 0, 18)
ElapsedTitle.Font = Enum.Font.GothamMedium
ElapsedTitle.TextSize = 12
ElapsedTitle.TextColor3 = State.Theme.SubText
ElapsedTitle.TextXAlignment = Enum.TextXAlignment.Left
ElapsedTitle.Text = "Elapsed"
ElapsedTitle.Parent = ElapsedCard

local ElapsedValue = Instance.new("TextLabel")
ElapsedValue.BackgroundTransparency = 1
ElapsedValue.Position = UDim2.new(0, 42, 0, 28)
ElapsedValue.Size = UDim2.new(1, -52, 0, 26)
ElapsedValue.Font = Enum.Font.GothamBold
ElapsedValue.TextSize = 16
ElapsedValue.TextColor3 = State.Theme.Text
ElapsedValue.TextXAlignment = Enum.TextXAlignment.Left
ElapsedValue.Text = "0m 00s"
ElapsedValue.Parent = ElapsedCard

-- Weekly competition countdown card
local CountdownCard = Instance.new("Frame")
CountdownCard.Size = UDim2.new(0.5, -4, 1, 0)
CountdownCard.BackgroundColor3 = State.Theme.Panel
CountdownCard.Parent = SessionRow
corner(CountdownCard, 10)
stroke(CountdownCard, State.Theme.Stroke)

local CountdownIcon = Instance.new("TextLabel")
CountdownIcon.BackgroundTransparency = 1
CountdownIcon.Position = UDim2.new(0, 10, 0, 12)
CountdownIcon.Size = UDim2.new(0, 28, 0, 28)
CountdownIcon.Font = Enum.Font.GothamBold
CountdownIcon.TextSize = 20
CountdownIcon.Text = "⏳"
CountdownIcon.Parent = CountdownCard

local CountdownTitle = Instance.new("TextLabel")
CountdownTitle.BackgroundTransparency = 1
CountdownTitle.Position = UDim2.new(0, 42, 0, 10)
CountdownTitle.Size = UDim2.new(1, -52, 0, 18)
CountdownTitle.Font = Enum.Font.GothamMedium
CountdownTitle.TextSize = 12
CountdownTitle.TextColor3 = State.Theme.SubText
CountdownTitle.TextXAlignment = Enum.TextXAlignment.Left
CountdownTitle.Text = "Weekly Reset In"
CountdownTitle.Parent = CountdownCard

local CountdownValue = Instance.new("TextLabel")
CountdownValue.BackgroundTransparency = 1
CountdownValue.Position = UDim2.new(0, 42, 0, 28)
CountdownValue.Size = UDim2.new(1, -52, 0, 26)
CountdownValue.Font = Enum.Font.GothamBold
CountdownValue.TextSize = 16
CountdownValue.TextColor3 = State.Theme.Text
CountdownValue.TextXAlignment = Enum.TextXAlignment.Left
CountdownValue.Text = "—"
CountdownValue.Parent = CountdownCard

--============================================================
-- HOME TAB — Week progress bar
--============================================================
local WeekProgressCard = Instance.new("Frame")
WeekProgressCard.Name = "WeekProgressCard"
WeekProgressCard.Size = UDim2.new(1, 0, 0, 54)
WeekProgressCard.BackgroundColor3 = State.Theme.Panel
WeekProgressCard.LayoutOrder = 5
WeekProgressCard.Parent = HomePage
corner(WeekProgressCard, 10)
stroke(WeekProgressCard, State.Theme.Stroke)

local WeekProgressLabel = Instance.new("TextLabel")
WeekProgressLabel.BackgroundTransparency = 1
WeekProgressLabel.Position = UDim2.new(0, 12, 0, 8)
WeekProgressLabel.Size = UDim2.new(1, -24, 0, 16)
WeekProgressLabel.Font = Enum.Font.GothamMedium
WeekProgressLabel.TextSize = 12
WeekProgressLabel.TextColor3 = State.Theme.SubText
WeekProgressLabel.TextXAlignment = Enum.TextXAlignment.Left
WeekProgressLabel.Text = "Week Progress"
WeekProgressLabel.Parent = WeekProgressCard

local WeekProgressTrack = Instance.new("Frame")
WeekProgressTrack.Size = UDim2.new(1, -24, 0, 10)
WeekProgressTrack.Position = UDim2.new(0, 12, 0, 30)
WeekProgressTrack.BackgroundColor3 = State.Theme.PanelAlt
WeekProgressTrack.Parent = WeekProgressCard
corner(WeekProgressTrack, 5)

local WeekProgressFill = Instance.new("Frame")
WeekProgressFill.Size = UDim2.new(0, 0, 1, 0)
WeekProgressFill.BackgroundColor3 = State.Theme.Accent
WeekProgressFill.Parent = WeekProgressTrack
corner(WeekProgressFill, 5)

local WeekProgressPercent = Instance.new("TextLabel")
WeekProgressPercent.BackgroundTransparency = 1
WeekProgressPercent.Position = UDim2.new(1, -60, 0, 8)
WeekProgressPercent.Size = UDim2.new(0, 60, 0, 16)
WeekProgressPercent.Font = Enum.Font.GothamBold
WeekProgressPercent.TextSize = 12
WeekProgressPercent.TextColor3 = State.Theme.Accent
WeekProgressPercent.TextXAlignment = Enum.TextXAlignment.Right
WeekProgressPercent.Text = "—"
WeekProgressPercent.Parent = WeekProgressCard

-- Small visible proof that the background refresh loop is actually
-- running — ticks every second so it's obvious at a glance.
local LastSyncedLabel = Instance.new("TextLabel")
LastSyncedLabel.Name = "LastSyncedLabel"
LastSyncedLabel.BackgroundTransparency = 1
LastSyncedLabel.Size = UDim2.new(1, 0, 0, 16)
LastSyncedLabel.LayoutOrder = 6
LastSyncedLabel.Font = Enum.Font.Gotham
LastSyncedLabel.TextSize = 11
LastSyncedLabel.TextColor3 = State.Theme.SubText
LastSyncedLabel.TextXAlignment = Enum.TextXAlignment.Center
LastSyncedLabel.Text = "Syncing..."
LastSyncedLabel.Parent = HomePage

--============================================================
-- LIST TAB (guild members, scores, buttons)
--============================================================
local ListPage, ListLayout = newScrollingPage("List")

local SearchBox = Instance.new("TextBox")
SearchBox.Name = "SearchBox"
SearchBox.Size = UDim2.new(1, 0, 0, 36)
SearchBox.LayoutOrder = 0
SearchBox.BackgroundColor3 = State.Theme.PanelAlt
SearchBox.PlaceholderText = "Search members..."
SearchBox.PlaceholderColor3 = State.Theme.SubText
SearchBox.Text = ""
SearchBox.Font = Enum.Font.Gotham
SearchBox.TextSize = 14
SearchBox.TextColor3 = State.Theme.Text
SearchBox.ClearTextOnFocus = false
SearchBox.Parent = ListPage
corner(SearchBox, 8)
padding(SearchBox, 10)

SearchBox:GetPropertyChangedSignal("Text"):Connect(function()
	State.ListFilter = SearchBox.Text
	if renderList then renderList() end
end)

local memberRowRefs = {} -- userId -> ui refs

local function createMemberRow(rec)
	local row = Instance.new("Frame")
	row.Name = "Row_" .. rec.userId
	row.Size = UDim2.new(1, 0, 0, 96)
	row.BackgroundColor3 = State.Theme.Panel
	row.Parent = ListPage
	corner(row, 10)
	stroke(row, State.Theme.Stroke)

	local pic = Instance.new("ImageLabel")
	pic.Size = UDim2.new(0, 56, 0, 56)
	pic.Position = UDim2.new(0, 12, 0.5, -28)
	pic.BackgroundColor3 = State.Theme.PanelAlt
	pic.Image = rec.thumb
	pic.Parent = row
	corner(pic, 28)

	local statusDot = Instance.new("Frame")
	statusDot.Name = "StatusDot"
	statusDot.Size = UDim2.new(0, 16, 0, 16)
	statusDot.Position = UDim2.new(1, -16, 1, -16)
	statusDot.BackgroundColor3 = rec.statusColor or State.Theme.SubText
	statusDot.ZIndex = 2
	statusDot.Parent = pic
	corner(statusDot, 8)
	stroke(statusDot, State.Theme.Panel, 2)

	local nameLbl = Instance.new("TextLabel")
	nameLbl.BackgroundTransparency = 1
	nameLbl.Position = UDim2.new(0, 78, 0, 8)
	nameLbl.Size = UDim2.new(0, 160, 0, 24)
	nameLbl.Font = Enum.Font.GothamBold
	nameLbl.TextSize = 15
	nameLbl.TextColor3 = State.Theme.Text
	nameLbl.TextXAlignment = Enum.TextXAlignment.Left
	nameLbl.Text = rec.name
	nameLbl.Parent = row

	-- three metric buttons + score-under labels
	local btnHolder = Instance.new("Frame")
	btnHolder.BackgroundTransparency = 1
	btnHolder.Position = UDim2.new(0, 78, 0, 36)
	btnHolder.Size = UDim2.new(1, -90, 0, 52)
	btnHolder.Parent = row

	local btnLayout = Instance.new("UIListLayout")
	btnLayout.FillDirection = Enum.FillDirection.Horizontal
	btnLayout.Padding = UDim.new(0, 6)
	btnLayout.Parent = btnHolder

	local metricRefs = {}
	local function metricButton(label)
		local holder = Instance.new("Frame")
		holder.Size = UDim2.new(0, 130, 1, 0)
		holder.BackgroundTransparency = 1
		holder.Parent = btnHolder

		local b = Instance.new("TextButton")
		b.Size = UDim2.new(1, 0, 0, 26)
		b.BackgroundColor3 = State.Theme.PanelAlt
		b.AutoButtonColor = false
		b.Font = Enum.Font.GothamMedium
		b.TextSize = 12
		b.TextColor3 = State.Theme.Text
		b.Text = label
		b.Parent = holder
		corner(b, 6)

		local val = Instance.new("TextLabel")
		val.BackgroundTransparency = 1
		val.Size = UDim2.new(1, 0, 0, 20)
		val.Position = UDim2.new(0, 0, 0, 28)
		val.Font = Enum.Font.GothamBold
		val.TextSize = 13
		val.TextColor3 = State.Theme.SubText
		val.Text = "—"
		val.Parent = holder

		b.MouseEnter:Connect(function() tween(b, {BackgroundColor3 = State.Theme.Accent}, 0.15) end)
		b.MouseLeave:Connect(function() tween(b, {BackgroundColor3 = State.Theme.PanelAlt}, 0.15) end)

		metricRefs[label] = val
		return b
	end

	metricButton("Since Executed")
	metricButton("Hourly")
	metricButton("Daily")

	memberRowRefs[rec.userId] = {row = row, metrics = metricRefs, statusDot = statusDot, nameLbl = nameLbl}
	return row
end

--============================================================
-- VIEW TAB (compact full list view)
--============================================================
local ViewPage, ViewLayout = newScrollingPage("View")

-- Determines online/offline from the mirrored status dot color using
-- the common convention that online indicators lean green and
-- offline/away indicators lean red or gray.
local function isOnlineColor(color)
	if not color then return false end
	return color.G > color.R and color.G > 0.35
end

local FilterBar = Instance.new("Frame")
FilterBar.Name = "FilterBar"
FilterBar.Size = UDim2.new(1, 0, 0, 32)
FilterBar.BackgroundTransparency = 1
FilterBar.LayoutOrder = 0
FilterBar.Parent = ViewPage

local FilterBarLayout = Instance.new("UIListLayout")
FilterBarLayout.FillDirection = Enum.FillDirection.Horizontal
FilterBarLayout.Padding = UDim.new(0, 6)
FilterBarLayout.Parent = FilterBar

local viewFilterButtons = {}

local function createFilterPill(key, label, order)
	local btn = Instance.new("TextButton")
	btn.Name = key .. "FilterBtn"
	btn.Size = UDim2.new(0, 0, 1, 0)
	btn.AutomaticSize = Enum.AutomaticSize.X
	btn.LayoutOrder = order
	btn.BackgroundColor3 = State.Theme.PanelAlt
	btn.AutoButtonColor = false
	btn.Font = Enum.Font.GothamMedium
	btn.TextSize = 12
	btn.TextColor3 = State.Theme.SubText
	btn.Text = label
	btn.Parent = FilterBar
	corner(btn, 8)
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 10)
	pad.PaddingRight = UDim.new(0, 10)
	pad.Parent = btn

	btn.MouseEnter:Connect(function()
		if viewFilterButtons[key] and not viewFilterButtons[key].active then
			tween(btn, {BackgroundColor3 = State.Theme.AccentDim}, 0.12)
		end
	end)
	btn.MouseLeave:Connect(function()
		if viewFilterButtons[key] and not viewFilterButtons[key].active then
			tween(btn, {BackgroundColor3 = State.Theme.PanelAlt}, 0.12)
		end
	end)

	viewFilterButtons[key] = {button = btn, active = false}
	return btn
end

local sortHighLowBtn = createFilterPill("sortHighLow", "High → Low", 1)
local sortLowHighBtn = createFilterPill("sortLowHigh", "Low → High", 2)
local onlineOnlyBtn = createFilterPill("online", "🟢 Online", 3)
local offlineOnlyBtn = createFilterPill("offline", "🔴 Offline", 4)

local function setPillActive(key, active)
	local entry = viewFilterButtons[key]
	if not entry then return end
	entry.active = active
	tween(entry.button, {BackgroundColor3 = active and State.Theme.Accent or State.Theme.PanelAlt}, 0.15)
	tween(entry.button, {TextColor3 = active and Color3.new(1, 1, 1) or State.Theme.SubText}, 0.15)
end

local function refreshFilterPillStates()
	setPillActive("sortHighLow", not State.ViewSortAscending)
	setPillActive("sortLowHigh", State.ViewSortAscending)
	setPillActive("online", State.ViewStatusFilter == "online")
	setPillActive("offline", State.ViewStatusFilter == "offline")
end

sortHighLowBtn.MouseButton1Click:Connect(function()
	playClick()
	State.ViewSortAscending = false
	refreshFilterPillStates()
	if renderView then renderView(true) end
end)

sortLowHighBtn.MouseButton1Click:Connect(function()
	playClick()
	State.ViewSortAscending = true
	refreshFilterPillStates()
	if renderView then renderView(true) end
end)

onlineOnlyBtn.MouseButton1Click:Connect(function()
	playClick()
	State.ViewStatusFilter = (State.ViewStatusFilter == "online") and "all" or "online"
	refreshFilterPillStates()
	if renderView then renderView(true) end
end)

offlineOnlyBtn.MouseButton1Click:Connect(function()
	playClick()
	State.ViewStatusFilter = (State.ViewStatusFilter == "offline") and "all" or "offline"
	refreshFilterPillStates()
	if renderView then renderView(true) end
end)

refreshFilterPillStates()

local viewRowRefs = {}

local function createViewRow(rec, order)
	local row = viewRowRefs[rec.userId] and viewRowRefs[rec.userId].row
	if not row then
		row = Instance.new("Frame")
		row.Size = UDim2.new(1, 0, 0, 58)
		row.BackgroundColor3 = State.Theme.Panel
		row.Parent = ViewPage
		corner(row, 8)

		local pic = Instance.new("ImageLabel")
		pic.Size = UDim2.new(0, 38, 0, 38)
		pic.Position = UDim2.new(0, 8, 0.5, -19)
		pic.BackgroundColor3 = State.Theme.PanelAlt
		pic.Image = rec.thumb
		pic.Parent = row
		corner(pic, 19)

		local statusDot = Instance.new("Frame")
		statusDot.Name = "StatusDot"
		statusDot.Size = UDim2.new(0, 12, 0, 12)
		statusDot.Position = UDim2.new(1, -12, 1, -12)
		statusDot.BackgroundColor3 = rec.statusColor or State.Theme.SubText
		statusDot.ZIndex = 2
		statusDot.Parent = pic
		corner(statusDot, 6)
		stroke(statusDot, State.Theme.Panel, 1.5)

		local nameLbl = Instance.new("TextLabel")
		nameLbl.Name = "NameLbl"
		nameLbl.BackgroundTransparency = 1
		nameLbl.Position = UDim2.new(0, 54, 0, 6)
		nameLbl.Size = UDim2.new(0.5, -54, 0, 20)
		nameLbl.Font = Enum.Font.GothamMedium
		nameLbl.TextSize = 13
		nameLbl.TextColor3 = State.Theme.Text
		nameLbl.TextXAlignment = Enum.TextXAlignment.Left
		nameLbl.Text = rec.name
		nameLbl.Parent = row

		local scoreLbl = Instance.new("TextLabel")
		scoreLbl.Name = "ScoreLbl"
		scoreLbl.BackgroundTransparency = 1
		scoreLbl.Position = UDim2.new(0.5, 0, 0, 6)
		scoreLbl.Size = UDim2.new(0.5, -12, 0, 20)
		scoreLbl.Font = Enum.Font.GothamBold
		scoreLbl.TextSize = 13
		scoreLbl.TextColor3 = State.Theme.Accent
		scoreLbl.TextXAlignment = Enum.TextXAlignment.Right
		scoreLbl.Text = "—"
		scoreLbl.Parent = row

		local rateLbl = Instance.new("TextLabel")
		rateLbl.Name = "RateLbl"
		rateLbl.BackgroundTransparency = 1
		rateLbl.Position = UDim2.new(0, 54, 0, 30)
		rateLbl.Size = UDim2.new(1, -66, 0, 18)
		rateLbl.Font = Enum.Font.Gotham
		rateLbl.TextSize = 11
		rateLbl.TextColor3 = State.Theme.SubText
		rateLbl.TextXAlignment = Enum.TextXAlignment.Left
		rateLbl.Text = "—"
		rateLbl.Parent = row

		viewRowRefs[rec.userId] = {row = row, nameLbl = nameLbl, scoreLbl = scoreLbl, statusDot = statusDot, rateLbl = rateLbl}
	end
	row.LayoutOrder = order
	return row
end

--============================================================
-- SETTINGS TAB
--============================================================
local SettingsPage, SettingsLayout = newScrollingPage("Settings")

local function settingsSectionLabel(text, order)
	local lbl = Instance.new("TextLabel")
	lbl.BackgroundTransparency = 1
	lbl.Size = UDim2.new(1, 0, 0, 22)
	lbl.Font = Enum.Font.GothamBold
	lbl.TextSize = 13
	lbl.TextColor3 = State.Theme.SubText
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Text = text
	lbl.LayoutOrder = order
	lbl.Parent = SettingsPage
	return lbl
end

local function settingsRow(order)
	local row = Instance.new("Frame")
	row.Size = UDim2.new(1, 0, 0, 52)
	row.BackgroundColor3 = State.Theme.Panel
	row.LayoutOrder = order
	row.Parent = SettingsPage
	corner(row, 10)
	stroke(row, State.Theme.Stroke)
	return row
end

local function toggleSwitch(parent, initialState, onToggle)
	local track = Instance.new("Frame")
	track.Size = UDim2.new(0, 46, 0, 24)
	track.Position = UDim2.new(1, -58, 0.5, -12)
	track.BackgroundColor3 = initialState and State.Theme.Accent or State.Theme.PanelAlt
	track.Parent = parent
	corner(track, 12)

	local knob = Instance.new("Frame")
	knob.Size = UDim2.new(0, 18, 0, 18)
	knob.Position = initialState and UDim2.new(1, -21, 0.5, -9) or UDim2.new(0, 3, 0.5, -9)
	knob.BackgroundColor3 = Color3.new(1, 1, 1)
	knob.Parent = track
	corner(knob, 9)

	local state = initialState
	local btn = Instance.new("TextButton")
	btn.BackgroundTransparency = 1
	btn.Size = UDim2.new(1, 0, 1, 0)
	btn.Text = ""
	btn.Parent = track
	btn.MouseButton1Click:Connect(function()
		state = not state
		tween(track, {BackgroundColor3 = state and State.Theme.Accent or State.Theme.PanelAlt}, 0.15)
		tween(knob, {Position = state and UDim2.new(1, -21, 0.5, -9) or UDim2.new(0, 3, 0.5, -9)}, 0.15)
		playClick()
		onToggle(state)
	end)

	return track
end

settingsSectionLabel("General", 1)

local soundRow = settingsRow(2)
local soundLbl = Instance.new("TextLabel")
soundLbl.BackgroundTransparency = 1
soundLbl.Position = UDim2.new(0, 12, 0, 0)
soundLbl.Size = UDim2.new(1, -80, 1, 0)
soundLbl.Font = Enum.Font.GothamMedium
soundLbl.TextSize = 14
soundLbl.TextColor3 = State.Theme.Text
soundLbl.TextXAlignment = Enum.TextXAlignment.Left
soundLbl.Text = "UI click sounds"
soundLbl.Parent = soundRow
toggleSwitch(soundRow, State.SoundEnabled, function(v) State.SoundEnabled = v end)

local themeRow = settingsRow(3)
local themeLbl = Instance.new("TextLabel")
themeLbl.BackgroundTransparency = 1
themeLbl.Position = UDim2.new(0, 12, 0, 0)
themeLbl.Size = UDim2.new(1, -80, 1, 0)
themeLbl.Font = Enum.Font.GothamMedium
themeLbl.TextSize = 14
themeLbl.TextColor3 = State.Theme.Text
themeLbl.TextXAlignment = Enum.TextXAlignment.Left
themeLbl.Text = "Light theme"
themeLbl.Parent = themeRow

local function applyThemeLive()
	local t = State.Theme
	MainFrame.BackgroundColor3 = t.Background
	TitleBar.BackgroundColor3 = t.Panel
	TitleMask.BackgroundColor3 = t.Panel
	TitleLabel.TextColor3 = t.Text
	TabBar.BackgroundColor3 = t.PanelAlt
	for _, refs in pairs(TabButtons) do
		if refs.button ~= TabButtons[State.CurrentTab].button then
			refs.button.BackgroundColor3 = t.PanelAlt
		end
	end
	WelcomeCard.BackgroundColor3 = t.Panel
	WelcomeLabel.TextColor3 = t.Text
	SubWelcome.TextColor3 = t.SubText
	for _, child in ipairs(StatsRow:GetChildren()) do
		if child:IsA("Frame") then
			child.BackgroundColor3 = t.Panel
		end
	end
	GuildScoreCard.BackgroundColor3 = t.Panel
	GuildScoreTitle.TextColor3 = t.SubText
	GuildScoreValue.TextColor3 = t.Text
	OnlineCard.BackgroundColor3 = t.Panel
	OnlineTitle.TextColor3 = t.SubText
	OnlineValue.TextColor3 = t.Text
	OnlineDot.BackgroundColor3 = t.Good
	ElapsedCard.BackgroundColor3 = t.Panel
	ElapsedTitle.TextColor3 = t.SubText
	ElapsedValue.TextColor3 = t.Text
	CountdownCard.BackgroundColor3 = t.Panel
	CountdownTitle.TextColor3 = t.SubText
	CountdownValue.TextColor3 = t.Text
	WeekProgressCard.BackgroundColor3 = t.Panel
	WeekProgressLabel.TextColor3 = t.SubText
	WeekProgressTrack.BackgroundColor3 = t.PanelAlt
	WeekProgressFill.BackgroundColor3 = t.Accent
	WeekProgressPercent.TextColor3 = t.Accent
	LastSyncedLabel.TextColor3 = t.SubText
	for key, entry in pairs(viewFilterButtons) do
		if not entry.active then
			entry.button.BackgroundColor3 = t.PanelAlt
			entry.button.TextColor3 = t.SubText
		end
	end
	for _, refs in pairs(memberRowRefs) do
		refs.row.BackgroundColor3 = t.Panel
	end
	for _, refs in pairs(viewRowRefs) do
		refs.row.BackgroundColor3 = t.Panel
	end
	for _, page in pairs(Pages) do
		if page:IsA("ScrollingFrame") then
			page.ScrollBarImageColor3 = t.Accent
		end
	end
end

toggleSwitch(themeRow, State.ThemeName == "Light", function(v)
	State.ThemeName = v and "Light" or "Dark"
	State.Theme = Themes[State.ThemeName]
	applyThemeLive()
end)

settingsSectionLabel("Live Updates", 4)

local intervalRow = settingsRow(5)
intervalRow.Size = UDim2.new(1, 0, 0, 66)
local intervalLbl = Instance.new("TextLabel")
intervalLbl.Name = "IntervalLbl"
intervalLbl.BackgroundTransparency = 1
intervalLbl.Position = UDim2.new(0, 12, 0, 6)
intervalLbl.Size = UDim2.new(1, -24, 0, 20)
intervalLbl.Font = Enum.Font.GothamMedium
intervalLbl.TextSize = 14
intervalLbl.TextColor3 = State.Theme.Text
intervalLbl.TextXAlignment = Enum.TextXAlignment.Left
intervalLbl.Text = "Refresh every " .. State.UpdateInterval .. "s"
intervalLbl.Parent = intervalRow

local sliderTrack = Instance.new("Frame")
sliderTrack.Size = UDim2.new(1, -24, 0, 6)
sliderTrack.Position = UDim2.new(0, 12, 0, 36)
sliderTrack.BackgroundColor3 = State.Theme.PanelAlt
sliderTrack.Parent = intervalRow
corner(sliderTrack, 3)

local sliderFill = Instance.new("Frame")
sliderFill.BackgroundColor3 = State.Theme.Accent
sliderFill.Size = UDim2.new((State.UpdateInterval - 2) / 28, 0, 1, 0) -- range 2..30
sliderFill.Parent = sliderTrack
corner(sliderFill, 3)

local sliderKnob = Instance.new("Frame")
sliderKnob.Size = UDim2.new(0, 14, 0, 14)
sliderKnob.Position = UDim2.new(sliderFill.Size.X.Scale, -7, 0.5, -7)
sliderKnob.BackgroundColor3 = Color3.new(1, 1, 1)
sliderKnob.Parent = sliderTrack
corner(sliderKnob, 7)
stroke(sliderKnob, State.Theme.Accent, 2)

local draggingSlider = false
local function updateSliderFromX(inputX)
	local rel = math.clamp((inputX - sliderTrack.AbsolutePosition.X) / sliderTrack.AbsoluteSize.X, 0, 1)
	sliderFill.Size = UDim2.new(rel, 0, 1, 0)
	sliderKnob.Position = UDim2.new(rel, -7, 0.5, -7)
	State.UpdateInterval = math.floor(2 + rel * 28)
	intervalLbl.Text = "Refresh every " .. State.UpdateInterval .. "s"
end

sliderKnob.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		draggingSlider = true
	end
end)
sliderTrack.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		updateSliderFromX(input.Position.X)
	end
end)
UserInputService.InputChanged:Connect(function(input)
	if draggingSlider and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
		updateSliderFromX(input.Position.X)
	end
end)
UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		draggingSlider = false
	end
end)

settingsSectionLabel("Data", 6)

local resetRow = settingsRow(7)
local resetLbl = Instance.new("TextLabel")
resetLbl.BackgroundTransparency = 1
resetLbl.Position = UDim2.new(0, 12, 0, 0)
resetLbl.Size = UDim2.new(1, -140, 1, 0)
resetLbl.Font = Enum.Font.GothamMedium
resetLbl.TextSize = 14
resetLbl.TextColor3 = State.Theme.Text
resetLbl.TextXAlignment = Enum.TextXAlignment.Left
resetLbl.Text = "Reset tracked score data"
resetLbl.Parent = resetRow

local ResetButton = Instance.new("TextButton")
ResetButton.Size = UDim2.new(0, 100, 0, 32)
ResetButton.Position = UDim2.new(1, -112, 0.5, -16)
ResetButton.BackgroundColor3 = State.Theme.Bad
ResetButton.AutoButtonColor = false
ResetButton.Font = Enum.Font.GothamBold
ResetButton.TextSize = 13
ResetButton.TextColor3 = Color3.new(1, 1, 1)
ResetButton.Text = "Reset Data"
ResetButton.Parent = resetRow
corner(ResetButton, 8)

settingsSectionLabel("Diagnostics", 8)

local diagnosticsRow = settingsRow(9)
diagnosticsRow.Size = UDim2.new(1, 0, 0, 52)
diagnosticsRow.AutomaticSize = Enum.AutomaticSize.None

local diagnosticsLbl = Instance.new("TextLabel")
diagnosticsLbl.BackgroundTransparency = 1
diagnosticsLbl.Position = UDim2.new(0, 12, 0, 0)
diagnosticsLbl.Size = UDim2.new(1, -140, 1, 0)
diagnosticsLbl.Font = Enum.Font.GothamMedium
diagnosticsLbl.TextSize = 14
diagnosticsLbl.TextColor3 = State.Theme.Text
diagnosticsLbl.TextXAlignment = Enum.TextXAlignment.Left
diagnosticsLbl.Text = "Check which paths are found"
diagnosticsLbl.Parent = diagnosticsRow

local DiagnosticsButton = Instance.new("TextButton")
DiagnosticsButton.Size = UDim2.new(0, 100, 0, 32)
DiagnosticsButton.Position = UDim2.new(1, -112, 0.5, -16)
DiagnosticsButton.BackgroundColor3 = State.Theme.Accent
DiagnosticsButton.AutoButtonColor = false
DiagnosticsButton.Font = Enum.Font.GothamBold
DiagnosticsButton.TextSize = 13
DiagnosticsButton.TextColor3 = Color3.new(1, 1, 1)
DiagnosticsButton.Text = "Run Check"
DiagnosticsButton.Parent = diagnosticsRow
corner(DiagnosticsButton, 8)
DiagnosticsButton.MouseEnter:Connect(function() tween(DiagnosticsButton, {BackgroundColor3 = State.Theme.AccentDim}, 0.15) end)
DiagnosticsButton.MouseLeave:Connect(function() tween(DiagnosticsButton, {BackgroundColor3 = State.Theme.Accent}, 0.15) end)

local DiagnosticsOutput = Instance.new("Frame")
DiagnosticsOutput.Size = UDim2.new(1, 0, 0, 0)
DiagnosticsOutput.AutomaticSize = Enum.AutomaticSize.Y
DiagnosticsOutput.BackgroundColor3 = State.Theme.Panel
DiagnosticsOutput.LayoutOrder = 10
DiagnosticsOutput.Visible = false
DiagnosticsOutput.Parent = SettingsPage
corner(DiagnosticsOutput, 10)
stroke(DiagnosticsOutput, State.Theme.Stroke)
padding(DiagnosticsOutput, 10)

local DiagnosticsText = Instance.new("TextLabel")
DiagnosticsText.BackgroundTransparency = 1
DiagnosticsText.Size = UDim2.new(1, 0, 0, 0)
DiagnosticsText.AutomaticSize = Enum.AutomaticSize.Y
DiagnosticsText.Font = Enum.Font.Code
DiagnosticsText.TextSize = 12
DiagnosticsText.TextColor3 = State.Theme.Text
DiagnosticsText.TextXAlignment = Enum.TextXAlignment.Left
DiagnosticsText.TextYAlignment = Enum.TextYAlignment.Top
DiagnosticsText.TextWrapped = true
DiagnosticsText.RichText = true
DiagnosticsText.Text = ""
DiagnosticsText.Parent = DiagnosticsOutput

local function diagLine(label, found, extra)
	local icon = found and ("<font color=\"#5ADC82\">✓</font>") or ("<font color=\"#EB5A5A\">✗</font>")
	local suffix = extra and (" — " .. extra) or ""
	return icon .. " " .. label .. suffix
end

local function runDiagnostics()
	local lines = {}

	local vgp = PlayerGui:FindFirstChild(CONFIG.ViewGuildPageName)
	table.insert(lines, diagLine(CONFIG.ViewGuildPageName, vgp ~= nil))

	local mainPage = vgp and vgp:FindFirstChild(CONFIG.MainPageName)
	table.insert(lines, diagLine(CONFIG.MainPageName, mainPage ~= nil))

	local content = mainPage and mainPage:FindFirstChild(CONFIG.ContentName)
	table.insert(lines, diagLine(CONFIG.ContentName, content ~= nil))

	local scrollFrame = content and content:FindFirstChild(CONFIG.ScrollingFrameName)
	local memberCount = 0
	if scrollFrame then
		for _, child in ipairs(scrollFrame:GetChildren()) do
			if child.Name:match("^" .. CONFIG.MemberPrefix .. "%d+$") then
				memberCount += 1
			end
		end
	end
	table.insert(lines, diagLine(CONFIG.ScrollingFrameName, scrollFrame ~= nil, memberCount .. " members found"))

	local totalObj = content
	if totalObj then
		for _, childName in ipairs(CONFIG.GuildTotalScorePath) do
			totalObj = totalObj and totalObj:FindFirstChild(childName)
		end
	end
	local totalText = totalObj and readLabelText(totalObj)
	table.insert(lines, diagLine("GuildInfo.TotalContribution", totalObj ~= nil,
		totalText and ("text: \"" .. tostring(totalText) .. "\"") or "not found"))

	local onlineObj = content
	if onlineObj then
		for _, childName in ipairs(CONFIG.OnlineCountPath) do
			onlineObj = onlineObj and onlineObj:FindFirstChild(childName)
		end
	end
	local onlineText = onlineObj and readLabelText(onlineObj)
	table.insert(lines, diagLine("OnlineCount", onlineObj ~= nil,
		onlineText and ("text: \"" .. tostring(onlineText) .. "\"") or "not found"))

	local header = getHeaderFrame()
	table.insert(lines, diagLine(CONFIG.HeaderName, header ~= nil))

	local timerObj = header
	if timerObj then
		for _, childName in ipairs(CONFIG.WeeklyTimerPath) do
			timerObj = timerObj and timerObj:FindFirstChild(childName)
		end
	end
	local timerText = timerObj and readLabelText(timerObj)
	table.insert(lines, diagLine("WeeklyTimer", timerObj ~= nil,
		timerText and ("text: \"" .. tostring(timerText) .. "\"") or "not found"))

	DiagnosticsText.Text = table.concat(lines, "\n")
	DiagnosticsOutput.Visible = true
end

DiagnosticsButton.MouseButton1Click:Connect(function()
	playClick()
	runDiagnostics()
end)

--============================================================
-- CONFIRMATION POPUP (generic, reused for reset)
--============================================================
local PopupOverlay = Instance.new("Frame")
PopupOverlay.Name = "PopupOverlay"
PopupOverlay.Size = UDim2.new(1, 0, 1, 0)
PopupOverlay.BackgroundColor3 = Color3.new(0, 0, 0)
PopupOverlay.BackgroundTransparency = 1
PopupOverlay.Visible = false
PopupOverlay.ZIndex = 50
PopupOverlay.Parent = MainFrame

local PopupBox = Instance.new("Frame")
PopupBox.Size = UDim2.new(0, 300, 0, 160)
PopupBox.Position = UDim2.new(0.5, -150, 0.5, -80)
PopupBox.BackgroundColor3 = State.Theme.Panel
PopupBox.ZIndex = 51
PopupBox.Parent = PopupOverlay
corner(PopupBox, 12)
stroke(PopupBox, State.Theme.Bad, 1)

local PopupTitle = Instance.new("TextLabel")
PopupTitle.BackgroundTransparency = 1
PopupTitle.Position = UDim2.new(0, 16, 0, 14)
PopupTitle.Size = UDim2.new(1, -32, 0, 24)
PopupTitle.Font = Enum.Font.GothamBold
PopupTitle.TextSize = 16
PopupTitle.TextColor3 = State.Theme.Text
PopupTitle.Text = "⚠ Reset all data?"
PopupTitle.ZIndex = 51
PopupTitle.TextXAlignment = Enum.TextXAlignment.Left
PopupTitle.Parent = PopupBox

local PopupBody = Instance.new("TextLabel")
PopupBody.BackgroundTransparency = 1
PopupBody.Position = UDim2.new(0, 16, 0, 42)
PopupBody.Size = UDim2.new(1, -32, 0, 62)
PopupBody.Font = Enum.Font.Gotham
PopupBody.TextSize = 13
PopupBody.TextWrapped = true
PopupBody.TextColor3 = State.Theme.SubText
PopupBody.Text = "This clears all tracked Since Executed / Hourly / Daily progress and resets baselines to current scores. This can't be undone."
PopupBody.TextXAlignment = Enum.TextXAlignment.Left
PopupBody.TextYAlignment = Enum.TextYAlignment.Top
PopupBody.ZIndex = 51
PopupBody.Parent = PopupBox

local PopupCancel = Instance.new("TextButton")
PopupCancel.Size = UDim2.new(0, 120, 0, 34)
PopupCancel.Position = UDim2.new(0, 16, 1, -48)
PopupCancel.BackgroundColor3 = State.Theme.PanelAlt
PopupCancel.AutoButtonColor = false
PopupCancel.Font = Enum.Font.GothamMedium
PopupCancel.TextSize = 13
PopupCancel.TextColor3 = State.Theme.Text
PopupCancel.Text = "Cancel"
PopupCancel.ZIndex = 51
PopupCancel.Parent = PopupBox
corner(PopupCancel, 8)

local PopupConfirm = Instance.new("TextButton")
PopupConfirm.Size = UDim2.new(0, 120, 0, 34)
PopupConfirm.Position = UDim2.new(1, -136, 1, -48)
PopupConfirm.BackgroundColor3 = State.Theme.Bad
PopupConfirm.AutoButtonColor = false
PopupConfirm.Font = Enum.Font.GothamBold
PopupConfirm.TextSize = 13
PopupConfirm.TextColor3 = Color3.new(1, 1, 1)
PopupConfirm.Text = "Yes, Reset"
PopupConfirm.ZIndex = 51
PopupConfirm.Parent = PopupBox
corner(PopupConfirm, 8)

local function showPopup()
	PopupOverlay.Visible = true
	PopupOverlay.BackgroundTransparency = 1
	PopupBox.Size = UDim2.new(0, 260, 0, 140)
	tween(PopupOverlay, {BackgroundTransparency = 0.5}, 0.2)
	tween(PopupBox, {Size = UDim2.new(0, 300, 0, 160)}, 0.2, Enum.EasingStyle.Back)
end

local function hidePopup()
	tween(PopupOverlay, {BackgroundTransparency = 1}, 0.15)
	tween(PopupBox, {Size = UDim2.new(0, 260, 0, 140)}, 0.15)
	task.delay(0.16, function() PopupOverlay.Visible = false end)
end

ResetButton.MouseButton1Click:Connect(function()
	playClick()
	showPopup()
end)
PopupCancel.MouseButton1Click:Connect(function()
	playClick()
	hidePopup()
end)
PopupConfirm.MouseButton1Click:Connect(function()
	playClick()
	for _, rec in pairs(State.MemberData) do
		rec.startScore = rec.currentScore
	end
	pushBaselines()
	hidePopup()
end)

for _, btn in ipairs({PopupCancel, PopupConfirm, ResetButton}) do
	btn.MouseEnter:Connect(function() tween(btn, {BackgroundTransparency = 0.1}, 0.1) end)
end

--============================================================
-- MINIMIZE BUBBLE
--============================================================
local Bubble = Instance.new("ImageButton")
Bubble.Name = "GuildTrackerBubble"
Bubble.Size = UDim2.new(0, 56, 0, 56)
Bubble.Position = UDim2.new(0, 20, 0.5, -28)
Bubble.BackgroundColor3 = State.Theme.Accent
Bubble.Image = ""
Bubble.Visible = false
Bubble.AutoButtonColor = false
Bubble.Parent = ScreenGui
corner(Bubble, 28)
stroke(Bubble, Color3.new(1,1,1), 2)

local BubbleLabel = Instance.new("TextLabel")
BubbleLabel.BackgroundTransparency = 1
BubbleLabel.Size = UDim2.new(1, 0, 1, 0)
BubbleLabel.Font = Enum.Font.GothamBold
BubbleLabel.TextSize = 20
BubbleLabel.TextColor3 = Color3.new(1, 1, 1)
BubbleLabel.Text = "G"
BubbleLabel.Parent = Bubble

--============================================================
-- DRAG SUPPORT (works for mouse + touch)
--============================================================
local function makeDraggable(frame, handle)
	handle = handle or frame
	local dragging = false
	local dragStart, startPos

	handle.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					dragging = false
				end
			end)
		end
	end)

	-- Only ONE global listener handles movement (not also handle.InputChanged) —
	-- otherwise both fire for the same event while the mouse is over the
	-- handle, doubling the movement per pixel.
	UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local delta = input.Position - dragStart
			frame.Position = UDim2.new(
				startPos.X.Scale, startPos.X.Offset + delta.X,
				startPos.Y.Scale, startPos.Y.Offset + delta.Y
			)
		end
	end)
end

makeDraggable(MainFrame, TitleBar)
makeDraggable(Bubble, Bubble)

--============================================================
-- MINIMIZE / RESTORE / CLOSE
--============================================================
local function minimizeUI()
	State.Minimized = true
	playClick()
	local t = tween(MainFrame, {Size = UDim2.new(0, 0, 0, 0)}, 0.25, Enum.EasingStyle.Back, Enum.EasingDirection.In)
	tween(MainFrame, {BackgroundTransparency = 1}, 0.2)
	task.delay(0.25, function()
		MainFrame.Visible = false
		MainFrame.BackgroundTransparency = 0
		Bubble.Visible = true
		Bubble.Size = UDim2.new(0, 0, 0, 0)
		tween(Bubble, {Size = UDim2.new(0, 56, 0, 56)}, 0.25, Enum.EasingStyle.Back)
	end)
end

local function restoreUI()
	State.Minimized = false
	playClick()
	local t = tween(Bubble, {Size = UDim2.new(0, 0, 0, 0)}, 0.18)
	task.delay(0.18, function()
		Bubble.Visible = false
		Bubble.Size = UDim2.new(0, 56, 0, 56)
		MainFrame.Visible = true
		MainFrame.Size = UDim2.new(0, 0, 0, 0)
		tween(MainFrame, {Size = ExpandedMainFrameSize}, 0.25, Enum.EasingStyle.Back)
	end)
end

local bubbleClickStart = nil
Bubble.MouseButton1Down:Connect(function() bubbleClickStart = os.clock() end)
Bubble.MouseButton1Up:Connect(function()
	-- only treat as a "click" (not a drag) if released quickly
	if bubbleClickStart and (os.clock() - bubbleClickStart) < 0.25 then
		restoreUI()
	end
end)

MinimizeButton.MouseButton1Click:Connect(minimizeUI)

CloseButton.MouseButton1Click:Connect(function()
	playClick()
	tween(MainFrame, {Size = UDim2.new(0, 0, 0, 0)}, 0.2, Enum.EasingStyle.Back, Enum.EasingDirection.In)
	tween(MainFrame, {BackgroundTransparency = 1}, 0.2)
	if dataRefreshConnection then dataRefreshConnection:Disconnect() end
	if tickConnection then tickConnection:Disconnect() end
	if baselinesPushConnection then baselinesPushConnection:Disconnect() end
	task.delay(0.2, function()
		ScreenGui:Destroy()
	end)
end)

--============================================================
-- TAB BUTTON WIRING
--============================================================
for name, refs in pairs(TabButtons) do
	refs.button.MouseButton1Click:Connect(function()
		setActiveTab(name)
	end)
end

--============================================================
-- REFRESH / RENDER LOOP
--============================================================
-- Rate values (Hourly/Daily) can be nil for the first minute of a
-- session — formatNumber(nil) would error, which would abort the
-- rest of that render pass. Show a friendly placeholder instead.
local function formatRate(value, suffix)
	if value == nil then return "Calculating..." end
	return formatNumber(value) .. suffix
end

local function renderHome()
	local myRec = State.MemberData[LocalPlayer.UserId]
	if myRec then
		ScoreLabel.Text = "Score: " .. formatNumber(myRec.currentScore)
		SinceExecValue.Text = formatSigned(getSinceExecuted(myRec))
		SinceExecValue.TextColor3 = getSinceExecuted(myRec) >= 0 and State.Theme.Good or State.Theme.Bad
		HourlyValue.Text = formatRate(getHourlyEstimate(myRec), "/hr")
		DailyValue.Text = formatRate(getDailyEstimate(myRec), "/day")
	end
end

renderList = function()
	-- Full rebuild every cycle: destroy all existing rows and recreate
	-- them fresh from the current scan data, rather than patching
	-- existing ones in place. Nothing stale can linger between refreshes.
	for _, refs in pairs(memberRowRefs) do
		refs.row:Destroy()
	end
	memberRowRefs = {}

	local sorted = {}
	for _, rec in pairs(State.MemberData) do table.insert(sorted, rec) end
	table.sort(sorted, function(a, b) return a.currentScore > b.currentScore end)

	local filter = State.ListFilter:lower()

	for order, rec in ipairs(sorted) do
		createMemberRow(rec)
		local refs = memberRowRefs[rec.userId]
		refs.row.LayoutOrder = order

		-- crown the current #1 contributor
		local displayName = (order == 1) and ("👑 " .. rec.name) or rec.name
		refs.nameLbl.Text = displayName

		-- search filter: hide non-matching rows (case-insensitive substring)
		local matches = filter == "" or rec.name:lower():find(filter, 1, true) ~= nil
		refs.row.Visible = matches

		refs.metrics["Since Executed"].Text = formatSigned(getSinceExecuted(rec))
		refs.metrics["Since Executed"].TextColor3 = getSinceExecuted(rec) >= 0 and State.Theme.Good or State.Theme.Bad
		refs.metrics["Hourly"].Text = formatRate(getHourlyEstimate(rec), "/hr")
		refs.metrics["Daily"].Text = formatRate(getDailyEstimate(rec), "/day")
		if rec.statusColor and refs.statusDot then
			refs.statusDot.BackgroundColor3 = rec.statusColor
		end
	end
end

renderView = function(animate)
	-- Same full-rebuild approach as renderList.
	for _, refs in pairs(viewRowRefs) do
		refs.row:Destroy()
	end
	viewRowRefs = {}

	local filtered = {}
	for _, rec in pairs(State.MemberData) do
		local statusOk = true
		if State.ViewStatusFilter == "online" then
			statusOk = isOnlineColor(rec.statusColor)
		elseif State.ViewStatusFilter == "offline" then
			statusOk = not isOnlineColor(rec.statusColor)
		end
		if statusOk then
			table.insert(filtered, rec)
		end
	end

	if State.ViewSortAscending then
		table.sort(filtered, function(a, b) return a.currentScore < b.currentScore end)
	else
		table.sort(filtered, function(a, b) return a.currentScore > b.currentScore end)
	end

	for order, rec in ipairs(filtered) do
		local row = createViewRow(rec, order + 1) -- +1 to sit after the filter bar (order 0)
		local refs = viewRowRefs[rec.userId]
		refs.nameLbl.Text = rec.name
		refs.scoreLbl.Text = formatNumber(rec.currentScore)
		refs.rateLbl.Text = formatRate(getHourlyEstimate(rec), "/hr") .. "  •  " .. formatRate(getDailyEstimate(rec), "/day")
		if rec.statusColor and refs.statusDot then
			refs.statusDot.BackgroundColor3 = rec.statusColor
		end

		if animate then
			local targetPos = row.Position
			row.Position = targetPos + UDim2.new(0, 0, 0, 14)
			row.BackgroundTransparency = 1
			tween(row, {Position = targetPos, BackgroundTransparency = 0}, 0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
			-- small stagger so rows cascade in rather than popping at once
			task.wait(0.012)
		end
	end
end

local function renderGuildStats()
	local ok, totalScore, onlineCount = pcall(getGuildStats)
	if ok then
		GuildScoreValue.Text = totalScore and formatNumber(totalScore) or "—"
		OnlineValue.Text = onlineCount and formatNumber(onlineCount) or "—"
	end
end

local function refreshAll()
	ingestScan()
	renderHome()
	renderList()
	renderView()
	renderGuildStats()
	-- No-op once synced — this only actually reads the game's timer
	-- text until the first successful read, then locks in forever.
	syncCompetitionStartOnce()
end

--============================================================
-- INITIAL LOAD
--============================================================
-- IMPORTANT: requestSavedBaselines only corrects startScore on
-- records that already exist in State.MemberData — so it MUST run
-- after ingestScan has populated that table for the first time.
-- Calling it before any scan had run made it a permanent no-op.
ingestScan()
requestSavedBaselines()
renderHome()
renderList()
renderView()
renderGuildStats()
syncCompetitionStartOnce()
State.LastSyncTime = os.time()
setActiveTab("Home", true) -- true = silent, skip the click sound on load

-- gentle fade/scale in on first load
MainFrame.Size = UDim2.new(0, 0, 0, 0)
task.wait()
tween(MainFrame, {Size = ExpandedMainFrameSize}, 0.35, Enum.EasingStyle.Back)

--============================================================
-- BACKGROUND LOOP
--============================================================
-- Driven by RunService.Heartbeat instead of a task.wait() coroutine
-- loop. Heartbeat is an engine event that fires every frame no matter
-- what — it can't silently stall the way a standalone coroutine
-- occasionally can, so this is the more reliable choice for "do X
-- every N seconds" here. Every connection is explicitly disconnected
-- when the UI is closed, below.

local dataRefreshAccumulated = 0
local tickAccumulated = 0

dataRefreshConnection = RunService.Heartbeat:Connect(function(dt)
	if not ScreenGui.Parent then return end
	dataRefreshAccumulated += dt
	if dataRefreshAccumulated >= State.UpdateInterval then
		dataRefreshAccumulated = 0
		local ok, err = pcall(refreshAll)
		if ok then
			State.LastSyncTime = os.time()
		else
			warn("[GuildTracker] refresh error: " .. tostring(err))
		end
	end
end)

-- Ticks Elapsed, the weekly countdown, the week-progress bar, and the
-- "last synced" indicator every second, independent of the (slower)
-- live-data refresh interval above, so all of them feel smooth.
tickConnection = RunService.Heartbeat:Connect(function(dt)
	if not ScreenGui.Parent then return end
	tickAccumulated += dt
	if tickAccumulated < 1 then return end
	tickAccumulated = 0

	local elapsedSeconds = os.time() - State.SessionStart
	ElapsedValue.Text = formatDuration(elapsedSeconds)

	local remaining = getCompetitionRemainingSeconds()
	if remaining then
		CountdownValue.Text = formatDuration(remaining)
		CountdownValue.TextColor3 = remaining <= 3600 and State.Theme.Bad or State.Theme.Text
	else
		CountdownValue.Text = "—"
	end

	local competitionElapsed = getCompetitionElapsedSeconds()
	if competitionElapsed then
		local pct = math.clamp(competitionElapsed / WEEK_SECONDS, 0, 1)
		WeekProgressFill.Size = UDim2.new(pct, 0, 1, 0)
		WeekProgressPercent.Text = string.format("%d%%", math.floor(pct * 100))
	end

	if State.LastSyncTime then
		local sinceSync = os.time() - State.LastSyncTime
		LastSyncedLabel.Text = sinceSync <= 1 and "Synced just now" or ("Last synced " .. sinceSync .. "s ago")
	end
end)

-- periodically push baselines to server (if available) so a rejoin
-- can restore "since executed" state via the optional server script
local baselinesPushAccumulated = 0
baselinesPushConnection = RunService.Heartbeat:Connect(function(dt)
	if not ScreenGui.Parent then return end
	baselinesPushAccumulated += dt
	if baselinesPushAccumulated >= 30 then
		baselinesPushAccumulated = 0
		pcall(pushBaselines)
	end
end)

print("[GuildTracker] loaded.")
