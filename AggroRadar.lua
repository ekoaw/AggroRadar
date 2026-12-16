local MIN_RADIUS, MAX_RADIUS = 5, 45
local DEFAULT_BASE, DEFAULT_STEALTH_BASE = 12, 5 -- stealth: 5 + (mob detection - your stealth) / 5, no bonuses
local FADE_PULLS = 20 -- past this many pulls each new one weighs 1/20, so old and bad pulls fade
local MIN_AT, MAX_AT = -5, 20 -- below -5 a level would only start once you are surely inside
local DEFAULT_COLORS = {
	danger = { 1, 0.2, 0.2 },
	caution = { 1, 0.85, 0.1 },
	far = { 0.7, 0.7, 0.7 },
}
local DEFAULT_TEXT_SIZE, DEFAULT_ICON_SIZE = 12, 14
local ICON = "|TInterface\\DialogFrame\\UI-Dialog-Icon-AlertNew:%d|t"
-- Built-in fonts. Default follows the client's language; the others lack
-- Cyrillic and Asian characters. Fonts other addons register with
-- LibSharedMedia are added after these.
local FONTS = {
	{ "Default", STANDARD_TEXT_FONT },
	{ "Arial Narrow", "Fonts\\ARIALN.TTF" },
	{ "Skurri", "Fonts\\SKURRI.TTF" },
	{ "Morpheus", "Fonts\\MORPHEUS.TTF" },
}
local UPDATE_INTERVAL = 0.2
local DEFAULT_X, DEFAULT_Y = 0, -14
local MIN_SAMPLES = 3
local PULL_WINDOW = 3 -- seconds; mobs engaging after the first are likely social aggro
local CAST_WINDOW = 2 -- seconds; covers projectile travel time after the cast completes
local HISTORY = 1 -- seconds of idle checks kept per mob, to look back past the latency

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

-- Stealth pulls are kept per character, since talents, race and gear change them.
local function learnedTable(stealthed)
	return stealthed and AggroRadarCharDB.stealthLearned or AggroRadarDB.learned
end

-- Returns the radius and where it comes from: "learned", "gray" or "formula".
local function radiusFor(mobLevel, playerLevel, stealthed)
	local diff = mobLevel - playerLevel
	local learned = learnedTable(stealthed)[diff]
	if AggroRadarDB.learning and learned and learned.n >= MIN_SAMPLES then
		-- Stealth uses the farthest detection: mobs facing you see you from farther
		-- than from behind, and an average would warn late for those.
		local yards = stealthed and learned.max or learned.sum / learned.n
		return math.floor(yards + 0.5), "learned"
	end
	-- Gray mobs have to be nearly stepped on; the linear model overestimates them.
	if isGray(mobLevel) then
		return MIN_RADIUS, "gray"
	end
	local base = stealthed and AggroRadarDB.stealthBase or AggroRadarDB.base
	return math.min(MAX_RADIUS, math.max(MIN_RADIUS, base + diff)), "formula"
end

local function aggroRadius(unit, stealthed)
	local mobLevel = UnitLevel(unit)
	if mobLevel < 1 then
		return MAX_RADIUS, "?? level"
	end
	return radiusFor(mobLevel, UnitLevel("player"), stealthed)
end

local seen = {} -- unit token -> idle checks of the last HISTORY seconds, oldest first
local lastEngage = 0
local lastCast = 0

-- Records the distance at which an idle mob attacked the player on its own,
-- separately for stealth: the player was out of combat, not in an instance
-- (mostly elites), not targeting it and had not just cast a spell (AoE, mouseover and
-- target-and-cast macros pull without the target check seeing it), and no other
-- mob engaged just before (that one was the pull, this one social aggro).
-- Out of stealth, a mob that only attacks within 5 yd walked into you or
-- respawned on you; in stealth that close can be real, and only the farthest counts.
local function learn(unit, idle, minYards, maxYards)
	local now = GetTime()
	if idle then
		local history = seen[unit] or {}
		table.insert(history, {
			time = now,
			minYards = minYards,
			maxYards = maxYards,
			stealthed = IsStealthed(),
			skip = UnitIsUnit("target", unit) or InCombatLockdown() or IsInInstance(),
		})
		while now - history[1].time > HISTORY do
			table.remove(history, 1)
		end
		seen[unit] = history
		return
	end
	local history = seen[unit]
	seen[unit] = nil
	if not history or not UnitIsUnit(unit .. "target", "player") then
		return
	end
	-- The server decided the aggro one round trip before the client saw it, and the
	-- check that saw it runs up to UPDATE_INTERVAL late; meanwhile you and the mob
	-- kept closing in. Use the last check from before the estimated aggro time.
	local _, _, _, latencyWorld = GetNetStats()
	local aggroTime = now - UPDATE_INTERVAL / 2 - (latencyWorld or 0) / 1000
	local prev = history[1]
	for _, entry in ipairs(history) do
		if entry.time <= aggroTime then
			prev = entry
		end
	end
	local social = now - lastEngage < PULL_WINDOW
	lastEngage = now
	local mobLevel = UnitLevel(unit)
	if not AggroRadarDB.learning or social or prev.skip or now - lastCast < CAST_WINDOW or not prev.maxYards or mobLevel < 1
		or (not prev.stealthed and prev.minYards < MIN_RADIUS) then
		return
	end
	local diff = mobLevel - UnitLevel("player")
	local yards = (prev.minYards + prev.maxYards) / 2
	local learnedByGap = learnedTable(prev.stealthed)
	local learned = learnedByGap[diff] or { n = 0, sum = 0 }
	if learned.n >= FADE_PULLS then
		learned.sum = learned.sum / learned.n * (FADE_PULLS - 1)
		learned.n = FADE_PULLS - 1
	end
	learned.n = learned.n + 1
	learned.sum = learned.sum + yards
	learned.max = math.max(learned.max or 0, yards)
	learnedByGap[diff] = learned
end

local function colorFor(delta)
	local db = AggroRadarDB
	return unpack(db.colors[delta <= db.dangerAt and "danger" or delta <= db.cautionAt and "caution" or "far"])
end

local function formatDelta(delta)
	return (delta > 0 and "+%d" or "%d"):format(delta)
end

-- Draws the text for a mob delta yards outside (+) or inside (-) its radius;
-- used by the nameplates and by the preview in the options. normalDelta is set
-- in stealth: the same for the radius without stealth, added in parentheses.
local function render(text, delta, minYards, maxYards, normalDelta)
	local db = AggroRadarDB
	local icon = db.showIcon and delta <= db.iconAt
	if not icon and not db.showDistance then
		text:Hide()
		return
	end
	local label
	if db.showDelta then
		label = formatDelta(delta) .. " yd"
	else
		label = formatRange(minYards, maxYards)
	end
	if normalDelta and db.showNormal then
		local color = CreateColor(colorFor(normalDelta))
		label = label .. " " .. color:WrapTextInColorCode("(" .. formatDelta(normalDelta) .. ")")
	end
	text:SetTextColor(colorFor(delta))
	if icon then
		local iconTag = ICON:format(db.iconSize)
		label = db.showDistance and iconTag .. " " .. label or iconTag
	end
	text:SetText(label)
	text:Show()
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
	local stealthed = IsStealthed()
	local normalDelta = stealthed and minYards - aggroRadius(unit, false) or nil
	render(text, minYards - aggroRadius(unit, stealthed), minYards, maxYards, normalDelta)
end

local labels = {} -- every FontString created, one per nameplate frame
local active = {} -- unit token -> FontString

-- LibSharedMedia is not bundled: it is used when another addon loaded it.
local function sharedMedia()
	return LibStub and LibStub("LibSharedMedia-3.0", true)
end

-- Font names to choose from: the built-ins, then shared fonts with a new path.
local function fontNames()
	local names, paths = {}, {}
	for _, font in ipairs(FONTS) do
		table.insert(names, font[1])
		paths[font[2]:lower()] = true
	end
	local lsm = sharedMedia()
	if lsm then
		for _, name in ipairs(lsm:List("font")) do
			local path = lsm:Fetch("font", name, true)
			if path and not paths[path:lower()] then
				table.insert(names, name)
				paths[path:lower()] = true
			end
		end
	end
	return names
end

local function fontPath(name)
	name = name or AggroRadarDB.font
	for _, font in ipairs(FONTS) do
		if font[1] == name then
			return font[2]
		end
	end
	local lsm = sharedMedia()
	return lsm and lsm:Fetch("font", name, true) or STANDARD_TEXT_FONT
end

local function style(text)
	text:SetFont(fontPath(), AggroRadarDB.textSize, "OUTLINE")
	text:ClearAllPoints()
	text:SetPoint("BOTTOM", text:GetParent(), "TOP", AggroRadarDB.x, AggroRadarDB.y)
end

local function styleAll()
	for _, text in ipairs(labels) do
		style(text)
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
			-- Learning is off by default since 0.4.3: latency made pulls read short.
			-- Switch it off once for players who had the old default; their data is kept.
			if not AggroRadarDB.learningOffByDefault then
				AggroRadarDB.learning = false
				AggroRadarDB.learningOffByDefault = true
			end
			if AggroRadarDB.showIcon == nil then
				AggroRadarDB.showIcon = true
			end
			if AggroRadarDB.showNormal == nil then
				AggroRadarDB.showNormal = true
			end
			AggroRadarDB.iconAt = AggroRadarDB.iconAt or 5
			AggroRadarDB.dangerAt = AggroRadarDB.dangerAt or 0
			AggroRadarDB.cautionAt = AggroRadarDB.cautionAt or 5
			AggroRadarDB.base = AggroRadarDB.base or DEFAULT_BASE
			AggroRadarDB.font = AggroRadarDB.font or FONTS[1][1]
			AggroRadarDB.textSize = AggroRadarDB.textSize or DEFAULT_TEXT_SIZE
			AggroRadarDB.iconSize = AggroRadarDB.iconSize or DEFAULT_ICON_SIZE
			AggroRadarDB.stealthBase = AggroRadarDB.stealthBase or DEFAULT_STEALTH_BASE
			AggroRadarDB.colors = AggroRadarDB.colors or {}
			for level, color in pairs(DEFAULT_COLORS) do
				AggroRadarDB.colors[level] = AggroRadarDB.colors[level] or { unpack(color) }
			end
			AggroRadarDB.learned = AggroRadarDB.learned or {}
			AggroRadarCharDB = AggroRadarCharDB or {}
			AggroRadarCharDB.stealthLearned = AggroRadarCharDB.stealthLearned or {}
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
			style(plate.AggroRadarText)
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
hint:SetPoint("TOPLEFT", 16, -274)
hint:SetText("Position above the nameplate. Shift-click to move by 5.")

local rows = {}
local swatches = {} -- level -> color texture
local combat, distance, deltaBox, iconBox, normalBox
local refreshGaps -- defined with the radius table below
local refreshPreview -- defined with the preview below
local refreshFont -- defined with the font control below
local learningBox -- created with the Learning page below
local function refresh()
	rows.x:SetFormattedText("X offset: %d", AggroRadarDB.x)
	rows.y:SetFormattedText("Y offset: %d", AggroRadarDB.y)
	rows.iconAt:SetFormattedText("Icon at: %+d yd", AggroRadarDB.iconAt)
	rows.dangerAt:SetFormattedText("Danger at: %+d yd", AggroRadarDB.dangerAt)
	rows.cautionAt:SetFormattedText("Caution at: %+d yd", AggroRadarDB.cautionAt)
	for level, texture in pairs(swatches) do
		texture:SetColorTexture(unpack(AggroRadarDB.colors[level]))
	end
	combat:SetChecked(AggroRadarDB.showInCombat)
	distance:SetChecked(AggroRadarDB.showDistance)
	deltaBox:SetChecked(AggroRadarDB.showDelta)
	iconBox:SetChecked(AggroRadarDB.showIcon)
	normalBox:SetChecked(AggroRadarDB.showNormal)
	rows.base:SetFormattedText("Base: %d yd", AggroRadarDB.base)
	rows.stealthBase:SetFormattedText("Stealth base: %d yd", AggroRadarDB.stealthBase)
	refreshFont()
	rows.textSize:SetFormattedText("Text size: %d", AggroRadarDB.textSize)
	rows.iconSize:SetFormattedText("Icon size: %d", AggroRadarDB.iconSize)
	learningBox:SetChecked(AggroRadarDB.learning)
	styleAll()
	refreshGaps()
	refreshPreview()
end

local function addRow(parent, key, x, top, min, max)
	local label = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	label:SetPoint("TOPLEFT", x, top)
	label:SetWidth(120)
	label:SetJustifyH("LEFT")
	rows[key] = label
	for i, step in ipairs({ -1, 1 }) do
		local button = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
		button:SetSize(28, 22)
		button:SetPoint("LEFT", label, "RIGHT", (i - 1) * 32, 0)
		button:SetText(step < 0 and "-" or "+")
		button:SetScript("OnClick", function()
			local value = AggroRadarDB[key] + step * (IsShiftKeyDown() and 5 or 1)
			if min then
				value = math.min(max, math.max(min, value))
			end
			AggroRadarDB[key] = value
			-- Caution starts at or beyond danger: lowering caution stops at danger,
			-- raising danger pushes caution along.
			AggroRadarDB.cautionAt = math.max(AggroRadarDB.cautionAt, AggroRadarDB.dangerAt)
			refresh()
		end)
	end
end

local function setColor(level, r, g, b)
	AggroRadarDB.colors[level] = { r, g, b }
	refresh()
end

-- A color square after the row's label; clicking it opens the color picker.
local function addSwatch(level)
	local button = CreateFrame("Button", nil, panel)
	button:SetSize(18, 18)
	button:SetPoint("LEFT", rows[level .. "At"] or rows[level], "RIGHT", 72, 0)
	local border = button:CreateTexture(nil, "BACKGROUND")
	border:SetAllPoints()
	border:SetColorTexture(1, 1, 1)
	local fill = button:CreateTexture(nil, "ARTWORK")
	fill:SetPoint("TOPLEFT", 1, -1)
	fill:SetPoint("BOTTOMRIGHT", -1, 1)
	swatches[level] = fill
	button:SetScript("OnClick", function()
		local r, g, b = unpack(AggroRadarDB.colors[level])
		local function apply()
			setColor(level, ColorPickerFrame:GetColorRGB())
		end
		local function cancel()
			setColor(level, r, g, b)
		end
		-- Newer clients replaced the field-based setup with this function.
		if ColorPickerFrame.SetupColorPickerAndShow then
			ColorPickerFrame:SetupColorPickerAndShow({ r = r, g = g, b = b, swatchFunc = apply, cancelFunc = cancel })
		else
			ColorPickerFrame.hasOpacity = false
			ColorPickerFrame.func, ColorPickerFrame.cancelFunc = apply, cancel
			ColorPickerFrame:SetColorRGB(r, g, b)
			ColorPickerFrame:Hide()
			ColorPickerFrame:Show()
		end
	end)
end

addRow(panel, "x", 16, -294)
addRow(panel, "y", 220, -294)


combat = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
combat:SetPoint("TOPLEFT", 12, -44)
combat:SetScript("OnClick", function(self)
	AggroRadarDB.showInCombat = self:GetChecked()
end)
local combatLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
combatLabel:SetPoint("LEFT", combat, "RIGHT", 4, 0)
combatLabel:SetText("Show while you are in combat")

local levelHint = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
levelHint:SetPoint("TOPLEFT", 16, -80)
levelHint:SetText("Yards to the aggro radius where each starts (+ outside, - inside)")

addRow(panel, "iconAt", 16, -102, MIN_AT, MAX_AT)
addRow(panel, "dangerAt", 16, -130, MIN_AT, MAX_AT)
addRow(panel, "cautionAt", 16, -158, MIN_AT, MAX_AT)
local farLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
farLabel:SetPoint("TOPLEFT", 16, -186)
farLabel:SetWidth(120)
farLabel:SetJustifyH("LEFT")
farLabel:SetText("Far: beyond caution")
rows.far = farLabel
for level in pairs(DEFAULT_COLORS) do
	addSwatch(level)
end

local resetColors = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
resetColors:SetSize(80, 22)
-- Resets sit at the right edge, away from the other controls.
resetColors:SetPoint("RIGHT", panel, "TOPRIGHT", -16, -193)
resetColors:SetText("Reset")
resetColors:SetScript("OnClick", function()
	for level, color in pairs(DEFAULT_COLORS) do
		AggroRadarDB.colors[level] = { unpack(color) }
	end
	refresh()
end)

-- Display checkboxes, in a column right of the level rows.
local function addCheck(key, row, text)
	local check = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
	-- Just right of the color squares: label 120 + gap 72 + swatch 18 + gap 16.
	check:SetPoint("LEFT", rows[row], "LEFT", 226, 0)
	check:SetScript("OnClick", function(self)
		AggroRadarDB[key] = self:GetChecked()
		refresh()
	end)
	local label = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	label:SetPoint("LEFT", check, "RIGHT", 4, 0)
	label:SetText(text)
	return check
end
iconBox = addCheck("showIcon", "iconAt", "Enable warning icon")
distance = addCheck("showDistance", "dangerAt", "Enable number")
deltaBox = addCheck("showDelta", "cautionAt", "Yards to radius, not distance")
normalBox = addCheck("showNormal", "far", "In stealth, add normal radius")

local textHint = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
textHint:SetPoint("TOPLEFT", 16, -222)
textHint:SetText("Text")

local fontLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
fontLabel:SetPoint("TOPLEFT", 16, -246)
fontLabel:SetJustifyH("LEFT")
rows.font = fontLabel

local function chooseFont(name)
	AggroRadarDB.font = name
	refresh()
end

-- The game's menu refuses SetFont on its entries, so previews use font objects.
local fontObjects = {} -- font path -> font object
local function fontObject(path)
	if not fontObjects[path] then
		local object = CreateFont("AggroRadarFont" .. (#fontObjects + 1))
		object:SetFont(path, 14, "")
		table.insert(fontObjects, object)
		fontObjects[path] = object
	end
	return fontObjects[path]
end

local ok, fontDropdown = pcall(CreateFrame, "DropdownButton", nil, panel, "WowStyle1DropdownTemplate")
if ok and fontDropdown and fontDropdown.SetupMenu then
	fontLabel:SetText("Font:")
	fontDropdown:SetPoint("LEFT", fontLabel, "RIGHT", 12, 0)
	fontDropdown:SetWidth(200)
	local function buildMenu(_, root)
		for _, name in ipairs(fontNames()) do
			local entry = root:CreateRadio(name, function()
				return AggroRadarDB.font == name
			end, function()
				chooseFont(name)
			end)
			-- Menu buttons are pooled with other menus: draw this entry in its own
			-- font, and give the button its own font back when it returns to the pool.
			entry:AddInitializer(function(button)
				local text = button.fontString
				if text then
					text.aggroRadarOriginal = text.aggroRadarOriginal or text:GetFontObject()
					text:SetFontObject(fontObject(fontPath(name)))
				end
			end)
			entry:AddResetter(function(button)
				local text = button.fontString
				if text and text.aggroRadarOriginal then
					text:SetFontObject(text.aggroRadarOriginal)
				end
			end)
		end
	end
	-- SetupMenu builds the menu at once, which reads the saved settings, so it has
	-- to wait until they are loaded.
	function refreshFont()
		fontDropdown:SetupMenu(buildMenu)
	end
else
	-- Clients without the dropdown: cycle through the fonts.
	fontDropdown = nil
	fontLabel:SetWidth(200)
	for i, step in ipairs({ -1, 1 }) do
		local button = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
		button:SetSize(28, 22)
		button:SetPoint("LEFT", fontLabel, "RIGHT", (i - 1) * 32, 0)
		button:SetText(step < 0 and "<" or ">")
		button:SetScript("OnClick", function()
			local names, current = fontNames(), 1
			for index, name in ipairs(names) do
				if name == AggroRadarDB.font then
					current = index
				end
			end
			local move = step * (IsShiftKeyDown() and 5 or 1)
			chooseFont(names[(current - 1 + move) % #names + 1])
		end)
	end
	function refreshFont()
		fontLabel:SetFormattedText("Font: %s", AggroRadarDB.font)
	end
end

addRow(panel, "textSize", 16, -322, 8, 24)
addRow(panel, "iconSize", 220, -322, 8, 32)

local resetText = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
resetText:SetSize(80, 22)
resetText:SetPoint("RIGHT", panel, "TOPRIGHT", -16, -329)
resetText:SetText("Reset")
resetText:SetScript("OnClick", function()
	AggroRadarDB.x, AggroRadarDB.y = DEFAULT_X, DEFAULT_Y
	AggroRadarDB.font = FONTS[1][1]
	AggroRadarDB.textSize, AggroRadarDB.iconSize = DEFAULT_TEXT_SIZE, DEFAULT_ICON_SIZE
	refresh()
end)

local previewHint = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
previewHint:SetPoint("TOPLEFT", 16, -360)

local previewBox = CreateFrame("Frame", nil, panel)
previewBox:SetPoint("TOPLEFT", 16, -380)
previewBox:SetSize(540, 44)
local previewBackground = previewBox:CreateTexture(nil, "BACKGROUND")
previewBackground:SetAllPoints()
previewBackground:SetColorTexture(0, 0, 0, 0.6)

-- Samples for a 17 yd radius: delta = near end of the distance range - 17.
local SAMPLES = { { 30, 35 }, { 20, 25 }, { 10, 15 } }
local previews = {}
for i in ipairs(SAMPLES) do
	local text = previewBox:CreateFontString(nil, "OVERLAY")
	text:SetPoint("CENTER", previewBox, "LEFT", 90 + (i - 1) * 180, 0)
	previews[i] = text
end

function refreshPreview()
	-- The normal radius only shows in stealth, so preview that state: 7 yd larger,
	-- the difference between the default bases.
	local stealthed = AggroRadarDB.showNormal and AggroRadarDB.showDistance
	previewHint:SetFormattedText("Preview%s: mobs 13, 3 and 7 yd from their %s radius",
		stealthed and " in stealth" or "", stealthed and "stealth" or "aggro")
	for i, sample in ipairs(SAMPLES) do
		local text = previews[i]
		text:SetFont(fontPath(), AggroRadarDB.textSize, "OUTLINE")
		local delta = sample[1] - 17
		render(text, delta, sample[1], sample[2], stealthed and delta - 7 or nil)
	end
end

panel:SetScript("OnShow", refresh)

local category = Settings.RegisterCanvasLayoutCategory(panel, "AggroRadar")
Settings.RegisterAddOnCategory(category)

-- Second page: how the radius is estimated.
local learnPanel = CreateFrame("Frame")
learnPanel:Hide()

local learnTitle = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
learnTitle:SetPoint("TOPLEFT", 16, -16)
learnTitle:SetText("Learning")

local learnHint = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
learnHint:SetPoint("TOPLEFT", learnTitle, "BOTTOMLEFT", 0, -8)
learnHint:SetText("Radius = base + level gap, until a level gap has " .. MIN_SAMPLES .. " learned pulls. Shift-click to move by 5.")

learningBox = CreateFrame("CheckButton", nil, learnPanel, "UICheckButtonTemplate")
learningBox:SetPoint("TOPLEFT", 12, -60)
learningBox:SetScript("OnClick", function(self)
	AggroRadarDB.learning = self:GetChecked()
	refresh()
end)
local learningLabel = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
learningLabel:SetPoint("LEFT", learningBox, "RIGHT", 4, 0)
learningLabel:SetText("Enable learning (beta, may be inaccurate; off: only base + level gap)")

addRow(learnPanel, "base", 16, -100, 5, 30)
addRow(learnPanel, "stealthBase", 220, -100, 0, 15)

local GAPS_SHOWN = 10
local TABLE_TOP = -180

-- Column x offsets: level gap, then radius and source for aggro and for stealth.
local COLUMNS = { gap = 16, aggro = 90, stealth = 300 }

local function addHeading(x, text)
	local heading = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	heading:SetPoint("TOPLEFT", x, -136)
	heading:SetText(text)
	return heading
end
addHeading(COLUMNS.gap, "Level gap")
local aggroHeading = addHeading(COLUMNS.aggro, "Aggro radius")
local stealthHeading = addHeading(COLUMNS.stealth, "Stealth radius (this character)")

local gapRows = {} -- level gap -> { aggro = { radius, source }, stealth = { radius, source } }
for gap = -GAPS_SHOWN, GAPS_SHOWN do
	local y = TABLE_TOP - (gap + GAPS_SHOWN) * 15
	local gapText = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	gapText:SetPoint("TOPLEFT", COLUMNS.gap, y)
	gapText:SetFormattedText("%+d", gap)
	local row = {}
	for _, kind in ipairs({ "aggro", "stealth" }) do
		local radius = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		radius:SetPoint("TOPLEFT", COLUMNS[kind], y)
		local source = learnPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		source:SetPoint("TOPLEFT", COLUMNS[kind] + 44, y)
		row[kind] = { radius, source }
	end
	gapRows[gap] = row
end

function refreshGaps()
	local playerLevel = UnitLevel("player")
	for gap, row in pairs(gapRows) do
		local mobLevel = playerLevel + gap
		for kind, cells in pairs(row) do
			local stealthed = kind == "stealth"
			if mobLevel < 1 then
				cells[1]:SetText("-")
				cells[2]:SetText("")
			else
				local radius, source = radiusFor(mobLevel, playerLevel, stealthed)
				local learned = learnedTable(stealthed)[gap]
				local pulls = learned and learned.n or 0
				cells[1]:SetFormattedText("%d yd", radius)
				if source == "learned" then
					cells[2]:SetFormattedText("learned, %d pulls", pulls)
				else
					cells[2]:SetFormattedText("%s (%d/%d pulls)", source, pulls, MIN_SAMPLES)
				end
			end
		end
	end
end

local function addReset(heading, stealthed, message)
	local button = CreateFrame("Button", nil, learnPanel, "UIPanelButtonTemplate")
	button:SetSize(80, 22)
	button:SetPoint("TOPLEFT", heading, "BOTTOMLEFT", 0, -2)
	button:SetText("Reset")
	button:SetScript("OnClick", function()
		wipe(learnedTable(stealthed))
		print("AggroRadar: " .. message)
		refreshGaps()
	end)
end
addReset(aggroHeading, false, "learned aggro pulls cleared.")
addReset(stealthHeading, true, "learned stealth pulls cleared for this character.")

learnPanel:SetScript("OnShow", refresh)
Settings.RegisterCanvasLayoutSubcategory(category, learnPanel, "Learning")

local function test()
	if not UnitExists("target") then
		print("AggroRadar: target a mob first.")
		return
	end
	local mobLevel, playerLevel = UnitLevel("target"), UnitLevel("player")
	local radius, source = aggroRadius("target", IsStealthed())
	local learned = learnedTable(IsStealthed())[mobLevel - playerLevel]
	print(("AggroRadar: target level %d, player level %d, gray %s, stealthed %s"):format(
		mobLevel, playerLevel, tostring(isGray(mobLevel)), tostring(IsStealthed())))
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
