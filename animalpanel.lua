-- Zildo's Animal Panel v1.0.1
--
-- Standalone on-screen herd dashboard for Farming Simulator 25.
-- ZERO DEPENDENCIES: works with vanilla and animal-overhaul mods. If the NX
-- Feed Calculator mod happens to be loaded its figures are used for exact
-- parity, but it is never required.
--
-- One line per barn: name (honors in-game renames), head count, days of feed
-- left, output storage with percent-of-full (milk, slurry, manure), and
-- herd-live production rates (milk, eggs, goat milk, wool, slurry). A red
-- banner warns when any barn drops to <=1 day of feed. The panel is movable
-- and resizable via an on-screen edit mode (the '...' button), and position and
-- size persist across sessions.
--
-- Every figure is read live from the engine's own husbandry APIs -- the same
-- numbers the game's barn info screens show -- recomputed every ~2 seconds.
-- Nothing touches the savegame; the mod only stores panel position/size.

local TAG = "[AnimalPanel]"
local function L(m) print(TAG .. " " .. tostring(m)) end

local FOOD_ALERT_LITERS = 20000
local SILO_ALERT_LITERS = 20000
local FOOD_ALERT_DAYS = 1.0
local MAX_BARN_REPORT = 16
local MAX_SILO_REPORT = 16
local TEST_BANNER = false
local TELEMETRY_DEBUG = false
local SCAN_EVERY = 120

local latestBarns = {}
local latestSilos = {}
local bannerDraws = 0
local drawHookInstalled = false
local scanFrames = 0

local function barnName(pl)
	if type(pl) ~= "table" then return "?" end
	for _, k in ipairs({ "customName", "displayName", "i18mName" }) do
		if type(pl[k]) == "string" and pl[k] ~= "" then return pl[k] end
	end
	for _, mth in ipairs({ "getDisplayName", "getName" }) do
		if type(pl[mth]) == "function" then
			local ok, n = pcall(function() return pl[mth](pl) end)
			if ok and type(n) == "string" and n ~= "" then return n end
		end
	end
	if type(pl.name) == "string" and pl.name ~= "" then return pl.name end
	return "?"
end

local function fillTypeName(idx)
	if type(idx) == "number" and g_fillTypeManager and g_fillTypeManager.getFillTypeTitleByIndex then
		local ok, n = pcall(function() return g_fillTypeManager:getFillTypeTitleByIndex(idx) end)
		if ok and type(n) == "string" and n ~= "" then return n end
	end
	return "?"
end

-- ---------------- animal / feed ----------------
local function getClusters(placeable)
	local candidates = {}
	if placeable.spec_husbandryAnimals then
		candidates[#candidates + 1] = placeable.spec_husbandryAnimals
		-- Engine path: clusters live on the spec's clusterSystem, not the spec.
		if type(placeable.spec_husbandryAnimals.clusterSystem) == "table" then
			candidates[#candidates + 1] = placeable.spec_husbandryAnimals.clusterSystem
		end
	end
	candidates[#candidates + 1] = placeable
	for _, holder in ipairs(candidates) do
		if type(holder) == "table" then
			if type(holder.getClusters) == "function" then
				local ok, clusters = pcall(holder.getClusters, holder)
				if ok and type(clusters) == "table" then return clusters end
			end
			if type(holder.clusters) == "table" then return holder.clusters end
		end
	end
	return nil
end

local function barnHead(placeable)
	if type(placeable) ~= "table" then return 0 end
	-- Documented engine spec method (PlaceableHusbandryAnimals:getNumOfAnimals).
	if type(placeable.getNumOfAnimals) == "function" then
		local ok, n = pcall(placeable.getNumOfAnimals, placeable)
		if ok and tonumber(n) and tonumber(n) > 0 then return tonumber(n) end
	end
	local clusters = getClusters(placeable)
	if clusters == nil then return 0 end
	local total = 0
	for _, c in pairs(clusters) do
		if type(c) == "table" then
			-- Engine clusters store the count in the numAnimals field; older
			-- mod-era accessors used as fallbacks.
			local n = c.numAnimals
				or (c.getClusterHeadcount and c:getClusterHeadcount())
				or c.headcount or 0
			total = total + (tonumber(n) or 0)
		end
	end
	return total
end

local function animalTypeIndex(placeable)
	if type(placeable) ~= "table" then return nil end
	if placeable.spec_husbandryAnimals and placeable.spec_husbandryAnimals.animalTypeIndex then
		return placeable.spec_husbandryAnimals.animalTypeIndex
	end
	if placeable.spec_husbandryFood and placeable.spec_husbandryFood.animalTypeIndex then
		return placeable.spec_husbandryFood.animalTypeIndex
	end
	return nil
end

local recipeCache = {}
local function getFoodRecipe(atype)
	if atype == nil then return nil end
	if recipeCache[atype] ~= nil then return recipeCache[atype] end
	local m = g_currentMission
	if type(m) ~= "table" or type(m.animalFoodSystem) ~= "table" then return nil end
	local afs = m.animalFoodSystem
	local recipe = nil
	if type(afs.getAnimalFood) == "function" then
		local ok, r = pcall(afs.getAnimalFood, afs, atype)
		if ok and type(r) == "table" then recipe = r end
	end
	recipeCache[atype] = recipe
	return recipe
end

local function foodOnHand(placeable, atype)
	local m = g_currentMission
	if type(m) ~= "table" or type(m.animalFoodSystem) ~= "table" then return nil end
	local afs = m.animalFoodSystem
	local recipe = getFoodRecipe(atype)
	if type(recipe) ~= "table" or type(recipe.groups) ~= "table" then return nil end
	local total, found = 0, false
	for _, group in pairs(recipe.groups) do
		if type(group) == "table" and type(group.fillTypes) == "table" then
			for _, ft in pairs(group.fillTypes) do
				local ok, avail = pcall(placeable.getAvailableFood, placeable, ft)
				if ok and type(avail) == "number" and avail > 0 then
					total = total + avail
					found = true
				end
			end
		end
	end
	return found and total or nil
end

local function pastureLitres(placeable)
	if type(placeable) ~= "table" then return 0 end
	local meadow = placeable.spec_husbandryMeadow
	if type(meadow) == "table" and type(meadow.fillLevels) == "table" then
		local total = 0
		for _, level in pairs(meadow.fillLevels) do
			if type(level) == "number" and level > 0 then total = total + level end
		end
		return total
	end
	return 0
end

-- Best-effort: what a silo / fillable holds -> {fill=<type name>, litres=N} or nil.
-- Bunker silos are density-map based and fiddly; any miss here just skips that
-- silo -- it must never break the build.
local function describeFill(pl)
	if type(pl) ~= "table" then return nil end
	local spec = pl.spec_bunkerSilo
	if type(spec) == "table" and type(spec.bunkerSilo) == "table" then
		local lvl = spec.bunkerSilo.fillLevel
		if type(lvl) == "number" and lvl > 0 then
			local bt = spec.bunkerSilo.inputFillType or spec.bunkerSilo.fillType
			return { fill = fillTypeName(bt), litres = lvl }
		end
	end
	if type(pl.getFillUnitFillLevel) == "function" and type(pl.getFillUnitFillType) == "function" then
		local n = 0
		if type(pl.getFillUnitCount) == "function" then
			local ok, c = pcall(pl.getFillUnitCount, pl)
			if ok and type(c) == "number" then n = c end
		end
		for i = 1, (n > 0 and n or 4) do
			local okL, lv = pcall(pl.getFillUnitFillLevel, pl, i)
			if okL and type(lv) == "number" and lv > 0 then
				local okT, ft = pcall(pl.getFillUnitFillType, pl, i)
				return { fill = fillTypeName(okT and ft or nil), litres = lv }
			end
		end
	end
	return nil
end

-- Walk every stocked barn (name + head + feed on hand) and every silo/fillable.
-- Feed on hand comes from the NX FeedCalculator (NXHerdMeter) when it is loaded,
-- so it matches that tool; otherwise the built-in food recipe scan is used.
local function scanFarms()
	for i = #latestBarns, 1, -1 do latestBarns[i] = nil end
	for i = #latestSilos, 1, -1 do latestSilos[i] = nil end

	local out = {}
	local m = g_currentMission
	local ps = m and m.placeableSystem

	local useNX = false
	if type(NXHerdMeter) == "table"
			and type(NXHerdMeter.eachHusbandry) == "function"
			and type(NXHerdMeter.Stores) == "table"
			and type(NXHerdMeter.Stores.feedOnHand) == "function" then
		useNX = true
	end

	local nBarns = 0
	local nHead = 0
	local minFeed = nil
	local worstName = nil
	local minDays = nil
	local worstDaysName = nil
	local repBarns = 0
	local repSilos = 0

-- Husbandry output storage (milk / slurry / solid manure) via the engine's
-- own husbandry storage API (reads the barn's unloading station).
local OUT_FILLTYPES = {
	{ key = "milk",   name = "milk" },
	{ key = "slurry", name = "liquidManure" },
	{ key = "manure", name = "manure" },
}
local function barnOutputs(pl)
	local list = {}
	if type(pl.getHusbandryFillLevel) ~= "function"
			or type(pl.getHusbandryCapacity) ~= "function"
			or type(g_fillTypeManager) ~= "table"
			or type(g_fillTypeManager.getFillTypeIndexByName) ~= "function" then
		return list
	end
	for _, ft in ipairs(OUT_FILLTYPES) do
		local ok, idx = pcall(g_fillTypeManager.getFillTypeIndexByName, g_fillTypeManager, ft.name)
		if ok and tonumber(idx) and tonumber(idx) > 0 then
			local okL, lvl = pcall(pl.getHusbandryFillLevel, pl, idx)
			local okC, cap = pcall(pl.getHusbandryCapacity, pl, idx)
			if okL and okC and tonumber(cap) and tonumber(cap) > 0 then
				list[#list + 1] = { key = ft.key,
					lvl = math.floor(tonumber(lvl) or 0), cap = math.floor(tonumber(cap)) }
			end
		end
	end
	return list
end

local function barnRates(pl)
	local rates = {}
	if type(g_fillTypeManager) ~= "table"
			or type(g_fillTypeManager.getFillTypeNameByIndex) ~= "function" then
		return rates
	end
	-- NOTE: pairs(), NOT ipairs() -- a barn missing one of these specs leaves a
	-- nil hole in the list and ipairs would stop at the first nil.
	for _, spec in pairs({ pl.spec_husbandryMilk, pl.spec_husbandryPallets,
		pl.spec_husbandryLiquidManure }) do
		if type(spec) == "table" then
			if type(spec.litersPerHour) == "table" then
				-- milk & pallets: table keyed by fillTypeIndex
				for idx, v in pairs(spec.litersPerHour) do
					local lph = tonumber(v)
					if lph and lph > 0 and type(idx) == "number" then
						local ok, nm = pcall(g_fillTypeManager.getFillTypeNameByIndex, g_fillTypeManager, idx)
						if ok and type(nm) == "string" then
							-- engine fillType names are UPPERCASE (e.g. "MILK")
							nm = nm:lower()
							if nm == "liquidmanure" then nm = "slurry" end
							rates[nm] = (rates[nm] or 0) + lph * 24
						end
					end
				end
			elseif type(spec.litersPerHour) == "number" and tonumber(spec.fillType) then
				-- liquid manure: single number + spec.fillType
				local lph = tonumber(spec.litersPerHour)
				if lph and lph > 0 then
					local ok, nm = pcall(g_fillTypeManager.getFillTypeNameByIndex, g_fillTypeManager, tonumber(spec.fillType))
					if ok and type(nm) == "string" then
						nm = nm:lower()
						if nm == "liquidmanure" then nm = "slurry" end
						rates[nm] = (rates[nm] or 0) + lph * 24
					end
				end
			end
		end
	end
	return rates
end

	local function recordBarn(pl)
		-- Head comes from the Feed Calculator when present (its survey reads
		-- records that animal mods may keep out of getClusters); fall back to
		-- our own cluster scan when it is absent.
		local head = 0
		local daily = nil
		if useNX then
			if type(NXHerdMeter.Stores) == "table" and type(NXHerdMeter.Stores.identify) == "function"
					and type(NXHerdMeter.reports) == "table" then
				local ok, key = pcall(NXHerdMeter.Stores.identify, pl)
				if ok then
					local rep = NXHerdMeter.reports[key]
					if type(rep) == "table" then
						head = tonumber(rep.head) or 0
						daily = tonumber(rep.dailyFood)
					end
				end
			end
			if (head <= 0 and daily == nil)
					and type(NXHerdMeter.Demand) == "table" and type(NXHerdMeter.Demand.survey) == "function" then
				local ok, rep = pcall(NXHerdMeter.Demand.survey, pl)
				if ok and type(rep) == "table" then
					head = tonumber(rep.head) or 0
					if daily == nil then
						daily = (type(rep.dailyIntake) == "table") and (tonumber(rep.dailyIntake.food) or 0) or nil
					end
				end
			end
		end
		if head <= 0 then head = barnHead(pl) end

		local feed
		if useNX then
			local ok, trough, grazing, total = pcall(NXHerdMeter.Stores.feedOnHand, pl)
			if ok and type(total) == "number" then
				feed = total
			elseif ok and type(trough) == "number" then
				feed = trough + (type(grazing) == "number" and grazing or 0)
			else
				feed = (foodOnHand(pl, animalTypeIndex(pl)) or 0) + pastureLitres(pl)
			end
		else
			feed = (foodOnHand(pl, animalTypeIndex(pl)) or 0) + pastureLitres(pl)
		end
		feed = feed or 0

		-- Read the same engine-published food rate as Feed Calculator, without
		-- relying on its Lua namespace being visible across mods.
		local foodSpec = pl.spec_husbandryFood
		local hourly = type(foodSpec) == "table" and tonumber(foodSpec.litersPerHour) or nil
		if hourly ~= nil then daily = hourly * 24 end

		-- Feed Calculator's own rule: report a barn that has a head, a feed
		-- figure, or a published daily rate -- even when an animal mod hides
		-- the cluster records (head can read 0 for a stocked barn).
		if head <= 0 and feed <= 0 and (daily == nil or daily <= 0) then return end

		nBarns = nBarns + 1
		nHead = nHead + head

		local nm = barnName(pl)
		if minFeed == nil or feed < minFeed then
			minFeed = feed
			worstName = nm
		end
		-- Days of feed on hand: litres / daily consumption. Matches the Feed
		-- Calculator's daysOfCover(stock, dailyIntake.food). nil when the barn
		-- publishes no daily rate (can't compute a span).
		local days = (type(daily) == "number" and daily > 0) and (feed / daily) or nil
		if days ~= nil and (minDays == nil or days < minDays) then
			minDays = days
			worstDaysName = nm
		end
		if repBarns < MAX_BARN_REPORT then
			repBarns = repBarns + 1
			local outs = barnOutputs(pl)
			local rates = barnRates(pl)
			for _, o in ipairs(outs) do o.rate = rates[o.key] end
			for nm, r in pairs(rates) do
				local found = false
				for _, o in ipairs(outs) do
					if o.key == nm then found = true break end
				end
				if not found then
					outs[#outs + 1] = { key = nm, lvl = nil, cap = nil, rate = r }
				end
			end
			latestBarns[repBarns] = { name = nm, head = head, feed = math.floor(feed), days = days, outs = outs }
			out[#out + 1] = "barn" .. repBarns .. "=" .. nm
			out[#out + 1] = "barn" .. repBarns .. "head=" .. head
			out[#out + 1] = "barn" .. repBarns .. "feed=" .. math.floor(feed)
			out[#out + 1] = "barn" .. repBarns .. "days=" .. (days and string.format("%.1f", days) or "?")
			for _, o in ipairs(outs) do
				if o.cap then
					out[#out + 1] = string.format("barn%d_%s=%d/%d(%.0f%%)",
						repBarns, o.key, o.lvl, o.cap, o.lvl / o.cap * 100)
				end
				if o.rate then
					out[#out + 1] = string.format("barn%d_%srate=%d/d", repBarns, o.key, math.floor(o.rate))
				end
			end
			if TELEMETRY_DEBUG then
				local dbgSpecs = { { "pal", pl.spec_husbandryPallets },
					{ "milk", pl.spec_husbandryMilk },
					{ "liq", pl.spec_husbandryLiquidManure } }
				for _, e in ipairs(dbgSpecs) do
					local spec = e[2]
					if type(spec) == "table" then
						local parts = {}
						local lph = spec.litersPerHour
						if type(lph) == "table" then
							for i, v in pairs(lph) do
								local ok2, nm2 = pcall(g_fillTypeManager.getFillTypeNameByIndex, g_fillTypeManager, i)
								parts[#parts + 1] = tostring(ok2 and nm2 or i) .. "=" .. tostring(v)
							end
						elseif type(lph) == "number" then
							parts[#parts + 1] = "n=" .. tostring(lph)
						end
						local pend = spec.pendingLiters
						if type(pend) == "table" then
							for i, v in pairs(pend) do
								if (tonumber(v) or 0) > 0 then
									parts[#parts + 1] = "p" .. tostring(i) .. "=" .. string.format("%.0f", tonumber(v))
								end
							end
						end
						if #parts > 0 then
							out[#out + 1] = "barn" .. repBarns .. "_" .. e[1] .. "dbg=" .. table.concat(parts, ",")
						else
							out[#out + 1] = "barn" .. repBarns .. "_" .. e[1] .. "dbg=EMPTY"
						end
					end
				end
			end
		end
	end

	local function recordSilo(pl)
		local fill = describeFill(pl)
		if fill == nil then return end
		if repSilos < MAX_SILO_REPORT then
			repSilos = repSilos + 1
			local nm = barnName(pl)
			latestSilos[repSilos] = { name = nm, fill = fill.fill, litres = math.floor(fill.litres) }
			out[#out + 1] = "silo" .. repSilos .. "=" .. nm
			out[#out + 1] = "silo" .. repSilos .. "type=" .. fill.fill
			out[#out + 1] = "silo" .. repSilos .. "litres=" .. math.floor(fill.litres)
		end
	end

	if useNX then
		local ok, err = pcall(NXHerdMeter.eachHusbandry, recordBarn)
		if not ok then L("NXHerdMeter.eachHusbandry err: " .. tostring(err)) end
	end

	-- Silos/fillables are not covered by FeedCalculator, so walk placeables for
	-- those always; barns too when the calculator is absent.
	if type(ps) == "table" and type(ps.placeables) == "table" then
		for _, pl in pairs(ps.placeables) do
			if type(pl) ~= "table" then
				-- skip
			elseif pl.spec_husbandryAnimals ~= nil then
				if not useNX then recordBarn(pl) end
			else
				recordSilo(pl)
			end
		end
	end

	out[#out + 1] = "nBarns=" .. nBarns
	out[#out + 1] = "nHead=" .. nHead
	if minFeed ~= nil then
		out[#out + 1] = "minFeed=" .. math.floor(minFeed)
	end
	if minDays ~= nil then
		out[#out + 1] = "minDays=" .. string.format("%.1f", minDays)
		if minDays <= FOOD_ALERT_DAYS then
			out[#out + 1] = "worstBarn=" .. worstDaysName
			out[#out + 1] = string.format(
				"ALERT=LOWFEED %s at %.1f days of feed", worstDaysName, minDays)
		end
	end
	return out
end

-- ---------------- on-screen LOW alert (draw-wrap) ----------------
-- FeedCalculator is updateable-only (no on-screen draw), so this mod supplies the
-- visual. There is no mission:addHud() list API in FS25 (the mission has one
-- composite self.hud), and the HUD base class is NOT in a mod's global scope, so
-- we wrap the mission's own draw() -- the render phase -- and paint the banner
-- AFTER the base HUD has drawn. Same GIANTS primitives IngameMessage uses
-- (screen-space 0-1 coords, a rounded rect, renderText per line), all pcall-
-- guarded; if anything misbehaves the file still reports.
local function drawAlertBanner()
	local lowBName, lowBDays, lowBFeed = nil, nil, nil
	for i = 1, #latestBarns do
		local b = latestBarns[i]
		if b and b.days ~= nil and (lowBDays == nil or b.days < lowBDays) then
			lowBDays = b.days
			lowBName = b.name
			lowBFeed = b.feed
		end
	end
	local lowSName, lowSLitres = nil, nil
	for i = 1, #latestSilos do
		local s = latestSilos[i]
		-- only flag silos that HOLD something but are running low (empty = normal)
		if s and s.litres ~= nil and s.litres > 0 and s.litres <= SILO_ALERT_LITERS
				and (lowSLitres == nil or s.litres < lowSLitres) then
			lowSLitres = s.litres
			lowSName = s.name
		end
	end

	local lines = {}
	if lowBDays ~= nil and lowBDays <= FOOD_ALERT_DAYS then
		lines[#lines + 1] = string.format("FEED  %s  %.1f days  (%d L)", lowBName, lowBDays, lowBFeed or 0)
	end
	if lowSLitres ~= nil then
		lines[#lines + 1] = string.format("SILO  %s  %d L", lowSName, math.floor(lowSLitres))
	end
	if #lines == 0 and TEST_BANNER then
		lines[#lines + 1] = "TELEMETRY banner test - no low-feed trigger right now"
	end
	if #lines == 0 then return end

	if type(renderText) ~= "function" or type(getTextWidth) ~= "function"
			or type(drawFilledRectRound) ~= "function" then
		return
	end

	-- don't paint over the pause menu / full GUI (best effort)
	if type(g_gui) == "table" and type(g_gui.getIsGuiVisible) == "function" then
		local ok, v = pcall(g_gui.getIsGuiVisible, g_gui)
		if ok and v then return end
	end

	bannerDraws = bannerDraws + 1

	pcall(function()
		local fontSize = 0.030
		local padX = 0.030
		local padY = 0.020
		local lineGap = 0.045
		local maxW = 0
		for i = 1, #lines do
			local w = getTextWidth(fontSize, lines[i])
			if w > maxW then maxW = w end
		end
		local bw = maxW + 2 * padX
		local bh = lineGap * #lines + 2 * padY
		local boxTop = 0.975
		local boxBottom = boxTop - bh
		local bx = 0.5 - bw * 0.5
		local alpha = 0.55 + 0.25 * math.abs(math.sin(bannerDraws * 0.12))
		drawFilledRectRound(bx, boxBottom, bw, bh, 0.5, 0.72, 0.10, 0.08, alpha)
		setTextColor(1, 1, 1, 1)
		setTextBold(true)
		if type(RenderText) == "table" then
			setTextAlignment(RenderText.ALIGN_LEFT)
			setTextVerticalAlignment(RenderText.VERTICAL_ALIGN_BASELINE)
		end
		local y = boxTop - padY - fontSize
		for i = 1, #lines do
			renderText(bx + padX, y, fontSize, lines[i])
			y = y - lineGap
		end
		setTextBold(false)
	end)
end

-- ---------------- on-screen farm panel (draw-wrap) ----------------
-- Persistent left-side readout of live herd data: one line per barn with
-- head count and days of feed. Same primitives as the banner. Placed under
-- the minimap (top edge 0.80) so the stock HUD stays clear.
local function fmtThousands(n)
	local s = tostring(math.floor(tonumber(n) or 0))
	local minus = ""
	if s:sub(1, 1) == "-" then minus = "-" s = s:sub(2) end
	local changed
	repeat
		s, changed = s:gsub("^(%d+)(%d%d%d)", "%1,%2")
	until changed == 0
	return minus .. s
end

-- Panel position is drag-movable (ProductionWatcher pattern: addModEventListener
-- mouseEvent + engine XML settings, which bypass the io sandbox).
local panelX, panelY = 0.015, 0.800
local fontScale = 1.0
local panelRect = nil
local dotsRect = nil
local gripRect = nil
local resizing = false
local resizeStartX, resizeStartY, resizeStartScale = 0, 0, 1
local moveMode = false
local dragging, dragOffX, dragOffY = false, 0, 0
local camSave = nil
local lastVehicle = nil

local function drawFarmPanel()
	if #latestBarns == 0 then return end
	if type(renderText) ~= "function" or type(drawFilledRectRound) ~= "function" then
		return
	end
	if type(g_gui) == "table" and type(g_gui.getIsGuiVisible) == "function" then
		local ok, v = pcall(g_gui.getIsGuiVisible, g_gui)
		if ok and v then return end
	end

	pcall(function()
		local headSize = 0.016 * fontScale
		local lineSize = 0.018 * fontScale
		local outSize  = 0.014 * fontScale
		local lineGap  = 0.026 * fontScale
		local outGap   = 0.020 * fontScale
		local padX = 0.010 * fontScale
		local padY = 0.010 * fontScale
		local left = panelX
		local top = panelY
		local n = #latestBarns
		local numOuts = 0
		for i = 1, n do
			local b = latestBarns[i]
			if b and b.outs and #b.outs > 0 then numOuts = numOuts + 1 end
		end
		local bh = padY * 2 + headSize + lineGap * n + outGap * numOuts
		local bw = 0.360 * fontScale
		local bx = left
		local by = top - bh
		panelRect = { x = bx, y = by, w = bw, h = bh }
		if moveMode then
			-- ProductionWatcher-style visible interaction mode: highlight border
			-- plus an on-screen hint while the cursor is up.
			drawFilledRectRound(bx - 0.003, by - 0.003, bw + 0.006, bh + 0.006,
				0.5, 1.0, 0.62, 0.15, 0.9)
		end
		drawFilledRectRound(bx, by, bw, bh, 0.5, 0.05, 0.07, 0.05, 0.62)
		-- settings '...' button, top-right corner of the panel (ProductionWatcher
		-- style: click it to enter edit mode, click again to finish)
		local gs = 0.024 * fontScale
		local gx = bx + bw - gs - 0.004
		local gy = by + bh - gs - 0.004
		dotsRect = { x = gx, y = gy, w = gs, h = gs }
		if moveMode then
			drawFilledRectRound(gx, gy, gs, gs, 0.5, 1.0, 0.62, 0.15, 0.95)
		else
			drawFilledRectRound(gx, gy, gs, gs, 0.5, 0.25, 0.28, 0.32, 0.95)
		end
		if type(RenderText) == "table" then
			setTextAlignment(RenderText.ALIGN_CENTER)
		end
		setTextColor(1, 1, 1, 0.95)
		renderText(gx + gs * 0.5, gy + gs * 0.28, 0.016 * fontScale, "...")
		if type(RenderText) == "table" then
			setTextAlignment(RenderText.ALIGN_LEFT)
		end
		if moveMode then
			setTextColor(1.0, 0.75, 0.3, 1)
			renderText(bx, by - 0.020 * fontScale, 0.014 * fontScale,
				"DRAG TO MOVE   -   DRAG BLUE CORNER TAB TO RESIZE   -   CLICK '...' TO FINISH")
			-- resize grip: bottom-right corner tab (mouseEvent path only; the
			-- mouse wheel does not reach mods through inputAxis in FS25)
			local ts = 0.018 * fontScale
			local tx = bx + bw - ts
			local ty = by
			gripRect = { x = tx, y = ty, w = ts, h = ts }
			drawFilledRectRound(tx, ty, ts, ts, 0.5, 0.3, 0.8, 1.0, 0.95)
		else
			gripRect = nil
		end

		if type(RenderText) == "table" then
			setTextAlignment(RenderText.ALIGN_LEFT)
			setTextVerticalAlignment(RenderText.VERTICAL_ALIGN_BASELINE)
		end

		local y = top - padY - headSize
		setTextColor(0.85, 0.75, 0.45, 0.9)
		setTextBold(true)
		renderText(bx + padX, y, headSize, "ZILDO'S FARM")
		setTextBold(false)
		y = y - lineGap

		for i = 1, n do
			local b = latestBarns[i]
			if b and b.name then
				setTextColor(0.95, 0.95, 0.95, 0.95)
				renderText(bx + padX, y, lineSize, b.name)
				if type(RenderText) == "table" then setTextAlignment(RenderText.ALIGN_RIGHT) end
				setTextColor(0.75, 0.85, 1.0, 0.95)
				renderText(bx + bw * 0.62, y, lineSize, fmtThousands(b.head) .. " hd")
				if b.days == nil then
					setTextColor(0.7, 0.7, 0.7, 0.9)
					renderText(bx + bw - padX, y, lineSize, "?")
				else
					if b.days <= FOOD_ALERT_DAYS then setTextColor(1.0, 0.45, 0.4, 1)
					elseif b.days <= 3 then setTextColor(1.0, 0.85, 0.4, 1)
					else setTextColor(0.6, 1.0, 0.6, 1) end
					renderText(bx + bw - padX, y, lineSize, string.format("%.1fd", b.days))
				end
				if type(RenderText) == "table" then setTextAlignment(RenderText.ALIGN_LEFT) end
				if b.outs and #b.outs > 0 then
					y = y - outGap
					local parts = {}
					for _, o in ipairs(b.outs) do
						local s = o.key
						if o.cap then
							s = s .. " " .. fmtThousands(o.lvl) .. string.format(" (%.0f%%)", o.lvl / o.cap * 100)
						end
						if o.rate then
							s = s .. " +" .. fmtThousands(o.rate) .. "/d"
						end
						parts[#parts + 1] = s
					end
					setTextColor(0.80, 0.80, 0.65, 0.9)
					renderText(bx + padX, y, outSize, table.concat(parts, "   "))
				end
				y = y - lineGap
			end
		end
		setTextColor(1, 1, 1, 1)
	end)
end

-- ---------------- movable panel control (addModEventListener) ----------------
-- Pattern copied from FS25_ProductionWatcher (Temmmych): the engine dispatches
-- mouseEvent/update/loadMap to addModEventListener objects; the mouse cursor is
-- toggled with g_inputBinding:setShowMouseCursor and the toggle key is a
-- registerActionEvent (bindable in Settings > Controls). Position persists via
-- the engine XML file API in userProfile/modSettings (no io sandbox involved).
local function settingsPath()
	return getUserProfileAppPath() .. "modSettings/ZildosAnimalPanel.xml"
end
-- legacy file from the pre-split telemetry mod (one-time migration)
local function legacySettingsPath()
	return getUserProfileAppPath() .. "modSettings/GrantsTelemetry.xml"
end

local function savePanelPos()
	pcall(function()
		local xmlFile = createXMLFile("gtsSettings", settingsPath(), "Settings")
		setXMLFloat(xmlFile, "Settings#posX", panelX)
		setXMLFloat(xmlFile, "Settings#posY", panelY)
		setXMLFloat(xmlFile, "Settings#fontScale", fontScale)
		saveXMLFile(xmlFile)
		delete(xmlFile)
	end)
end

local function loadPanelPos()
	pcall(function()
		local path = settingsPath()
		if not fileExists(path) and fileExists(legacySettingsPath()) then
			path = legacySettingsPath()
		end
		if fileExists(path) then
			local xmlFile = loadXMLFile("gtsSettings", path)
			panelX = getXMLFloat(xmlFile, "Settings#posX") or panelX
			panelY = getXMLFloat(xmlFile, "Settings#posY") or panelY
			fontScale = getXMLFloat(xmlFile, "Settings#fontScale") or fontScale
			delete(xmlFile)
		end
	end)
end

-- Mouse wheel while in move mode resizes ONLY the farm panel (0.6x-1.6x).
-- inputAxis is a global input dispatch; we consume the wheel axis while
-- moveMode is on and chain everything else through untouched.
local wheelHooked = false
local function tryWheelHook()
	if wheelHooked or type(inputAxis) ~= "function" then return end
	wheelHooked = true
	local origInputAxis = inputAxis
	inputAxis = function(axis, value)
		if moveMode and type(inputAxis01) == "number" and axis == inputAxis01 then
			fontScale = math.min(1.6, math.max(0.6, fontScale + (tonumber(value) or 0) * 0.08))
			savePanelPos()
			return
		end
		return origInputAxis(axis, value)
	end
end
tryWheelHook()

local function setMoveCursor(on)
	moveMode = on
	pcall(function()
		g_inputBinding:setShowMouseCursor(on)
		-- freeze cameras while the cursor is up, so dragging doesn't spin the view
		local vehicle = (g_localPlayer and g_localPlayer.getCurrentVehicle)
			and g_localPlayer:getCurrentVehicle() or nil
		if vehicle ~= nil and vehicle.spec_enterable ~= nil
				and vehicle.spec_enterable.cameras ~= nil then
			for _, camera in pairs(vehicle.spec_enterable.cameras) do
				camera.isRotatable = not on
			end
		end
		if on then
			if g_localPlayer and g_localPlayer.camera ~= nil then
				local p, y, r = g_localPlayer.camera:getRotation()
				camSave = { p, y, r }
			end
		else
			if camSave and g_localPlayer and g_localPlayer.camera ~= nil then
				g_localPlayer.camera:setRotation(camSave[1], camSave[2], camSave[3])
			end
			camSave = nil
		end
	end)
end

hudCtl = {
	toggleMove = function(self)
		setMoveCursor(not moveMode)
	end,
	loadMap = function(self)
		loadPanelPos()
	end,
	update = function(self, dt)
		if g_gui ~= nil and g_gui.currentGui ~= nil then return end
		tryWheelHook()
		-- PW pattern: leave move mode automatically when the player changes
		-- vehicle (or mounts/dismounts), so a stray cursor can't get stuck on.
		local cur = (g_localPlayer and g_localPlayer.getCurrentVehicle)
			and g_localPlayer:getCurrentVehicle() or nil
		if cur ~= lastVehicle then
			lastVehicle = cur
			if moveMode then setMoveCursor(false) end
		end
		local ok, id = pcall(function()
			local _, eventId = g_inputBinding:registerActionEvent(
				"GRANTSTELEM_MOVE_PANEL", self, hudCtl.toggleMove, false, true, false, true)
			return eventId
		end)
		if ok and id then
			pcall(g_inputBinding.setActionEventText, g_inputBinding, id, "Move Animal Panel")
			pcall(g_inputBinding.setActionEventTextPriority, g_inputBinding, id, GS_PRIO_VERY_LOW)
		end
	end,
	mouseEvent = function(self, posX, posY, isDown, isUp, button)
		if g_gui ~= nil and g_gui.currentGui ~= nil then return end
		-- resize grip: drag outward = bigger, inward = smaller
		if button == 1 and isDown and gripRect
				and posX > gripRect.x and posX < gripRect.x + gripRect.w
				and posY > gripRect.y and posY < gripRect.y + gripRect.h then
			resizing = true
			resizeStartX, resizeStartY = posX, posY
			resizeStartScale = fontScale
			return
		end
		if resizing then
			if isUp then
				resizing = false
				savePanelPos()
			else
				local d = ((posX - resizeStartX) - (posY - resizeStartY)) / 0.5
				fontScale = math.min(1.6, math.max(0.6, resizeStartScale * (1 + d)))
			end
			return
		end
		-- the '...' button is the entry point: it works even before the cursor is up
		if button == 1 and isDown and dotsRect
				and posX > dotsRect.x and posX < dotsRect.x + dotsRect.w
				and posY > dotsRect.y and posY < dotsRect.y + dotsRect.h then
			setMoveCursor(not moveMode)
			return
		end
		local cursorUp = moveMode
			or (g_inputBinding and g_inputBinding.getShowMouseCursor
				and g_inputBinding:getShowMouseCursor())
		if not cursorUp then return end
		if button == 1 then
			if isDown and panelRect then
				if posX > panelRect.x and posX < panelRect.x + panelRect.w
						and posY > panelRect.y and posY < panelRect.y + panelRect.h then
					dragging = true
					dragOffX = posX - panelX
					dragOffY = posY - panelY
				end
			elseif isUp then
				if dragging then
					dragging = false
					savePanelPos()
				end
			end
		end
		if dragging and not isUp then
			panelX = posX - dragOffX
			panelY = posY - dragOffY
		end
	end,
}
if type(addModEventListener) == "function" then
	addModEventListener(hudCtl)
end

local function installDrawHook()
	if drawHookInstalled then return end
	local wrapped = nil
	local ok, err = pcall(function()
		if type(FSBaseMission) == "table" and type(FSBaseMission.draw) == "function" then
			local orig = FSBaseMission.draw
			FSBaseMission.draw = function(self, ...)
				orig(self, ...)
				pcall(drawAlertBanner)
				pcall(drawFarmPanel)
			end
			wrapped = "FSBaseMission.draw"
		elseif type(Mission00) == "table" and type(Mission00.draw) == "function" then
			local orig = Mission00.draw
			Mission00.draw = function(self, ...)
				orig(self, ...)
				pcall(drawAlertBanner)
				pcall(drawFarmPanel)
			end
			wrapped = "Mission00.draw"
		end
	end)
	drawHookInstalled = true
	if ok and wrapped then
		L("HUD draw hook: " .. wrapped .. " wrapped (on-screen LOW alert; barn feed<="
			.. FOOD_ALERT_DAYS .. " days, silo<=" .. SILO_ALERT_LITERS .. " L)")
	else
		L("HUD: no draw wrap target (file still reports) err=" .. tostring(err))
	end
end

-- ---------------- periodic scan + install ----------------
local scanCtl = {
	update = function(self, dt)
		scanFrames = scanFrames + 1
		if scanFrames % SCAN_EVERY == 0 then
			local ok, err = pcall(scanFarms)
			if not ok then L("scan err: " .. tostring(err)) end
		end
	end,
}
if type(addModEventListener) == "function" then
	addModEventListener(scanCtl)
end

installDrawHook()
if type(Mission00) == "table" and type(Mission00.loadMission00Finished) == "function" then
	local origLoad = Mission00.loadMission00Finished
	Mission00.loadMission00Finished = function(self, ...)
		origLoad(self, ...)
		installDrawHook()
	end
end

L("v1.0.1 loaded (standalone animal panel: barns, feed days, outputs, rates)")
