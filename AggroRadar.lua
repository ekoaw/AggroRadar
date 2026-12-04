local BASE_RADIUS, MIN_RADIUS, MAX_RADIUS = 20, 5, 45
local WARN_YARDS = 5
local UPDATE_INTERVAL = 0.2
local DEFAULT_X, DEFAULT_Y = 0, -14
local MIN_SAMPLES = 3
local PULL_WINDOW = 3 -- seconds; mobs engaging after the first are likely social aggro
local CAST_WINDOW = 2 -- seconds; covers projectile travel time after the cast completes

-- Addons cannot read the exact distance to a hostile unit, only whether it is
-- within a given range. Item IDs come from LibRangeCheck-3.0's Classic Era /
-- Forever list; several per range because not every item answers on every client.
local RANGE_ITEMS = {
	{ 5, { 8149, 15826, 16308, 17117 } },
	{ 10, { 17626, 17689, 10699, 9618 } },
	{ 15, { 4559 } },
	{ 20, { 10645, 1191, 4388, 13892 } },
	{ 25, { 13289 } },
	{ 30, { 835, 7734, 17202, 20084 } },
	{ 35, { 18904, 1399, 1402 } },
	{ 40, { 4945, 8348 } },
	{ 45, { 221316 } },
}

-- CheckInteractDistance ranges per index, with LibRangeCheck's racial overrides.
local INTERACT = { [3] = 8, [4] = 28 }
local _, playerRace = UnitRace("player")
if playerRace == "Tauren" then
	INTERACT = { [3] = 6, [4] = 25 }
elseif playerRace == "Scourge" then
	INTERACT = { [3] = 7, [4] = 27 }
end

local CHECKS = {}
for _, entry in ipairs(RANGE_ITEMS) do
	local yards, items = entry[1], entry[2]
	for _, itemID in ipairs(items) do
		C_Item.RequestLoadItemDataByID(itemID)
	end
	table.insert(CHECKS, {
		yards = yards,
		name = "items",
		check = function(unit)
			for _, itemID in ipairs(items) do
				local inRange = C_Item.IsItemInRange(itemID, unit)
				if inRange ~= nil then
					return inRange
				end
			end
		end,
	})
end
for index, yards in pairs(INTERACT) do
	table.insert(CHECKS, {
		yards = yards,
		name = "interact " .. index,
		check = function(unit) return CheckInteractDistance(unit, index) end,
	})
end
table.sort(CHECKS, function(a, b) return a.yards < b.yards end)

-- Returns the closest and farthest the unit can be (farthest is nil beyond the
-- last check), or nil when no range check answered.
local function distanceRange(unit)
	local minYards, known = 0, false
	for _, c in ipairs(CHECKS) do
		local inRange = c.check(unit)
		if inRange == true then
			return minYards, c.yards
		elseif inRange == false then
			minYards, known = c.yards, true
		end
	end
	if known then
		return minYards, nil
	end
end

local function formatRange(minYards, maxYards)
	if not maxYards then
		return minYards .. "+ yd"
	elseif minYards == 0 then
		return "<" .. maxYards .. " yd"
	end
	return minYards .. "-" .. maxYards .. " yd"
end

local function isGray(level)
	return GetQuestDifficultyColor and QuestDifficultyColors
		and GetQuestDifficultyColor(level) == QuestDifficultyColors.trivial
end

-- Returns the radius and where it comes from: "learned", "gray" or "formula".
local function radiusFor(mobLevel, playerLevel)
	local diff = mobLevel - playerLevel
	local learned = AggroRadarDB.learned[diff]
	if learned and learned.n >= MIN_SAMPLES then
		return math.floor(learned.sum / learned.n + 0.5), "learned"
	end
	-- Gray mobs have to be nearly stepped on; the linear model overestimates them.
	if isGray(mobLevel) then
		return MIN_RADIUS, "gray"
	end
	return math.min(MAX_RADIUS, math.max(MIN_RADIUS, BASE_RADIUS + diff)), "formula"
end

local function aggroRadius(unit)
	local mobLevel = UnitLevel(unit)
	if mobLevel < 1 then
		return MAX_RADIUS, "?? level"
	end
	return radiusFor(mobLevel, UnitLevel("player"))
end

local seen = {} -- unit token -> state at the last update while the mob was idle
local lastEngage = 0
local lastCast = 0

-- Records the distance at which an idle mob attacked the player on its own:
-- the player was out of combat, not stealthed, not in an instance (mostly
-- elites), not targeting it and had not just cast a spell (AoE, mouseover and
-- target-and-cast macros pull without the target check seeing it), and no other
-- mob engaged just before (that one was the pull, this one social aggro).
local function learn(unit, idle, minYards, maxYards)
	if idle then
		seen[unit] = {
			minYards = minYards,
			maxYards = maxYards,
			skip = UnitIsUnit("target", unit) or InCombatLockdown() or IsStealthed() or IsInInstance(),
		}
		return
	end
	local prev = seen[unit]
	seen[unit] = nil
	if not prev or not UnitIsUnit(unit .. "target", "player") then
		return
	end
	local now = GetTime()
	local social = now - lastEngage < PULL_WINDOW
	lastEngage = now
	local mobLevel = UnitLevel(unit)
	if social or prev.skip or now - lastCast < CAST_WINDOW or not prev.maxYards or mobLevel < 1 then
		return
	end
	local diff = mobLevel - UnitLevel("player")
	local learned = AggroRadarDB.learned[diff] or { n = 0, sum = 0 }
	learned.n = learned.n + 1
	learned.sum = learned.sum + (prev.minYards + prev.maxYards) / 2
	AggroRadarDB.learned[diff] = learned
end

local function update(unit, text)
	local reaction = UnitReaction(unit, "player")
	if not reaction or reaction > 3 or UnitIsPlayer(unit) or UnitIsDead(unit) then
		seen[unit] = nil
		text:Hide()
		return
	end
	local idle = not UnitAffectingCombat(unit)
	local minYards, maxYards
	if idle then
		minYards, maxYards = distanceRange(unit)
	end
	learn(unit, idle, minYards, maxYards)
	if not minYards or (InCombatLockdown() and not AggroRadarDB.showInCombat) then
		text:Hide()
		return
	end
	local delta = minYards - aggroRadius(unit)
	local label
	if AggroRadarDB.showDelta then
		label = (delta > 0 and "+%d yd" or "%d yd"):format(delta)
	else
		label = formatRange(minYards, maxYards)
	end
	if delta <= 0 then
		text:SetTextColor(1, 0.2, 0.2)
		local icon = "|TInterface\\DialogFrame\\UI-Dialog-Icon-AlertNew:14|t"
		text:SetText(AggroRadarDB.showDistance and icon .. " " .. label or icon)
	elseif not AggroRadarDB.showDistance then
		text:Hide()
		return
	elseif delta <= WARN_YARDS then
		text:SetTextColor(1, 0.85, 0.1)
		text:SetText(label)
	else
		text:SetTextColor(0.7, 0.7, 0.7)
		text:SetText(label)
	end
	text:Show()
end

local labels = {} -- every FontString created, one per nameplate frame
local active = {} -- unit token -> FontString

local function place(text)
	text:ClearAllPoints()
	text:SetPoint("BOTTOM", text:GetParent(), "TOP", AggroRadarDB.x, AggroRadarDB.y)
end

local function placeAll()
	for _, text in ipairs(labels) do
		place(text)
	end
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("NAME_PLATE_UNIT_ADDED")
frame:RegisterEvent("NAME_PLATE_UNIT_REMOVED")
frame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
frame:SetScript("OnEvent", function(_, event, arg)
	if event == "ADDON_LOADED" then
		if arg == "AggroRadar" then
			AggroRadarDB = AggroRadarDB or { x = DEFAULT_X, y = DEFAULT_Y }
			if AggroRadarDB.showInCombat == nil then
				AggroRadarDB.showInCombat = true
			end
			AggroRadarDB.learned = AggroRadarDB.learned or {}
		end
	elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
		lastCast = GetTime()
	elseif event == "NAME_PLATE_UNIT_ADDED" then
		local plate = C_NamePlate.GetNamePlateForUnit(arg)
		if not plate then
			return
		end
		if not plate.AggroRadarText then
			plate.AggroRadarText = plate:CreateFontString(nil, "OVERLAY")
			plate.AggroRadarText:SetFont(STANDARD_TEXT_FONT, 12, "OUTLINE")
			place(plate.AggroRadarText)
			table.insert(labels, plate.AggroRadarText)
		end
		active[arg] = plate.AggroRadarText
		update(arg, plate.AggroRadarText)
	elseif active[arg] then
		active[arg]:Hide()
		active[arg] = nil
		seen[arg] = nil
	end
end)

local sinceUpdate = 0
frame:SetScript("OnUpdate", function(_, elapsed)
	sinceUpdate = sinceUpdate + elapsed
	if sinceUpdate < UPDATE_INTERVAL then
		return
	end
	sinceUpdate = 0
	for unit, text in pairs(active) do
		update(unit, text)
	end
end)

local panel = CreateFrame("Frame")
panel:Hide()

local title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
title:SetPoint("TOPLEFT", 16, -16)
title:SetText("AggroRadar")

local hint = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
hint:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
hint:SetText("Text position above the nameplate. Shift-click to move by 5.")

local rows = {}
local combat, distance, deltaBox
local function refresh()
	rows.x:SetFormattedText("X offset: %d", AggroRadarDB.x)
	rows.y:SetFormattedText("Y offset: %d", AggroRadarDB.y)
	combat:SetChecked(AggroRadarDB.showInCombat)
	distance:SetChecked(AggroRadarDB.showDistance)
	deltaBox:SetChecked(AggroRadarDB.showDelta)
	placeAll()
end

local function addRow(key, top)
	local label = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	label:SetPoint("TOPLEFT", 16, top)
	label:SetWidth(120)
	label:SetJustifyH("LEFT")
	rows[key] = label
	for i, step in ipairs({ -1, 1 }) do
		local button = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
		button:SetSize(28, 22)
		button:SetPoint("LEFT", label, "RIGHT", (i - 1) * 32, 0)
		button:SetText(step < 0 and "-" or "+")
		button:SetScript("OnClick", function()
			AggroRadarDB[key] = AggroRadarDB[key] + step * (IsShiftKeyDown() and 5 or 1)
			refresh()
		end)
	end
end
addRow("x", -70)
addRow("y", -100)

combat = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
combat:SetPoint("TOPLEFT", 12, -170)
combat:SetScript("OnClick", function(self)
	AggroRadarDB.showInCombat = self:GetChecked()
end)
local combatLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
combatLabel:SetPoint("LEFT", combat, "RIGHT", 4, 0)
combatLabel:SetText("Show while you are in combat")

distance = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
distance:SetPoint("TOPLEFT", 12, -200)
distance:SetScript("OnClick", function(self)
	AggroRadarDB.showDistance = self:GetChecked()
end)
local distanceLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
distanceLabel:SetPoint("LEFT", distance, "RIGHT", 4, 0)
distanceLabel:SetText("Show number (otherwise only the warning icon)")

deltaBox = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
deltaBox:SetPoint("TOPLEFT", 12, -230)
deltaBox:SetScript("OnClick", function(self)
	AggroRadarDB.showDelta = self:GetChecked()
end)
local deltaLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
deltaLabel:SetPoint("LEFT", deltaBox, "RIGHT", 4, 0)
deltaLabel:SetText("Number is yards to the aggro radius (+/-) instead of distance")

local reset = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
reset:SetSize(80, 22)
reset:SetPoint("TOPLEFT", 16, -134)
reset:SetText("Reset")
reset:SetScript("OnClick", function()
	AggroRadarDB.x, AggroRadarDB.y = DEFAULT_X, DEFAULT_Y
	refresh()
end)

local GAPS_SHOWN = 10

local gapHeader = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
gapHeader:SetPoint("TOPLEFT", 16, -336)
gapHeader:SetText("Aggro radius in use, by level gap (mob level minus yours)")

local gapRows = {} -- level gap -> { gap, radius, source } FontStrings
for gap = -GAPS_SHOWN, GAPS_SHOWN do
	local column = gap <= 0 and 0 or 1
	local row = gap <= 0 and gap + GAPS_SHOWN or gap - 1
	local x, y = 16 + column * 280, -360 - row * 15
	local cells = {}
	for i, offset in ipairs({ 0, 36, 86 }) do
		cells[i] = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		cells[i]:SetPoint("TOPLEFT", x + offset, y)
	end
	cells[1]:SetFormattedText("%+d", gap)
	gapRows[gap] = cells
end

local function refreshGaps()
	local playerLevel = UnitLevel("player")
	for gap, cells in pairs(gapRows) do
		local mobLevel = playerLevel + gap
		if mobLevel < 1 then
			cells[2]:SetText("-")
			cells[3]:SetText("")
		else
			local radius, source = radiusFor(mobLevel, playerLevel)
			local learned = AggroRadarDB.learned[gap]
			local pulls = learned and learned.n or 0
			cells[2]:SetFormattedText("%d yd", radius)
			if source == "learned" then
				cells[3]:SetFormattedText("learned, %d pulls", pulls)
			else
				cells[3]:SetFormattedText("%s (%d/%d pulls)", source, pulls, MIN_SAMPLES)
			end
		end
	end
end

local forget = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
forget:SetSize(160, 22)
forget:SetPoint("TOPLEFT", 16, -270)
forget:SetText("Forget learned radii")
forget:SetScript("OnClick", function()
	wipe(AggroRadarDB.learned)
	print("AggroRadar: learned radii cleared.")
	refreshGaps()
end)

local stealthNote = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
stealthNote:SetPoint("TOPLEFT", 16, -306)
stealthNote:SetText("Stealth is not counted: while stealthed the real radius is smaller, so the warning shows early.")

panel:SetScript("OnShow", function()
	refresh()
	refreshGaps()
end)

local category = Settings.RegisterCanvasLayoutCategory(panel, "AggroRadar")
Settings.RegisterAddOnCategory(category)

local function test()
	if not UnitExists("target") then
		print("AggroRadar: target a mob first.")
		return
	end
	local mobLevel, playerLevel = UnitLevel("target"), UnitLevel("player")
	local radius, source = aggroRadius("target")
	local learned = AggroRadarDB.learned[mobLevel - playerLevel]
	print(("AggroRadar: target level %d, player level %d, gray %s"):format(
		mobLevel, playerLevel, tostring(isGray(mobLevel))))
	print(("  radius %d yd (%s), %d/%d pulls recorded for level gap %+d"):format(
		radius, source, learned and learned.n or 0, MIN_SAMPLES, mobLevel - playerLevel))
	for _, c in ipairs(CHECKS) do
		print(("  %2d yd  %-11s %s"):format(c.yards, c.name, tostring(c.check("target"))))
	end
	local minYards, maxYards = distanceRange("target")
	print("  distance: " .. (minYards and formatRange(minYards, maxYards) or "unknown"))
end

SLASH_AGGRORADAR1 = "/aggroradar"
SLASH_AGGRORADAR2 = "/ar"
SlashCmdList.AGGRORADAR = function(msg)
	if msg == "test" then
		test()
	else
		Settings.OpenToCategory(category:GetID())
	end
end
