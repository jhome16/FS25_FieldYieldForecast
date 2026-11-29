--
-- Field Yield Forecast (FS25)
--
-- HUD panel that lists every field owned by the local player's farm.
-- One field can be selected, and the projected yield is shown for the
-- selected crop (or for the crop currently planted on the field).
--
-- Projection = field area (sqm) * crop litres per sqm * yield multiplier,
-- where the multiplier comes from the field's fertilizer / lime / plow /
-- weed / roller / mulch state, using the game's own yield function.
--

FieldYieldForecast = {}
local FYF = FieldYieldForecast

-- ---------------------------------------------------------------------------
-- Settings you can tweak
-- ---------------------------------------------------------------------------
FYF.POS_X = 0.985               -- right edge of the panel (0 = left, 1 = right of screen)
FYF.POS_Y = 0.78                -- top edge of the panel (0 = bottom, 1 = top of screen)
FYF.PANEL_SCALE = 1             -- panel size; changed with the resize handle or the mouse wheel on the title
FYF.MIN_PANEL_SCALE = 0.6
FYF.MAX_PANEL_SCALE = 2.0
FYF.DEFAULT_POS_X = FYF.POS_X
FYF.DEFAULT_POS_Y = FYF.POS_Y
FYF.SETTINGS_FILE = "FS25_FieldYieldForecast.xml"   -- saved in Documents/My Games/FarmingSimulator2025/modSettings
FYF.WIDTH = 0.25                -- panel width as a fraction of screen width
FYF.TEXT_SIZE = 0.014           -- base text size
FYF.MAX_ROWS = 8                -- how many fields are visible at once (list scrolls)
FYF.REFRESH_INTERVAL_MS = 2000  -- how often field data is re-read
FYF.MEASURE_INTERVAL_MS = 60000 -- how often each field's real size is re-measured
FYF.MEASURE_MARGIN = 150        -- metres searched around the map's field outline for expanded ground
FYF.MAX_SAMPLES = 60            -- sample points per field for bonus / crop rotation averages
FYF.DETAIL_INTERVAL_MS = 4000   -- how often the selected field's averages are recalculated

-- ---------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------
FYF.isVisible = true
FYF.fields = {}                 -- owned fields: { field, farmlandId, areaHa, state }
FYF.crops = {}                  -- selectable crops: { index, title, desc }
FYF.selectedFarmlandId = nil
FYF.selectedCropIndex = 0       -- 0 = "planted crop", otherwise index into FYF.crops
FYF.refreshTimer = 0
FYF.measureCache = {}           -- farmlandId -> { measuredHa, points, time }
FYF.detailCache = {}            -- "farmlandId_fruit" -> averaged multipliers
FYF.measureTimer = 0
FYF.cursorActive = false        -- true while the mouse cursor is shown for clicking in the panel
FYF.hitRows = {}                -- clickable field rows, rebuilt every frame
FYF.hitCrop = nil               -- clickable crop line
FYF.hitPanel = nil              -- whole panel
FYF.lockedCameras = {}

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- Translated text from translations/translation_xx.xml, with the English text as fallback
local function txt(key, fallback, ...)
    local text = fallback
    if g_i18n ~= nil and g_i18n.hasText ~= nil and g_i18n:hasText(key) then
        text = g_i18n:getText(key)
    end
    if select("#", ...) > 0 then
        local ok, formatted = pcall(string.format, text, ...)
        if ok then
            return formatted
        end
        return string.format(fallback, ...)
    end
    return text
end

-- text size that keeps a text within maxWidth (longer languages are drawn slightly smaller)
local function fitSize(text, size, maxWidth)
    if getTextWidth ~= nil and maxWidth > 0 then
        local width = getTextWidth(size, text)
        if width > maxWidth then
            return size * maxWidth / width
        end
    end
    return size
end

local function getUnknownFruitIndex()
    if FruitType ~= nil and FruitType.UNKNOWN ~= nil then
        return FruitType.UNKNOWN
    end
    return 0
end

local function getLocalFarmId()
    if g_localPlayer ~= nil and g_localPlayer.farmId ~= nil then
        return g_localPlayer.farmId
    end
    if g_currentMission ~= nil and type(g_currentMission.getFarmId) == "function" then
        return g_currentMission:getFarmId()
    end
    return nil
end

local function getFillTypeForFruit(fruitIndex)
    if g_fruitTypeManager == nil or fruitIndex == nil then
        return nil
    end
    if type(g_fruitTypeManager.getFillTypeByFruitTypeIndex) == "function" then
        local ok, fillType = pcall(g_fruitTypeManager.getFillTypeByFruitTypeIndex, g_fruitTypeManager, fruitIndex)
        if ok then
            return fillType
        end
    end
    return nil
end

local function getFruitTitle(fruit)
    if fruit == nil then
        return "-"
    end
    local fillType = getFillTypeForFruit(fruit.index)
    if fillType ~= nil and fillType.title ~= nil then
        return fillType.title
    end
    return tostring(fruit.name or "?")
end

local function formatNumber(value, decimals)
    decimals = decimals or 0
    if g_i18n ~= nil and type(g_i18n.formatNumber) == "function" then
        local ok, text = pcall(g_i18n.formatNumber, g_i18n, value, decimals)
        if ok and text ~= nil then
            return text
        end
    end
    return string.format("%." .. decimals .. "f", value)
end

local function formatVolume(liters)
    if g_i18n ~= nil and type(g_i18n.formatVolume) == "function" then
        local ok, text = pcall(g_i18n.formatVolume, g_i18n, liters, 0)
        if ok and text ~= nil then
            return text
        end
    end
    return formatNumber(liters, 0) .. " l"
end

-- Returns the area converted to the unit chosen in the game settings (ha or ac) and the unit text
local function convertArea(areaHa)
    local area, unit = areaHa, "ha"
    if g_i18n ~= nil then
        if type(g_i18n.getArea) == "function" then
            local ok, converted = pcall(g_i18n.getArea, g_i18n, areaHa)
            if ok and type(converted) == "number" then
                area = converted
            end
        end
        if type(g_i18n.getAreaUnit) == "function" then
            local ok, unitText = pcall(g_i18n.getAreaUnit, g_i18n, false)
            if ok and unitText ~= nil then
                unit = unitText
            end
        end
    end
    return area, unit
end

local function getMaxGroundValue(mapTypeName, default)
    local mission = g_currentMission
    if mission ~= nil and mission.fieldGroundSystem ~= nil and FieldDensityMap ~= nil
        and FieldDensityMap[mapTypeName] ~= nil and type(mission.fieldGroundSystem.getMaxValue) == "function" then
        local ok, value = pcall(mission.fieldGroundSystem.getMaxValue, mission.fieldGroundSystem, FieldDensityMap[mapTypeName])
        if ok and type(value) == "number" and value > 0 then
            return value
        end
    end
    return default
end

-- ---------------------------------------------------------------------------
-- Yield multiplier
-- Returns: multiplier, maxMultiplier (may be nil), isStateKnown
-- ---------------------------------------------------------------------------
local function getMissionMultiplier(fruitIndex, spray, plow, lime, weed, stubble, roller)
    local mission = g_currentMission
    if mission ~= nil and type(mission.getHarvestScaleMultiplier) == "function" then
        local ok, mult = pcall(mission.getHarvestScaleMultiplier, mission, fruitIndex, spray, plow, lime, weed, stubble, roller, 0)
        if ok and type(mult) == "number" then
            return mult
        end
    end
    -- last resort approximation if the game function is not available
    return 1 + 0.5 * spray + 0.15 * plow + 0.15 * lime + 0.15 * weed + 0.025 * stubble + 0.025 * roller
end

local getStateFactors

local function getYieldMultiplier(state, fruitIndex)
    local maxMult = getMissionMultiplier(fruitIndex, 1, 1, 1, 1, 1, 1)

    if state == nil or state.isValid == false then
        return 1, maxMult, false
    end

    -- Preferred: let the game's own FieldState compute it (temporarily swapping in the chosen crop)
    if type(state.getHarvestScaleMultiplier) == "function" then
        local oldFruit = state.fruitTypeIndex
        state.fruitTypeIndex = fruitIndex
        local ok, mult = pcall(state.getHarvestScaleMultiplier, state)
        state.fruitTypeIndex = oldFruit
        if ok and type(mult) == "number" and mult > 0 then
            return mult, maxMult, true
        end
    end

    -- Fallback: derive the factors from the raw field state values
    local spray, plow, lime, weed, stubble, roller = getStateFactors(state)
    return getMissionMultiplier(fruitIndex, spray, plow, lime, weed, stubble, roller), maxMult, true
end

-- base game factors (0..1) from a field state: spray, plow, lime, weed, stubble, roller
getStateFactors = function(state)
    local missionInfo = g_currentMission ~= nil and g_currentMission.missionInfo or nil

    local spray = clamp((state.sprayLevel or 0) / getMaxGroundValue("SPRAY_LEVEL", 2), 0, 1)

    local plow = 1
    if missionInfo == nil or missionInfo.plowingRequiredEnabled ~= false then
        plow = clamp((state.plowLevel or 0) / getMaxGroundValue("PLOW_LEVEL", 1), 0, 1)
    end

    local lime = 1
    if missionInfo == nil or missionInfo.limeRequired ~= false then
        lime = clamp((state.limeLevel or 0) / getMaxGroundValue("LIME_LEVEL", 3), 0, 1)
    end

    local weed = 1
    if (missionInfo == nil or missionInfo.weedsEnabled ~= false) and (state.weedState or 0) > 0 then
        weed = 0
    end

    local stubble = clamp((state.stubbleShredLevel or 0) / getMaxGroundValue("STUBBLE_SHRED", 1), 0, 1)
    -- the ground value means "needs rolling", so 0 = rolled = full bonus
    local roller = 1 - clamp((state.rollerLevel or 0) / getMaxGroundValue("ROLLER_LEVEL", 1), 0, 1)

    return spray, plow, lime, weed, stubble, roller
end

-- ---------------------------------------------------------------------------
-- Data gathering
-- ---------------------------------------------------------------------------
function FYF:buildCropList()
    self.crops = {}
    if g_fruitTypeManager == nil or type(g_fruitTypeManager.getFruitTypes) ~= "function" then
        return
    end

    for _, fruit in pairs(g_fruitTypeManager:getFruitTypes()) do
        if fruit.index ~= nil and (fruit.literPerSqm or 0) > 0 and fruit.name ~= "MEADOW" then
            table.insert(self.crops, {index = fruit.index, title = getFruitTitle(fruit), desc = fruit})
        end
    end

    table.sort(self.crops, function(a, b)
        return a.title < b.title
    end)

    if self.selectedCropIndex > #self.crops then
        self.selectedCropIndex = 0
    end
end

function FYF:readFieldState(field)
    if FieldState == nil or type(FieldState.new) ~= "function" then
        return nil
    end

    local x, z = field.posX, field.posZ
    if type(field.getCenterOfFieldWorldPosition) == "function" then
        local ok, cx, cz = pcall(field.getCenterOfFieldWorldPosition, field)
        if ok and type(cx) == "number" and type(cz) == "number" then
            x, z = cx, cz
        end
    end
    if type(x) ~= "number" or type(z) ~= "number" then
        return nil
    end

    local state = FieldState.new()
    if type(state.update) ~= "function" then
        return nil
    end
    if not pcall(state.update, state, x, z) then
        return nil
    end
    return state
end

function FYF:refreshFields()
    local list = {}
    local farmId = getLocalFarmId()

    if farmId ~= nil and farmId ~= 0
        and g_fieldManager ~= nil and g_fieldManager.fields ~= nil
        and g_farmlandManager ~= nil and type(g_farmlandManager.getFarmlandOwner) == "function" then

        local byFarmland = {}
        for _, field in pairs(g_fieldManager.fields) do
            local farmland = field.farmland
            if farmland ~= nil and farmland.id ~= nil and g_farmlandManager:getFarmlandOwner(farmland.id) == farmId then
                local entry = byFarmland[farmland.id]
                if entry == nil then
                    entry = {
                        field = field,
                        fields = {field},
                        farmlandId = farmland.id,
                        areaHa = field.areaHa or 0,
                        state = self:readFieldState(field)
                    }
                    byFarmland[farmland.id] = entry
                    table.insert(list, entry)
                else
                    -- several map fields on one farmland: show them as one entry
                    table.insert(entry.fields, field)
                    entry.areaHa = entry.areaHa + (field.areaHa or 0)
                end
            end
        end
    end

    for _, entry in ipairs(list) do
        local ok, planted = pcall(self.findPlantedState, self, entry)
        if ok and planted ~= nil then
            entry.state = planted
        end
    end

    table.sort(list, function(a, b)
        return a.farmlandId < b.farmlandId
    end)
    self.fields = list

    if #self.crops == 0 then
        self:buildCropList()
    end

    -- keep the selection if that field is still owned, otherwise select the first one
    if self:getSelectedListIndex() == nil then
        self.selectedFarmlandId = list[1] ~= nil and list[1].farmlandId or nil
    end
end

function FYF:getSelectedListIndex()
    for i, entry in ipairs(self.fields) do
        if entry.farmlandId == self.selectedFarmlandId then
            return i
        end
    end
    return nil
end

local function getPlantedFruit(state)
    if state == nil or g_fruitTypeManager == nil then
        return nil
    end
    local index = state.fruitTypeIndex
    if index == nil or index == getUnknownFruitIndex() then
        return nil
    end
    return g_fruitTypeManager:getFruitTypeByIndex(index)
end

-- The map's field centre can land between crop rows (Row Crop System) or on a bare
-- patch. If nothing is found there, look at sample points across the field and
-- use the crop found most often. Checked at most every 10 seconds per field.
function FYF:findPlantedState(entry)
    local state = entry.state
    if getPlantedFruit(state) ~= nil then
        return state
    end
    local cache = self.measureCache[entry.farmlandId]
    if cache == nil or cache.points == nil or #cache.points == 0 or FieldState == nil then
        return state
    end
    local now = g_time or 0
    if cache.plantedCheckTime ~= nil and now - cache.plantedCheckTime < 10000 then
        return cache.plantedState or state
    end
    cache.plantedCheckTime = now
    cache.plantedState = nil

    local counts, states, bestIndex, bestCount = {}, {}, nil, 0
    local stride = math.max(1, math.floor(#cache.points / 15))
    for i = 1, #cache.points, stride do
        local point = cache.points[i]
        local sample = FieldState.new()
        if pcall(sample.update, sample, point.x, point.z) then
            local fruit = getPlantedFruit(sample)
            if fruit ~= nil then
                counts[fruit.index] = (counts[fruit.index] or 0) + 1
                states[fruit.index] = states[fruit.index] or sample
                if counts[fruit.index] > bestCount then
                    bestIndex, bestCount = fruit.index, counts[fruit.index]
                end
            end
        end
    end
    if bestIndex ~= nil then
        cache.plantedState = states[bestIndex]
        return cache.plantedState
    end
    return state
end

-- Returns a table describing the projection for one field entry, or nil if there is no crop to project
function FYF:getProjection(entry)
    local fruit
    local isPlantedMode = self.selectedCropIndex == 0

    if isPlantedMode then
        fruit = getPlantedFruit(entry.state)
    else
        local crop = self.crops[self.selectedCropIndex]
        fruit = crop ~= nil and crop.desc or nil
    end

    if fruit == nil or (fruit.literPerSqm or 0) <= 0 then
        return nil
    end

    local mult, maxMult, stateKnown = getYieldMultiplier(entry.state, fruit.index)
    local detail = self:getFieldDetail(entry, fruit)
    if detail ~= nil and detail.baseMultiplier ~= nil then
        mult = detail.baseMultiplier
        stateKnown = true
    end
    -- with Precision Farming its expected yield replaces the base game bonus
    local usesPF = false
    local pfExpected = nil
    if detail ~= nil and detail.pfHarvest ~= nil then
        mult = detail.pfHarvest
        pfExpected = detail.pfMultiplier
        maxMult = detail.pfPotential
        stateKnown = true
        usesPF = true
    end

    local rotation = detail ~= nil and detail.rotationMultiplier or nil
    local rotationCapped = false
    if rotation ~= nil and rotation > 1 and not self.cropRotationAfterRowCrops and self:isRowCrop(fruit.index) then
        rotationCapped = rotation
        rotation = 1
    end
    local areaHa = self:getEffectiveAreaHa(entry)
    local calibration = self.calibration ~= nil and self.calibration[fruit.name] or nil
    local liters = areaHa * 10000 * fruit.literPerSqm * mult * (rotation or 1) * (calibration ~= nil and calibration.factor or 1)
    local harvesting = self.harvestLog ~= nil and self.harvestLog[entry.farmlandId] ~= nil
        and self.harvestLog[entry.farmlandId].fruitIndex == fruit.index
    if isPlantedMode and not harvesting then
        self.lastForecast = self.lastForecast or {}
        self.lastForecast[entry.farmlandId] = {fruitName = fruit.name, liters = liters}
    end

    local tons = nil
    local fillType = getFillTypeForFruit(fruit.index)
    if fillType ~= nil and type(fillType.massPerLiter) == "number" and fillType.massPerLiter > 0 then
        tons = liters * fillType.massPerLiter
    end

    return {
        title = getFruitTitle(fruit),
        liters = liters,
        tons = tons,
        multiplier = mult,
        maxMultiplier = maxMult,
        stateKnown = stateKnown,
        rotationMultiplier = rotation,
        rotationCapped = rotationCapped,
        usesPF = usesPF,
        pfExpected = pfExpected,
        calibration = calibration ~= nil and calibration.factor or nil,
        numSamples = detail ~= nil and detail.numSamples or 0,
        areaHa = areaHa
    }
end

local function getGrowthText(state)
    local fruit = getPlantedFruit(state)
    if fruit == nil then
        return txt("fyf_nothingPlanted", "Nothing planted")
    end

    local title = getFruitTitle(fruit)
    local growth = state.growthState or 0
    local minHarvest = fruit.minHarvestingGrowthState or 0
    local maxHarvest = fruit.maxHarvestingGrowthState or 0
    local numGrowth = fruit.numGrowthStates or 0

    if minHarvest > 0 and growth >= minHarvest and growth <= maxHarvest then
        return txt("fyf_readyToHarvest", "%s - ready to harvest", title)
    elseif growth > 0 and numGrowth > 0 and growth <= numGrowth then
        return txt("fyf_growth", "%s - growth %d/%d", title, growth, numGrowth)
    end
    return title
end


-- small table helpers (used by the Precision Farming code and console commands)
local unpackFn = table.unpack or unpack

local function packValues(...)
    return {n = select("#", ...), ...}
end

-- next table in a class chain; the game's Class() may hide the real metatable behind __metatable
local function getParentTable(t)
    local ok, mt = pcall(getmetatable, t)
    if not ok or type(mt) ~= "table" then
        return nil
    end
    local index = rawget(mt, "__index")
    if type(index) == "table" and index ~= t then
        return index
    end
    if mt ~= t then
        return mt
    end
    return nil
end

local function collectFunctions(object)
    local found, seen, depth = {}, {}, 0
    local current = object
    while type(current) == "table" and depth < 8 and not seen[current] do
        seen[current] = true
        for key, value in pairs(current) do
            if type(value) == "function" and type(key) == "string" and found[key] == nil then
                found[key] = value
            end
        end
        current = getParentTable(current)
        depth = depth + 1
    end
    local names = {}
    for name in pairs(found) do
        table.insert(names, name)
    end
    table.sort(names)
    return names, found
end

-- ---------------------------------------------------------------------------
-- Other mods (Crop Rotation, Precision Farming)
-- Mods run in their own Lua environments; the game keeps each one in the
-- global table under the mod's name.
-- ---------------------------------------------------------------------------
local function getGlobalEnv()
    local env = _G
    local mt = getmetatable(_G)
    if mt ~= nil and type(mt.__index) == "table" then
        env = mt.__index
    end
    return env
end

local function getActiveModNames()
    local names = {}
    local ok = pcall(function()
        for _, modInfo in ipairs(g_mpLoadingScreen.missionDynamicInfo.mods) do
            if modInfo.modName ~= nil then
                table.insert(names, modInfo.modName)
            end
        end
    end)
    if not ok or #names == 0 then
        if g_modIsLoaded ~= nil then
            for name, isLoaded in pairs(g_modIsLoaded) do
                if isLoaded then
                    table.insert(names, name)
                end
            end
        end
    end
    return names
end

-- returns value, modEnvironment, modName for the first active mod that defines globalName
local function findModGlobal(globalName, isMatch)
    local globalEnv = getGlobalEnv()
    for _, modName in ipairs(getActiveModNames()) do
        local env = globalEnv[modName]
        if type(env) == "table" then
            if type(env._G) == "table" then
                env = env._G
            end
            local value = rawget(env, globalName)
            if value ~= nil and (isMatch == nil or isMatch(value)) then
                return value, env, modName
            end
        end
    end
    local value = rawget(globalEnv, globalName)
    if value ~= nil and (isMatch == nil or isMatch(value)) then
        return value, globalEnv, nil
    end
    return nil
end

function FYF:findOtherMods()
    if self.otherModsSearched then
        return
    end
    self.otherModsSearched = true

    local cropRotation, crEnv, crName = findModGlobal("g_cropRotation", function(value)
        return type(value) == "table" and value.yieldCalculator ~= nil and value.historyStateManager ~= nil
    end)
    self.cropRotation = cropRotation
    self.cropRotationEnv = crEnv
    if cropRotation ~= nil then
        Logging.info("FieldYieldForecast: Crop Rotation found (%s)", tostring(crName))
    end

    -- Row Crop System: it caps each harvested strip at the area cut. Crop Rotation 1.0.1.3 and later
    -- applies its multiplier after that cap; older versions lose their bonuses on row crops.
    local rowCrops, _, rcsName = findModGlobal("g_thRowCropSystem", function(value)
        return type(value) == "table" and type(value.getRowCropFruitType) == "function"
    end)
    self.rowCropSystem = rowCrops
    self.cropRotationAfterRowCrops = false
    if crEnv ~= nil then
        local extension = rawget(crEnv, "FSDensityMapUtilExtension")
        self.cropRotationAfterRowCrops = type(extension) == "table" and extension.rowCropCompatible == true
    end
    if rowCrops ~= nil then
        Logging.info("FieldYieldForecast: Row Crop System found (%s)%s", tostring(rcsName),
            (cropRotation ~= nil and not self.cropRotationAfterRowCrops) and "; crop rotation bonuses on row crops are not applied at harvest" or "")
    end

    local pf, pfEnv, pfName = findModGlobal("g_precisionFarming", function(value)
        return type(value) == "table"
    end)
    self.precisionFarming = pf
    self.precisionFarmingEnv = pfEnv
    if pf ~= nil then
        pcall(self.installPFCheck, self)
    end
    pcall(self.installHarvestTracker, self)
    if pf ~= nil then
        Logging.info("FieldYieldForecast: Precision Farming found (%s)", tostring(pfName))
    end
end

function FYF:isRowCrop(fruitIndex)
    local rcs = self.rowCropSystem
    if rcs == nil then
        return false
    end
    local ok, data = pcall(rcs.getRowCropFruitType, rcs, fruitIndex)
    return ok and data ~= nil
end

-- Crop rotation multiplier (1.0 = no effect) at one position, using the Crop Rotation mod's own calculator
function FYF:getCropRotationMultiplierAt(x, z, cropIndex, plantedIndex)
    local cr = self.cropRotation
    if cr == nil then
        return nil
    end

    local ext = self.cropRotationEnv ~= nil and rawget(self.cropRotationEnv, "PlayerHUDUpdaterExtension") or nil
    if ext ~= nil and type(ext.sampleState) == "function" and type(ext.getSampleFilter) == "function" then
        local ok, mult = pcall(function()
            local sampleFilter = ext.getSampleFilter(plantedIndex or 0)
            local history = {}
            for _, historyState in ipairs(cr.historyStateManager.historyStates) do
                table.insert(history, ext.sampleState(historyState.map, x, z, sampleFilter, cr:getPossibleCropStates()))
            end
            local catchCrop = ext.sampleState(cr.catchCropManager.catchCropMap, x, z, sampleFilter, cr:getPossibleCatchCropStates())
            return cr.yieldCalculator:getYieldMultiplier(history, cropIndex, catchCrop)
        end)
        if ok and type(mult) == "number" then
            return mult
        end
    end

    local ok, mult = pcall(cr.yieldCalculator.potentialYieldAtPosition, cr.yieldCalculator, x, z, cropIndex)
    if ok and type(mult) == "number" then
        return mult
    end
    return nil
end


-- ---------------------------------------------------------------------------
-- Precision Farming: ask PF's own field info code for its "Expected Yield" at a
-- position. PF reads the player's position internally, so while we call it the
-- position lookups on its soil / pH / nitrogen / seed rate maps are pointed at
-- our sample point, and the lines it writes go into a dummy info box.
-- ---------------------------------------------------------------------------
local function getPFText(env, key, fallback)
    local candidates = {}
    if type(env) == "table" and type(rawget(env, "g_i18n")) == "table" then
        table.insert(candidates, function() return env.g_i18n:getText(key) end)
    end
    if g_i18n ~= nil then
        table.insert(candidates, function() return g_i18n:getText(key, "FS25_precisionFarming") end)
        table.insert(candidates, function() return g_i18n:getText(key) end)
    end
    for _, get in ipairs(candidates) do
        local ok, text = pcall(get)
        if ok and type(text) == "string" and text ~= "" and not string.find(text, "Missing", 1, true) and text ~= key then
            return text
        end
    end
    return fallback
end

local function parsePercent(value)
    if type(value) ~= "string" then
        return nil
    end
    local number = string.match(value, "([%d%.,]+)%s*%%")
    if number == nil then
        return nil
    end
    number = tonumber((string.gsub(number, ",", ".")))
    if number == nil then
        return nil
    end
    return number / 100
end

-- Reads the nitrogen targets, soil yield potentials and pH optimums from
-- Precision Farming's config file (PrecisionFarming.xml)
function FYF:getPFConfig()
    if self.pfConfig ~= nil then
        return self.pfConfig ~= false and self.pfConfig or nil
    end
    self.pfConfig = false

    local pf = self.precisionFarming
    local filename = pf ~= nil and pf.configFileName or nil
    if filename == nil or XMLFile == nil then
        Logging.warning("FieldYieldForecast: Precision Farming config file not found")
        return nil
    end

    local ok, config = pcall(function()
        local xmlFile = XMLFile.load("fyfPrecisionFarmingConfig", filename)
        if xmlFile == nil then
            return nil
        end
        local cfg = {requirements = {}, optimalPH = {}, pHPerState = 0.125, nitrogenPerState = 5}
        cfg.nitrogenPerState = xmlFile:getFloat("precisionFarming.nitrogenMap.nitrogenValues#amountPerState") or 5

        local i = 0
        while true do
            local key = string.format("precisionFarming.nitrogenMap.fruitRequirements.fruitRequirement(%d)", i)
            if not xmlFile:hasProperty(key) then
                break
            end
            local name = xmlFile:getString(key .. "#fruitTypeName")
            if name ~= nil then
                local soils = {ignoreOverfertilization = xmlFile:getBool(key .. "#ignoreOverfertilization") == true}
                local j = 0
                while true do
                    local soilKey = string.format("%s.soil(%d)", key, j)
                    if not xmlFile:hasProperty(soilKey) then
                        break
                    end
                    local soilIndex = xmlFile:getInt(soilKey .. "#soilTypeIndex")
                    if soilIndex ~= nil then
                        soils[soilIndex] = {
                            target = xmlFile:getFloat(soilKey .. "#targetLevel"),
                            potential = xmlFile:getFloat(soilKey .. "#yieldPotential") or 1
                        }
                    end
                    j = j + 1
                end
                cfg.requirements[string.upper(name)] = soils
            end
            i = i + 1
        end

        cfg.pHPerState = xmlFile:getFloat("precisionFarming.pHMap.pHValues#pHValuePerState") or 0.125
        i = 0
        while true do
            local key = string.format("precisionFarming.pHMap.valueTransformations.valueTransformation(%d).optimalValue", i)
            if not xmlFile:hasProperty(key) then
                break
            end
            cfg.optimalPH[i + 1] = xmlFile:getFloat(key .. "#value")
            i = i + 1
        end

        xmlFile:delete()
        return cfg
    end)

    if ok and config ~= nil then
        self.pfConfig = config
        return config
    end
    Logging.warning("FieldYieldForecast: could not read Precision Farming config %s", tostring(filename))
    return nil
end

local function callNumber(object, functionName, ...)
    if type(object) ~= "table" or type(object[functionName]) ~= "function" then
        return nil
    end
    local ok, value = pcall(object[functionName], object, ...)
    if ok and type(value) == "number" then
        return value
    end
    return nil
end

-- Precision Farming's yield at a position, following PF's own scripts:
--   sum = nitrogen*0.5 + pH*0.2 + plow*0.1 + noWeeds*0.15 + mulched*0.025 + rolled*0.025   (max 1.0)
--   shown "Expected Yield" = ceil(50 + sum*50) % of the soil potential (x seed rate factor)
--   harvested litres       = crop litres/sqm * 1.05 * (1 + sum) * soil potential * seed rate factor
--   (HarvestExtension:getLastMultipliers returns (1 + sum) * potential; the 1.05 is applied after it,
--    as in FS22 - confirmed on a uniform 123 % field: 1.005 of this formula)
-- Returns expected (as shown by PF), potential and a table with the parts, or nil.
function FYF:getPFExpectedAt(x, z, state, fruitIndex)
    local pf = self.precisionFarming
    local cfg = self:getPFConfig()
    if pf == nil or cfg == nil or state == nil then
        return nil
    end
    local fruit = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitIndex) or nil
    if fruit == nil then
        return nil
    end

    self.inPFCalc = true
    local soil = callNumber(pf.soilMap, "getTypeIndexAtWorldPos", x, z)
    if soil == nil or soil <= 0 then
        self.inPFCalc = false
        return nil
    end

    local parts = {soil = soil, nitrogen = 0, pH = 0, seed = 1}
    local requirement = cfg.requirements[string.upper(fruit.name or "")]
    local soilRequirement = requirement ~= nil and requirement[soil] or nil
    parts.potential = soilRequirement ~= nil and soilRequirement.potential or 1

    -- nitrogen: difference in PF's internal steps (5 kg/ha each) from the crop's target for this soil
    if soilRequirement ~= nil and soilRequirement.target ~= nil and cfg.nitrogenPerState > 0 then
        local level = callNumber(pf.nitrogenMap, "getLevelAtWorldPos", x, z)
        local amount = level ~= nil and callNumber(pf.nitrogenMap, "getNitrogenValueFromInternalValue", level) or nil
        if amount ~= nil then
            parts.nitrogenAmount, parts.nitrogenTarget = amount, soilRequirement.target
            local difference = math.floor((amount - soilRequirement.target) / cfg.nitrogenPerState + 0.5)
            parts.nitrogen = callNumber(pf.nitrogenMap, "getYieldFactorByLevelDifference", difference, requirement.ignoreOverfertilization) or 0
        end
    else
        -- crops without a nitrogen requirement are not limited by nitrogen
        parts.nitrogen = 1
    end

    -- pH: difference in pH steps (0.125 each) from the optimum for this soil
    local phLevel = callNumber(pf.pHMap, "getLevelAtWorldPos", x, z)
    local phValue = phLevel ~= nil and callNumber(pf.pHMap, "getPhValueFromInternalValue", phLevel) or nil
    local optimal = callNumber(pf.pHMap, "getOptimalPHValueForSoilTypeIndex", soil)
    if optimal ~= nil and optimal > 9 then
        optimal = callNumber(pf.pHMap, "getPhValueFromInternalValue", optimal)
    end
    optimal = optimal or cfg.optimalPH[soil]
    if phValue ~= nil and optimal ~= nil and cfg.pHPerState > 0 then
        parts.pHValue, parts.pHOptimal = phValue, optimal
        local difference = math.floor((phValue - optimal) / cfg.pHPerState + 0.5)
        parts.pH = callNumber(pf.pHMap, "getYieldFactorByLevelDifference", difference) or 0
    end

    -- seed rate
    local rate = callNumber(pf.seedRateMap, "getSeedRateAtWorldPosition", x, z)
    if rate ~= nil then
        parts.seedRate = rate
        parts.seed = callNumber(pf.seedRateMap, "getSeedRateYieldFactor", rate, fruitIndex, soil) or 1
    end
    self.inPFCalc = false

    -- base game parts PF keeps: plowing, weeds, mulching, rolling
    local _, plow, _, weed, stubble, roller = getStateFactors(state)
    parts.plow, parts.weed, parts.stubble, parts.roller = plow, weed, stubble, roller

    local sum = parts.nitrogen * 0.5 + parts.pH * 0.2 + plow * 0.1 + weed * 0.15 + stubble * 0.025 + roller * 0.025
    parts.sum = sum
    parts.harvest = 1.05 * (1 + sum) * parts.potential * parts.seed

    local expected = math.ceil(50 + sum * 50 - 0.0001) / 100 * parts.potential * parts.seed
    return expected, parts.potential, parts
end

-- Self-check: when the player stands on a field, compare PF's own "Expected Yield"
-- line with this mod's calculation at the same spot and write it to log.txt
function FYF:installPFCheck()
    if self.pfCheckInstalled then
        return
    end
    local pf = self.precisionFarming
    local env = self.precisionFarmingEnv
    local boxClass = env ~= nil and rawget(env, "InfoDisplayBoxPrecisionFarming") or nil
    if type(boxClass) ~= "table" then
        boxClass = rawget(getGlobalEnv(), "InfoDisplayBoxPrecisionFarming")
    end
    local soilClass = env ~= nil and rawget(env, "SoilMap") or nil
    if pf == nil or type(boxClass) ~= "table" or type(boxClass.addLine) ~= "function" then
        Logging.warning("FieldYieldForecast: Precision Farming self-check not available")
        return
    end
    self.pfCheckInstalled = true
    self.pfCheckCount = 0
    self.pfCheckTime = -math.huge

    local expectedTitle = getPFText(env, "fieldInfo_expectedYield", "Expected Yield")
    local potentialTitle = getPFText(env, "fieldInfo_yieldPotential", "Yield Potential")

    -- remember where PF last looked up the soil for its own field info
    if type(soilClass) == "table" and type(soilClass.getTypeIndexAtWorldPos) == "function" then
        local soilLookup = soilClass.getTypeIndexAtWorldPos
        soilClass.getTypeIndexAtWorldPos = function(map, px, pz, ...)
            if not FYF.inPFCalc and map == pf.soilMap and type(px) == "number" and type(pz) == "number" then
                FYF.pfLastX, FYF.pfLastZ = px, pz
            end
            return soilLookup(map, px, pz, ...)
        end
    end

    -- PF's info box: catch the "Expected Yield" line ("123 % | 18.2 to/ha") as it is added
    local addLine = boxClass.addLine
    boxClass.addLine = function(box, title, value, ...)
        local results = packValues(addLine(box, title, value, ...))
        if type(value) == "string" and title ~= potentialTitle and (title == expectedTitle
            or (string.find(value, "%", 1, true) and string.find(value, "|", 1, true))) then
            local ok, err = pcall(FYF.onPFExpectedLine, FYF, value)
            if not ok and not FYF.pfCheckErrorLogged then
                FYF.pfCheckErrorLogged = true
                print("FYF_PF_CHECK error: " .. tostring(err))
            end
        end
        return unpackFn(results, 1, results.n)
    end

    print(string.format("FYF_PF_CHECK installed (looking for \"%s\")", tostring(expectedTitle)))
end

local function getPlayerPosition()
    local player = g_localPlayer
    if player ~= nil and type(player.getPosition) == "function" then
        local ok, x, _, z = pcall(player.getPosition, player)
        if ok and type(x) == "number" and type(z) == "number" then
            return x, z
        end
    end
    return nil
end

local function logOnce(self, key, text)
    self.pfLogged = self.pfLogged or {}
    if not self.pfLogged[key] then
        self.pfLogged[key] = true
        print("FYF_PF_CHECK " .. text)
    end
end

-- Each time PF shows an expected yield line, compare it with this mod's calculation
function FYF:onPFExpectedLine(text)
    local now = g_time or 0
    if now - self.pfCheckTime < 3000 then
        return
    end
    self.pfCheckTime = now

    local pfPercent = parsePercent(text)
    local pfTons = tonumber((string.gsub(string.match(text, "|%s*([%d%.,]+)") or "", ",", ".")))
    if pfPercent == nil or pfPercent <= 0 then
        logOnce(self, "parse", "could not read the numbers in \"" .. text .. "\"")
        return
    end

    local x, z = self.pfLastX, self.pfLastZ
    if x == nil then
        x, z = getPlayerPosition()
    end
    if x == nil then
        logOnce(self, "position", "no position available")
        return
    end

    local state = FieldState ~= nil and FieldState.new() or nil
    if state == nil or not pcall(state.update, state, x, z) then
        logOnce(self, "state", "could not read the field at the player position")
        return
    end
    local fruit = getPlantedFruit(state)
    if fruit == nil then
        logOnce(self, "fruit", "no crop found at the player position")
        return
    end

    if self.pfCheckCount >= 20 then
        return
    end
    self.pfCheckCount = self.pfCheckCount + 1

    local ours, _, parts = self:getPFExpectedAt(x, z, state, fruit.index)
    local ourTons = nil
    local fillType = getFillTypeForFruit(fruit.index)
    if ours ~= nil and fillType ~= nil and type(fillType.massPerLiter) == "number" then
        ourTons = ours * 2 * (fruit.literPerSqm or 0) * 10000 * fillType.massPerLiter
    end
    if ours == nil then
        print(string.format("FYF_PF_CHECK %s: PF %s - mod could not calculate here", tostring(fruit.name), text))
        return
    end
    local tonsOk = pfTons == nil or ourTons == nil or math.abs(pfTons - ourTons) <= 0.15
    print(string.format("FYF_PF_CHECK %s %s: PF %s | mod %d %% | %.1f to/ha | soil %s potential %.3f, N %s/%s -> %.3f, pH %s/%s -> %.3f, seed %s -> %.3f, plow %.2f weeds %.2f mulch %.2f roll %.2f",
        (math.abs(pfPercent - ours) <= 0.011 and tonsOk) and "OK" or "DIFF", tostring(fruit.name), text,
        math.floor(ours * 100 + 0.0001), ourTons or 0,
        tostring(parts.soil), parts.potential,
        tostring(parts.nitrogenAmount), tostring(parts.nitrogenTarget), parts.nitrogen,
        tostring(parts.pHValue), tostring(parts.pHOptimal), parts.pH,
        tostring(parts.seedRate), parts.seed, parts.plow, parts.weed, parts.stubble, parts.roller))
end


-- ---------------------------------------------------------------------------
-- Harvest log: records what the game does while one of your fields is cut,
-- so a forecast can be checked against a real harvest (console: fyfHarvestReport)
-- ---------------------------------------------------------------------------
function FYF:installHarvestTracker()
    if self.harvestTrackerInstalled then
        return
    end
    if FSDensityMapUtil == nil or type(FSDensityMapUtil.cutFruitArea) ~= "function" then
        Logging.warning("FieldYieldForecast: harvest log not available")
        return
    end
    self.harvestTrackerInstalled = true

    -- the game's base yield multiplier, read while a cut is being worked out
    if FSBaseMission ~= nil and type(FSBaseMission.getHarvestScaleMultiplier) == "function" then
        local getMultiplier = FSBaseMission.getHarvestScaleMultiplier
        FSBaseMission.getHarvestScaleMultiplier = function(...)
            local results = packValues(getMultiplier(...))
            if FYF.trackingCut and type(results[1]) == "number" then
                FYF.trackLastBase = results[1]
            end
            return unpackFn(results, 1, results.n)
        end
    end

    local cutFruitArea = FSDensityMapUtil.cutFruitArea
    FSDensityMapUtil.cutFruitArea = function(fruitIndex, sx, sz, wx, wz, hx, hz, ...)
        FYF.trackingCut, FYF.trackLastBase = true, nil
        local results = packValues(cutFruitArea(fruitIndex, sx, sz, wx, wz, hx, hz, ...))
        FYF.trackingCut = false
        pcall(FYF.recordCut, FYF, fruitIndex, sx, sz, wx, wz, results[1], results[2])
        return unpackFn(results, 1, results.n)
    end
end

function FYF:recordCut(fruitIndex, sx, sz, wx, wz, realArea, totalArea)
    if type(realArea) ~= "number" or type(totalArea) ~= "number" or totalArea <= 0 or g_farmlandManager == nil then
        return
    end
    local x, z = (sx + wx) * 0.5, (sz + wz) * 0.5
    local farmlandId = g_farmlandManager:getFarmlandIdAtWorldPosition(x, z)
    local farmId = getLocalFarmId()
    if farmlandId == nil or farmlandId == 0 or farmId == nil or g_farmlandManager:getFarmlandOwner(farmlandId) ~= farmId then
        return
    end
    local pixelToSqm = 1
    if g_currentMission ~= nil and type(g_currentMission.getFruitPixelsToSqm) == "function" then
        pixelToSqm = g_currentMission:getFruitPixelsToSqm() or 1
    end

    self.harvestLog = self.harvestLog or {}
    local record = self.harvestLog[farmlandId]
    if record == nil or record.fruitIndex ~= fruitIndex then
        record = {fruitIndex = fruitIndex, cutSqm = 0, realSqm = 0, baseWeighted = 0, baseSqm = 0, cuts = 0}
        -- the forecast as it stood before the first cut; the panel keeps recalculating while the field is cut
        local forecast = self.lastForecast ~= nil and self.lastForecast[farmlandId] or nil
        local fruit = g_fruitTypeManager:getFruitTypeByIndex(fruitIndex)
        if forecast ~= nil and fruit ~= nil and forecast.fruitName == fruit.name then
            record.forecastAtStart = {fruitName = forecast.fruitName, liters = forecast.liters}
        end
        self.harvestLog[farmlandId] = record
    end
    local cutSqm = totalArea * pixelToSqm
    record.cutSqm = record.cutSqm + cutSqm
    local realSqm = realArea * pixelToSqm
    record.realSqm = record.realSqm + realSqm
    record.cuts = record.cuts + 1

    if self.trackLastBase ~= nil then
        record.baseWeighted = record.baseWeighted + self.trackLastBase * cutSqm
        record.baseSqm = record.baseSqm + cutSqm
    end
end

function FYF:consoleHarvestReport()
    if self.harvestLog == nil or next(self.harvestLog) == nil then
        return "FieldYieldForecast: nothing harvested on your fields since the game was loaded"
    end
    print("FYF_HARVEST_REPORT_START")
    local ids = {}
    for farmlandId in pairs(self.harvestLog) do
        table.insert(ids, farmlandId)
    end
    table.sort(ids)
    for _, farmlandId in ipairs(ids) do
        local r = self.harvestLog[farmlandId]
        local fruit = g_fruitTypeManager:getFruitTypeByIndex(r.fruitIndex)
        local cache = self.measureCache[farmlandId]
        local forecast = self.lastForecast ~= nil and self.lastForecast[farmlandId] or nil
        local forecast = r.forecastAtStart
        local measured = cache ~= nil and cache.measuredHa or nil
        local ratio = (measured ~= nil and measured > 0) and (r.realSqm / 10000) / measured or nil
        print(string.format("FYF_HARVEST field %s %s: area counted by the game %.3f ha, field %s ha (x%s: above 1 = crop rotation bonus applied, below 1 = penalty or missed area) | forecast before harvest %s",
            tostring(farmlandId), tostring(fruit ~= nil and fruit.name or r.fruitIndex),
            r.realSqm / 10000, measured ~= nil and string.format("%.3f", measured) or "?",
            ratio ~= nil and string.format("%.3f", ratio) or "?",
            forecast ~= nil and string.format("%.0f l - calibrate with: fyfCalibrate %s <actual litres>", forecast.liters, tostring(farmlandId)) or "? (select the field in the panel before harvesting)"))
    end
    print("FYF_HARVEST_REPORT_END")
    return "FieldYieldForecast: harvest report written to log.txt"
end

-- ---------------------------------------------------------------------------
-- Calibration from a real harvest (console: fyfCalibrate)
--   fyfCalibrate <field> <actual litres>             uses the panel's last forecast for that field
--   fyfCalibrate <crop> <forecast litres> <actual litres>
--   fyfCalibrate <crop> clear  |  fyfCalibrate     (list)
-- ---------------------------------------------------------------------------
local function findFruitByName(name)
    if name == nil or g_fruitTypeManager == nil then
        return nil
    end
    local upper = string.upper(name)
    for _, fruit in pairs(g_fruitTypeManager:getFruitTypes()) do
        if string.upper(fruit.name or "") == upper or string.upper(getFruitTitle(fruit)) == upper then
            return fruit
        end
    end
    return nil
end

function FYF:consoleCalibrate(a, b, c)
    self.calibration = self.calibration or {}
    if a == nil then
        local parts = {}
        for name, entry in pairs(self.calibration) do
            table.insert(parts, string.format("%s x%.3f (%d harvests)", name, entry.factor, entry.count))
        end
        if #parts == 0 then
            return "FieldYieldForecast: no calibrations. Use: fyfCalibrate <field> <actual litres>  or  fyfCalibrate <crop> <forecast litres> <actual litres>"
        end
        return "FieldYieldForecast calibrations: " .. table.concat(parts, ", ")
    end

    local fruitName, forecastLiters, actualLiters
    local fieldNumber = tonumber(a)
    if fieldNumber ~= nil then
        local record = self.harvestLog ~= nil and self.harvestLog[fieldNumber] or nil
        local forecast = record ~= nil and record.forecastAtStart or nil
        if forecast == nil then
            forecast = self.lastForecast ~= nil and self.lastForecast[fieldNumber] or nil
        end
        if forecast == nil then
            return string.format("FieldYieldForecast: no forecast for field %d in this session. Use: fyfCalibrate <crop> <forecast litres> <actual litres>", fieldNumber)
        end
        fruitName, forecastLiters, actualLiters = forecast.fruitName, forecast.liters, tonumber(b)
    else
        local fruit = findFruitByName(a)
        if fruit == nil then
            return "FieldYieldForecast: unknown crop " .. tostring(a)
        end
        fruitName = fruit.name
        if b ~= nil and string.lower(b) == "clear" then
            self.calibration[fruitName] = nil
            self:saveSettings()
            return "FieldYieldForecast: calibration for " .. fruitName .. " removed"
        end
        forecastLiters, actualLiters = tonumber(b), tonumber(c)
    end

    if forecastLiters == nil or actualLiters == nil or forecastLiters <= 0 or actualLiters <= 0 then
        return "FieldYieldForecast: give the forecast and actual litres as numbers, without commas"
    end

    -- the forecast already includes any earlier calibration, so the new factor builds on it
    local entry = self.calibration[fruitName]
    local previous = entry ~= nil and entry.factor or 1
    local measured = previous * actualLiters / forecastLiters
    if entry == nil then
        self.calibration[fruitName] = {factor = measured, count = 1}
    else
        entry.factor = (entry.factor * entry.count + measured) / (entry.count + 1)
        entry.count = math.min(entry.count + 1, 10)
    end
    self.detailCache = {}
    self:saveSettings()
    return string.format("FieldYieldForecast: %s forecasts now x%.3f (this harvest: %.0f of %.0f litres)", fruitName, self.calibration[fruitName].factor, actualLiters, forecastLiters)
end

-- ---------------------------------------------------------------------------
-- Real field size: count cultivated ground pixels on the farmland
-- ---------------------------------------------------------------------------
function FYF:getMeasureTools()
    if self.measureTools ~= nil then
        return self.measureTools ~= false and self.measureTools or nil
    end

    local ok, tools = pcall(function()
        local mission = g_currentMission
        local groundMapId, groundFirst, groundNum = mission.fieldGroundSystem:getDensityMapData(FieldDensityMap.GROUND_TYPE)

        local farmlandMapId = nil
        if type(g_farmlandManager.getLocalMap) == "function" then
            farmlandMapId = g_farmlandManager:getLocalMap()
        end
        farmlandMapId = farmlandMapId or g_farmlandManager.localMap
        local farmlandBits = g_farmlandManager.numberOfBits
        if farmlandBits == nil and getBitVectorMapNumChannels ~= nil then
            farmlandBits = getBitVectorMapNumChannels(farmlandMapId)
        end

        if groundMapId == nil or farmlandMapId == nil or farmlandBits == nil then
            return nil
        end

        local modifier = DensityMapModifier.new(groundMapId, groundFirst, groundNum, g_terrainNode)
        local groundFilter = DensityMapFilter.new(groundMapId, groundFirst, groundNum, g_terrainNode)
        groundFilter:setValueCompareParams(DensityValueCompareType.GREATER, 0)
        local farmlandFilter = DensityMapFilter.new(farmlandMapId, 0, farmlandBits, g_terrainNode)

        return {
            modifier = modifier,
            groundFilter = groundFilter,
            farmlandFilter = farmlandFilter,
            halfTerrain = (mission.terrainSize or 2048) * 0.5
        }
    end)

    if ok and tools ~= nil then
        self.measureTools = tools
        return tools
    end
    Logging.warning("FieldYieldForecast: could not set up field measuring, using map field sizes")
    self.measureTools = false
    return nil
end

-- returns the number of matching pixels, the total pixels and the world area of a rectangle
local function countGround(tools, x0, z0, x1, z1)
    tools.modifier:setParallelogramWorldCoords(x0, z0, x1, z0, x0, z1, DensityCoordType.POINT_POINT_POINT)
    local _, numPixels, totalPixels = tools.modifier:executeGet(tools.groundFilter, tools.farmlandFilter)
    return numPixels or 0, totalPixels or 0, (x1 - x0) * (z1 - z0)
end

local function getFieldBounds(entry)
    local minX, minZ, maxX, maxZ = math.huge, math.huge, -math.huge, -math.huge
    for _, field in ipairs(entry.fields) do
        if type(field.polygonPoints) == "table" then
            for _, point in pairs(field.polygonPoints) do
                local x, z
                if type(point) == "number" then
                    local ok, px, _, pz = pcall(getWorldTranslation, point)
                    if ok then
                        x, z = px, pz
                    end
                elseif type(point) == "table" then
                    x, z = point.x or point[1], point.z or point[2]
                end
                if type(x) == "number" and type(z) == "number" then
                    minX, maxX = math.min(minX, x), math.max(maxX, x)
                    minZ, maxZ = math.min(minZ, z), math.max(maxZ, z)
                end
            end
        end
        if minX == math.huge and type(field.posX) == "number" and type(field.posZ) == "number" then
            local half = math.sqrt((field.areaHa or 1) * 10000) * 0.75
            minX, maxX = field.posX - half, field.posX + half
            minZ, maxZ = field.posZ - half, field.posZ + half
        end
    end
    if minX == math.huge then
        return nil
    end
    return minX, minZ, maxX, maxZ
end

function FYF:measureField(entry)
    local cache = self.measureCache[entry.farmlandId] or {}
    self.measureCache[entry.farmlandId] = cache
    cache.time = g_time

    local tools = self:getMeasureTools()
    if tools == nil then
        return
    end

    local minX, minZ, maxX, maxZ = getFieldBounds(entry)
    if minX == nil then
        return
    end

    local half = tools.halfTerrain
    local margin = self.MEASURE_MARGIN
    -- sample points stay close to the map outline; the size measurement searches wider
    local sMinX, sMinZ = clamp(minX - 30, -half, half), clamp(minZ - 30, -half, half)
    local sMaxX, sMaxZ = clamp(maxX + 30, -half, half), clamp(maxZ + 30, -half, half)
    minX, minZ = clamp(minX - margin, -half, half), clamp(minZ - margin, -half, half)
    maxX, maxZ = clamp(maxX + margin, -half, half), clamp(maxZ + margin, -half, half)
    if maxX - minX < 1 or maxZ - minZ < 1 or sMaxX - sMinX < 1 or sMaxZ - sMinZ < 1 then
        return
    end

    local ok = pcall(function()
        tools.farmlandFilter:setValueCompareParams(DensityValueCompareType.EQUAL, entry.farmlandId)

        local numPixels, totalPixels, worldArea = countGround(tools, minX, minZ, maxX, maxZ)
        if totalPixels > 0 then
            cache.measuredHa = (numPixels / totalPixels) * worldArea / 10000
        end

        -- sample points spread over the cultivated part of the farmland
        local points = {}
        if (cache.measuredHa or 0) > 0 then
            local targetCount = self.MAX_SAMPLES * 1.5
            local sampleArea = (sMaxX - sMinX) * (sMaxZ - sMinZ)
            local cultivatedShare = clamp(cache.measuredHa * 10000 / sampleArea, 0.05, 1)
            local step = math.max(4, math.sqrt(sampleArea * cultivatedShare / targetCount))
            local x = sMinX + step * 0.5
            while x < sMaxX do
                local z = sMinZ + step * 0.5
                while z < sMaxZ do
                    local n = countGround(tools, x - 1, z - 1, x + 1, z + 1)
                    if n > 0 then
                        table.insert(points, {x = x, z = z})
                    end
                    z = z + step
                end
                x = x + step
            end
            -- thin out evenly if there are too many
            if #points > self.MAX_SAMPLES then
                local thinned = {}
                local stride = #points / self.MAX_SAMPLES
                for i = 1, self.MAX_SAMPLES do
                    table.insert(thinned, points[math.floor((i - 1) * stride) + 1])
                end
                points = thinned
            end
        end
        cache.points = points
    end)

    if not ok then
        Logging.warning("FieldYieldForecast: measuring field %s failed, using map size", tostring(entry.farmlandId))
        self.measureTools = false
    end
end

-- measure one field per call whose measurement is missing or old
function FYF:updateMeasurements()
    local now = g_time or 0
    local selected = self.fields[self:getSelectedListIndex() or 0]
    if selected ~= nil and self.measureCache[selected.farmlandId] == nil then
        self:measureField(selected)
        return
    end
    for _, entry in ipairs(self.fields) do
        local cache = self.measureCache[entry.farmlandId]
        if cache == nil or now - (cache.time or 0) > self.MEASURE_INTERVAL_MS then
            self:measureField(entry)
            return
        end
    end
end

function FYF:getEffectiveAreaHa(entry)
    local cache = self.measureCache[entry.farmlandId]
    if cache ~= nil and (cache.measuredHa or 0) > 0 then
        return cache.measuredHa, true
    end
    return entry.areaHa, false
end

-- averaged yield bonus and crop rotation over the field's sample points (selected field only, cached)
function FYF:getFieldDetail(entry, fruit)
    local cache = self.measureCache[entry.farmlandId]
    if cache == nil or cache.points == nil or #cache.points == 0 then
        return nil
    end

    local key = tostring(entry.farmlandId) .. "_" .. tostring(fruit.index)
    local detail = self.detailCache[key]
    local now = g_time or 0
    if detail ~= nil and now - detail.time < self.DETAIL_INTERVAL_MS then
        return detail
    end

    detail = {time = now, numSamples = 0}
    self.detailCache[key] = detail

    local plantedIndex = entry.state ~= nil and entry.state.fruitTypeIndex or nil
    if plantedIndex == getUnknownFruitIndex() then
        plantedIndex = nil
    end

    local baseSum, baseCount = 0, 0
    local rotSum, rotCount = 0, 0
    local pfSum, pfCount, pfPotSum, pfPotCount = 0, 0, 0, 0
    local pfHarvestSum = 0
    local state = (FieldState ~= nil and type(FieldState.new) == "function") and FieldState.new() or nil

    for _, point in ipairs(cache.points) do
        if state ~= nil and pcall(state.update, state, point.x, point.z) then
            local mult, _, known = getYieldMultiplier(state, fruit.index)
            if known then
                baseSum, baseCount = baseSum + mult, baseCount + 1
            end
            if self.precisionFarming ~= nil then
                local expected, potential, pfParts = self:getPFExpectedAt(point.x, point.z, state, fruit.index)
                if expected ~= nil then
                    pfSum, pfCount = pfSum + expected, pfCount + 1
                    pfHarvestSum = pfHarvestSum + pfParts.harvest
                end
                if potential ~= nil then
                    pfPotSum, pfPotCount = pfPotSum + potential, pfPotCount + 1
                end
            end
        end
        local rot = self:getCropRotationMultiplierAt(point.x, point.z, fruit.index, plantedIndex)
        if rot ~= nil then
            rotSum, rotCount = rotSum + rot, rotCount + 1
        end
    end

    if baseCount > 0 then
        detail.baseMultiplier = baseSum / baseCount
    end
    if rotCount > 0 then
        detail.rotationMultiplier = rotSum / rotCount
    end
    if pfCount > 0 then
        detail.pfMultiplier = pfSum / pfCount
        detail.pfHarvest = pfHarvestSum / pfCount
    end
    if pfPotCount > 0 then
        detail.pfPotential = pfPotSum / pfPotCount
    end
    detail.numSamples = math.max(baseCount, rotCount)
    return detail
end

-- ---------------------------------------------------------------------------
-- Console commands for wiring up Precision Farming
--   fyfDumpPF  : lists Precision Farming's objects, functions and parameter names
--   fyfTracePF : logs what Precision Farming's yield functions receive and return
-- ---------------------------------------------------------------------------
local function getSignature(func)
    local params = {}
    if debug ~= nil and type(debug.getlocal) == "function" then
        for i = 1, 20 do
            local ok, name = pcall(debug.getlocal, func, i)
            if not ok or name == nil then
                break
            end
            table.insert(params, name)
        end
    end
    local where = ""
    if debug ~= nil and type(debug.getinfo) == "function" then
        local ok, info = pcall(debug.getinfo, func, "Su")
        if ok and type(info) == "table" then
            if info.isvararg then
                table.insert(params, "...")
            end
            if #params == 0 and info.nparams ~= nil then
                table.insert(params, "<" .. tostring(info.nparams) .. " params>")
            end
            if info.short_src ~= nil and info.linedefined ~= nil then
                where = string.format("  [%s:%s]", tostring(info.short_src):match("[^/\\]+$") or "", tostring(info.linedefined))
            end
        end
    end
    return "(" .. table.concat(params, ", ") .. ")" .. where
end

function FYF:getPFClassNames()
    local names = {}
    local env = self.precisionFarmingEnv
    if type(env) == "table" then
        for name, value in pairs(env) do
            if type(name) == "string" and type(value) == "table" then
                names[value] = name
            end
        end
    end
    return names
end

function FYF:getClassName(object, classNames)
    local current, depth = object, 0
    while type(current) == "table" and depth < 4 do
        if classNames[current] ~= nil and current ~= object then
            return classNames[current]
        end
        current = getParentTable(current)
        depth = depth + 1
    end
    return nil
end

local function describeValue(value, classNames, depth)
    depth = depth or 0
    local kind = type(value)
    if kind == "number" then
        return string.format("%.5g", value)
    elseif kind == "string" then
        return string.format("%q", string.sub(value, 1, 40))
    elseif kind == "table" then
        if value == g_precisionFarming then
            return "<g_precisionFarming>"
        end
        local className = classNames ~= nil and FYF:getClassName(value, classNames) or nil
        if className ~= nil then
            return "<" .. className .. ">"
        end
        if value.name ~= nil and value.index ~= nil then
            return string.format("<%s #%s>", tostring(value.name), tostring(value.index))
        end
        if depth >= 1 then
            return "{...}"
        end
        local parts, count = {}, 0
        for k, v in pairs(value) do
            count = count + 1
            if count > 40 then
                table.insert(parts, "...")
                break
            end
            table.insert(parts, tostring(k) .. "=" .. describeValue(v, classNames, depth + 1))
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    elseif kind == "nil" then
        return "nil"
    end
    return tostring(value)
end

function FYF:consoleDumpPF()
    self.otherModsSearched = false
    self:findOtherMods()
    local pf = self.precisionFarming
    if pf == nil then
        return "FieldYieldForecast: Precision Farming not found"
    end
    local classNames = self:getPFClassNames()

    print("FYF_PF_DUMP_START (v2)")
    local keys = {}
    for key in pairs(pf) do
        if type(key) == "string" then
            table.insert(keys, key)
        end
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
        local value = pf[key]
        if type(value) == "table" then
            print(string.format("pf.%s = %s", key, describeValue(value, classNames, 1)))
        elseif type(value) ~= "function" then
            print(string.format("pf.%s = %s", key, describeValue(value)))
        end
    end

    -- full signatures for the classes that matter for yield
    local wanted = {"HarvestExtension", "FieldInfoDisplayExtension", "NitrogenMap", "PHMap", "SoilMap", "SeedRateMap", "ValueMap"}
    local env = self.precisionFarmingEnv
    for _, className in ipairs(wanted) do
        local class = env ~= nil and rawget(env, className) or nil
        if type(class) == "table" then
            local names, funcs = collectFunctions(class)
            for _, name in ipairs(names) do
                local lower = string.lower(name)
                if className == "HarvestExtension" or className == "FieldInfoDisplayExtension"
                    or string.find(lower, "yield", 1, true) or string.find(lower, "get", 1, true) == 1 then
                    print(string.format("%s.%s%s", className, name, getSignature(funcs[name])))
                end
            end
        else
            print(string.format("%s: not found", className))
        end
    end
    print("FYF_PF_DUMP_END")
    return "FieldYieldForecast: Precision Farming details written to log.txt"
end

FYF.TRACE_TARGETS = {
    HarvestExtension = {"getSoilYieldFactors", "getYieldFromArea", "getLastMultipliers", "updateLatestFactors", "updateWeedFactor", "setLastScoringValues"},
    FieldInfoDisplayExtension = {"infoBoxAddYieldData", "addFieldInfo", "infoBoxAddData"},
    NitrogenMap = {"getFieldInfoYieldChange", "getYieldFactorByLevelDifference", "getLevelAtWorldPos", "getTargetLevelAtWorldPos", "getNitrogenTargetLevel", "getNitrogenValueFromInternalValue"},
    PHMap = {"getFieldInfoYieldChange", "getYieldFactorByLevelDifference", "getLevelAtWorldPos", "getOptimalPHValueForSoilTypeIndex", "getPhValueFromInternalValue"},
    SoilMap = {"getTypeIndexAtWorldPos", "getYieldPotentialBySoilTypeIndex", "getSoilTypeByIndex"},
    SeedRateMap = {"getSeedRateYieldFactor", "getSeedRateAtWorldPosition", "getOptimalSeedRateByFruitTypeAndSoiltype", "getSeedRateByFruitTypeAndIndex", "updateLastYieldValues"},
    InfoDisplayBoxPrecisionFarming = "*"
}
FYF.TRACE_SKIP = {class = true, copy = true, isa = true, new = true, superClass = true, delete = true, draw = true}
FYF.TRACE_MAX_CALLS = 6

function FYF:consoleTracePF()
    self.otherModsSearched = false
    self:findOtherMods()
    local env = self.precisionFarmingEnv
    if self.precisionFarming == nil or env == nil then
        return "FieldYieldForecast: Precision Farming not found"
    end
    if self.traceInstalled then
        self.traceCounts = {}
        return "FieldYieldForecast: trace counters reset"
    end

    local classNames = self:getPFClassNames()
    self.traceCounts = {}
    local installed = 0

    for className, functionNames in pairs(self.TRACE_TARGETS) do
        local class = rawget(env, className) or rawget(getGlobalEnv(), className)
        if type(class) ~= "table" then
            print("FYF_TRACE " .. className .. ": class not found")
        end
        if type(class) == "table" then
            if functionNames == "*" then
                functionNames = {}
                for _, name in ipairs((collectFunctions(class))) do
                    if not self.TRACE_SKIP[name] then
                        table.insert(functionNames, name)
                    end
                end
            end
            for _, functionName in ipairs(functionNames) do
                local original = class[functionName]
                if type(original) == "function" then
                    local label = className .. "." .. functionName
                    class[functionName] = function(...)
                        local args = packValues(...)
                        local results = packValues(original(...))
                        local count = (FYF.traceCounts[label] or 0) + 1
                        FYF.traceCounts[label] = count
                        if count <= FYF.TRACE_MAX_CALLS then
                            local ok = pcall(function()
                                local argText, resultText = {}, {}
                                for i = 1, args.n do
                                    table.insert(argText, describeValue(args[i], classNames))
                                end
                                for i = 1, results.n do
                                    table.insert(resultText, describeValue(results[i], classNames))
                                end
                                print(string.format("FYF_TRACE %s #%d args(%s) -> (%s)", label, count, table.concat(argText, ", "), table.concat(resultText, ", ")))
                            end)
                            if not ok then
                                print("FYF_TRACE " .. label .. " (could not describe values)")
                            end
                        end
                        return unpackFn(results, 1, results.n)
                    end
                    installed = installed + 1
                end
            end
        end
    end

    self.traceInstalled = true
    return string.format("FieldYieldForecast: tracing %d Precision Farming functions. Stand on a field, then harvest a little.", installed)
end

-- ---------------------------------------------------------------------------
-- Selection
-- ---------------------------------------------------------------------------
function FYF:moveFieldSelection(direction)
    local count = #self.fields
    if count == 0 then
        return
    end
    local index = self:getSelectedListIndex() or 1
    index = index + direction
    if index < 1 then
        index = count
    elseif index > count then
        index = 1
    end
    self.selectedFarmlandId = self.fields[index].farmlandId
end

function FYF:moveCropSelection(direction)
    if #self.crops == 0 then
        self:buildCropList()
    end
    local count = #self.crops
    local index = self.selectedCropIndex + direction
    if index < 0 then
        index = count
    elseif index > count then
        index = 0
    end
    self.selectedCropIndex = index
end

-- ---------------------------------------------------------------------------
-- Input
-- ---------------------------------------------------------------------------
function FYF:setCursorActive(active)
    if self.cursorActive == active then
        return
    end
    if not active and (self.dragging ~= nil or self.resizing ~= nil) then
        self.dragging = nil
        self.resizing = nil
        self:saveSettings()
    end
    self.cursorActive = active

    if g_inputBinding ~= nil and type(g_inputBinding.setShowMouseCursor) == "function" then
        g_inputBinding:setShowMouseCursor(active)
    end

    -- stop the vehicle camera from turning with the mouse while the cursor is in use
    if active then
        self.lockedCameras = {}
        local vehicle = nil
        if g_localPlayer ~= nil and type(g_localPlayer.getCurrentVehicle) == "function" then
            local ok, result = pcall(g_localPlayer.getCurrentVehicle, g_localPlayer)
            if ok then
                vehicle = result
            end
        end
        if vehicle ~= nil and vehicle.spec_enterable ~= nil and vehicle.spec_enterable.cameras ~= nil then
            for _, camera in pairs(vehicle.spec_enterable.cameras) do
                table.insert(self.lockedCameras, {camera = camera, isRotatable = camera.isRotatable})
                camera.isRotatable = false
            end
        end
    else
        for _, locked in ipairs(self.lockedCameras) do
            locked.camera.isRotatable = locked.isRotatable
        end
        self.lockedCameras = {}
    end
end

function FYF:onActionMouse()
    if self.isVisible then
        self:setCursorActive(not self.cursorActive)
    end
end

local function isInside(rect, posX, posY)
    return rect ~= nil and posX >= rect.x and posX <= rect.x + rect.w and posY >= rect.y and posY <= rect.y + rect.h
end

-- ---------------------------------------------------------------------------
-- Panel position: dragged with the mouse, kept in modSettings between sessions
-- ---------------------------------------------------------------------------
function FYF:getSettingsPath()
    if getUserProfileAppPath == nil then
        return nil
    end
    local ok, base = pcall(getUserProfileAppPath)
    if not ok or type(base) ~= "string" then
        return nil
    end
    local folder = base .. "modSettings/"
    if createFolder ~= nil then
        pcall(createFolder, folder)
    end
    return folder .. self.SETTINGS_FILE
end

function FYF:loadSettings()
    local path = self:getSettingsPath()
    if path == nil or XMLFile == nil or (fileExists ~= nil and not fileExists(path)) then
        return
    end
    local ok = pcall(function()
        local xmlFile = XMLFile.load("fyfSettings", path)
        if xmlFile == nil then
            return
        end
        local x = xmlFile:getFloat("fieldYieldForecast.panel#x")
        local y = xmlFile:getFloat("fieldYieldForecast.panel#y")
        local visible = xmlFile:getBool("fieldYieldForecast.panel#visible")
        local panelScale = xmlFile:getFloat("fieldYieldForecast.panel#scale")
        if panelScale ~= nil then
            self.PANEL_SCALE = clamp(panelScale, self.MIN_PANEL_SCALE, self.MAX_PANEL_SCALE)
        end
        if x ~= nil and y ~= nil then
            self.POS_X, self.POS_Y = clamp(x, 0.05, 1), clamp(y, 0.05, 1)
        end
        if visible ~= nil then
            self.isVisible = visible
        end
        self.calibration = {}
        local formulaVersion = xmlFile:getInt("fieldYieldForecast#formula") or 1
        local i = 0
        while true do
            local key = string.format("fieldYieldForecast.calibration.crop(%d)", i)
            local name = xmlFile:getString(key .. "#name")
            if name == nil then
                break
            end
            local factor = xmlFile:getFloat(key .. "#factor")
            if factor ~= nil and factor > 0 then
                if formulaVersion == 2 then
                    -- formula 2 left out PF's extra 5 % at harvest; it is back in formula 3,
                    -- so a calibration made under formula 2 is scaled to give the same result
                    factor = factor / 1.05
                    self.calibrationMigrated = true
                end
                self.calibration[name] = {factor = factor, count = xmlFile:getInt(key .. "#count") or 1}
            end
            i = i + 1
        end
        xmlFile:delete()
    end)
    if not ok then
        Logging.warning("FieldYieldForecast: could not read %s", tostring(path))
    end
end

function FYF:saveSettings()
    local path = self:getSettingsPath()
    if path == nil or XMLFile == nil then
        return
    end
    local ok = pcall(function()
        local xmlFile = XMLFile.create("fyfSettings", path, "fieldYieldForecast")
        if xmlFile == nil then
            return
        end
        xmlFile:setFloat("fieldYieldForecast.panel#x", self.POS_X)
        xmlFile:setFloat("fieldYieldForecast.panel#y", self.POS_Y)
        xmlFile:setBool("fieldYieldForecast.panel#visible", self.isVisible)
        xmlFile:setFloat("fieldYieldForecast.panel#scale", self.PANEL_SCALE)
        xmlFile:setInt("fieldYieldForecast#formula", 3)
        local i = 0
        for name, entry in pairs(self.calibration or {}) do
            local key = string.format("fieldYieldForecast.calibration.crop(%d)", i)
            xmlFile:setString(key .. "#name", name)
            xmlFile:setFloat(key .. "#factor", entry.factor)
            xmlFile:setInt(key .. "#count", entry.count)
            i = i + 1
        end
        xmlFile:save()
        xmlFile:delete()
    end)
    if not ok then
        Logging.warning("FieldYieldForecast: could not save %s", tostring(path))
    end
end

function FYF:consoleResetPosition()
    self.POS_X, self.POS_Y = self.DEFAULT_POS_X, self.DEFAULT_POS_Y
    self.PANEL_SCALE = 1
    self:saveSettings()
    return "FieldYieldForecast: panel moved back to its default position and size"
end

function FYF:mouseEvent(posX, posY, isDown, isUp, button)
    if not self.cursorActive or not self.isVisible then
        self.dragging = nil
        self.resizing = nil
        return
    end

    -- resizing from the bottom-left corner: moving left / down makes it bigger
    if self.resizing ~= nil then
        local r = self.resizing
        local grow = math.max(r.startX - posX, (r.startY - posY) / ((g_screenAspectRatio ~= nil and g_screenAspectRatio) or (16 / 9)))
        if r.startX - posX < 0 and r.startY - posY < 0 then
            grow = math.min(r.startX - posX, (r.startY - posY) / ((g_screenAspectRatio ~= nil and g_screenAspectRatio) or (16 / 9)))
        end
        self.PANEL_SCALE = clamp(r.startScale * (r.startWidth + grow) / r.startWidth, self.MIN_PANEL_SCALE, self.MAX_PANEL_SCALE)
        if isUp then
            self.resizing = nil
            self:saveSettings()
        end
        return
    end

    -- dragging the panel by its title bar
    if self.dragging ~= nil then
        self.POS_X = posX + self.dragging.offsetX
        self.POS_Y = posY + self.dragging.offsetY
        if isUp then
            self.dragging = nil
            self:saveSettings()
        end
        return
    end

    if not isDown then
        return
    end

    local leftButton = Input ~= nil and Input.MOUSE_BUTTON_LEFT or 1
    local wheelUp = Input ~= nil and Input.MOUSE_BUTTON_WHEEL_UP or 4
    local wheelDown = Input ~= nil and Input.MOUSE_BUTTON_WHEEL_DOWN or 5

    if not isInside(self.hitPanel, posX, posY) then
        return
    end

    if button == leftButton then
        if isInside(self.hitResize, posX, posY) and (self.baseWidth or 0) > 0 then
            self.resizing = {startX = posX, startY = posY, startScale = self.PANEL_SCALE, startWidth = self.baseWidth * self.PANEL_SCALE}
            return
        end
        if isInside(self.hitHeader, posX, posY) then
            self.dragging = {offsetX = self.POS_X - posX, offsetY = self.POS_Y - posY}
            return
        end
        if isInside(self.hitCrop, posX, posY) then
            -- left half of the crop line = previous crop, right half = next crop
            if posX < self.hitCrop.x + self.hitCrop.w * 0.5 then
                self:moveCropSelection(-1)
            else
                self:moveCropSelection(1)
            end
            return
        end
        for _, row in ipairs(self.hitRows) do
            if isInside(row, posX, posY) then
                self.selectedFarmlandId = row.farmlandId
                return
            end
        end
    elseif button == wheelUp or button == wheelDown then
        local direction = button == wheelUp and -1 or 1
        if isInside(self.hitHeader, posX, posY) then
            -- wheel on the title bar: up = bigger, down = smaller
            self.PANEL_SCALE = clamp(self.PANEL_SCALE - direction * 0.05, self.MIN_PANEL_SCALE, self.MAX_PANEL_SCALE)
            self:saveSettings()
        elseif isInside(self.hitCrop, posX, posY) then
            self:moveCropSelection(direction)
        else
            self:moveFieldSelection(direction)
        end
    end
end

function FYF:onActionToggle()
    self.isVisible = not self.isVisible
    self.dragging = nil
    self:saveSettings()
    if not self.isVisible then
        self:setCursorActive(false)
    end
    if self.isVisible then
        self:refreshFields()
        self.refreshTimer = 0
    end
end

function FYF:onActionField(actionName, inputValue, callbackState)
    if self.isVisible then
        self:moveFieldSelection(callbackState or 1)
    end
end

function FYF:onActionCrop(actionName, inputValue, callbackState)
    if self.isVisible then
        self:moveCropSelection(callbackState or 1)
    end
end

function FYF.registerActionEvents()
    if g_inputBinding == nil or InputAction == nil then
        return
    end

    local definitions = {
        {"FYF_TOGGLE", FYF.onActionToggle, 0},
        {"FYF_MOUSE", FYF.onActionMouse, 0},
        {"FYF_FIELD_NEXT", FYF.onActionField, 1},
        {"FYF_FIELD_PREV", FYF.onActionField, -1},
        {"FYF_CROP_NEXT", FYF.onActionCrop, 1},
        {"FYF_CROP_PREV", FYF.onActionCrop, -1}
    }

    for _, def in ipairs(definitions) do
        local action = InputAction[def[1]]
        if action ~= nil then
            local _, eventId = g_inputBinding:registerActionEvent(action, FYF, def[2], false, true, false, true, def[3])
            if eventId ~= nil and eventId ~= "" then
                g_inputBinding:setActionEventTextVisibility(eventId, false)
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Mod event listener callbacks
-- ---------------------------------------------------------------------------
function FYF:loadMap()
    self.fields = {}
    self.crops = {}
    self.selectedFarmlandId = nil
    self.selectedCropIndex = 0
    self.refreshTimer = 0
    self.measureCache = {}
    self.detailCache = {}
    self.measureTools = nil
    self.measureTimer = 0
    self.otherModsSearched = false
    self.cropRotation = nil
    self.rowCropSystem = nil
    self.cropRotationAfterRowCrops = false
    self.precisionFarming = nil
    self.pfConfig = nil
    self.pfCheckInstalled = false
    self.inPFCalc = false
    self.pfCheckErrorLogged = false
    self.pfLogged = {}

    self.dragging = nil
    self.resizing = nil
    self.harvestLog = {}
    self.lastForecast = {}
    self.calibration = {}
    self.calibrationMigrated = false
    self:loadSettings()
    if self.calibrationMigrated then
        Logging.info("FieldYieldForecast: calibrations adjusted for the updated Precision Farming formula")
        self:saveSettings()
    end

    if addConsoleCommand ~= nil then
        addConsoleCommand("fyfHarvestReport", "Field Yield Forecast: write what was harvested on your fields to log.txt", "consoleHarvestReport", self)
        addConsoleCommand("fyfCalibrate", "Field Yield Forecast: correct a crop's forecast from a real harvest", "consoleCalibrate", self)
        addConsoleCommand("fyfResetPosition", "Field Yield Forecast: move the panel back to its default position and size", "consoleResetPosition", self)
        addConsoleCommand("fyfDumpPF", "Field Yield Forecast: write Precision Farming's function list to log.txt", "consoleDumpPF", self)
        addConsoleCommand("fyfTracePF", "Field Yield Forecast: log Precision Farming's yield calculations to log.txt", "consoleTracePF", self)
    end
end

function FYF:deleteMap()
    if removeConsoleCommand ~= nil then
        removeConsoleCommand("fyfHarvestReport")
        removeConsoleCommand("fyfCalibrate")
        removeConsoleCommand("fyfResetPosition")
        removeConsoleCommand("fyfDumpPF")
        removeConsoleCommand("fyfTracePF")
    end
    self.measureCache = {}
    self.detailCache = {}
    self.measureTools = nil
    self:setCursorActive(false)
    self.fields = {}
    self.crops = {}
end

function FYF:update(dt)
    if not self.isVisible or g_currentMission == nil then
        return
    end

    -- belt and braces: discard any look input that still reached the player while the cursor is in use
    if self.cursorActive and g_localPlayer ~= nil and g_localPlayer.inputComponent ~= nil then
        g_localPlayer.inputComponent.cameraRotationX = 0
        g_localPlayer.inputComponent.cameraRotationY = 0
    end

    -- give the mouse back when a menu opens
    if self.cursorActive and g_gui ~= nil and g_gui:getIsGuiVisible() then
        self:setCursorActive(false)
    end

    self.refreshTimer = self.refreshTimer - dt
    if self.refreshTimer <= 0 then
        self.refreshTimer = self.REFRESH_INTERVAL_MS
        self:findOtherMods()
        self:refreshFields()
    end

    -- measure real field sizes a little at a time
    self.measureTimer = (self.measureTimer or 0) - dt
    if self.measureTimer <= 0 then
        self.measureTimer = 250
        self:updateMeasurements()
    end
end

function FYF:draw()
    self.hitRows = {}
    self.hitCrop = nil
    self.hitPanel = nil
    self.hitHeader = nil
    self.hitResize = nil

    if not self.isVisible or g_currentMission == nil then
        return
    end
    if g_gui ~= nil and g_gui:getIsGuiVisible() then
        return
    end
    if g_noHudModeEnabled then
        return
    end
    local hud = g_currentMission.hud
    if hud ~= nil and hud.isVisible == false then
        return
    end

    local scale = 1
    if g_gameSettings ~= nil and type(g_gameSettings.getValue) == "function" then
        local ok, value = pcall(g_gameSettings.getValue, g_gameSettings, "uiScale")
        if ok and type(value) == "number" and value > 0 then
            scale = value
        end
    end
    self.PANEL_SCALE = clamp(self.PANEL_SCALE or 1, self.MIN_PANEL_SCALE, self.MAX_PANEL_SCALE)
    local uiScale = scale
    scale = scale * self.PANEL_SCALE

    local size = self.TEXT_SIZE * scale
    local smallSize = size * 0.85
    local lineH = size * 1.45
    local padY = size * 0.6
    local padX = 0.006 * scale
    local width = self.WIDTH * scale

    local fieldCount = #self.fields
    local rows = math.max(1, math.min(fieldCount, self.MAX_ROWS))
    local selectedIndex = self:getSelectedListIndex()
    local entry = selectedIndex ~= nil and self.fields[selectedIndex] or nil

    -- build detail lines for the selected field
    local details = {}
    if entry ~= nil then
        local cropText
        local projection = self:getProjection(entry)
        if self.selectedCropIndex == 0 then
            cropText = "< " .. txt("fyf_plantedCrop", "Planted crop") .. " >"
        else
            cropText = "< " .. self.crops[self.selectedCropIndex].title .. " >"
        end
        table.insert(details, {txt("fyf_crop", "Crop"), cropText})
        table.insert(details, {txt("fyf_onFieldNow", "On field now"), getGrowthText(entry.state)})

        local effectiveHa, isMeasured = self:getEffectiveAreaHa(entry)
        do
            local area, unit = convertArea(effectiveHa)
            local sizeText = formatNumber(area, 2) .. " " .. unit
            if isMeasured then
                local mapArea = convertArea(entry.areaHa)
                if math.abs(effectiveHa - entry.areaHa) > 0.01 then
                    sizeText = sizeText .. " " .. txt("fyf_mapArea", "(map %s)", formatNumber(mapArea, 2))
                else
                    sizeText = sizeText .. " " .. txt("fyf_measured", "(measured)")
                end
            else
                sizeText = sizeText .. " " .. txt("fyf_mapSize", "(map size)")
            end
            table.insert(details, {txt("fyf_fieldSize", "Field size"), sizeText})
        end

        if projection ~= nil then
            local area, unit = convertArea(projection.areaHa)
            local yieldText = formatVolume(projection.liters)
            if projection.tons ~= nil then
                yieldText = yieldText .. "  (~" .. formatNumber(projection.tons, 1) .. " t)"
            end
            table.insert(details, {txt("fyf_projectedYield", "Projected yield"), yieldText, true})
            if self.selectedCropIndex == 0 then
                details[#details][1] = txt("fyf_projectedCrop", "Projected %s", projection.title)
            end
            if area > 0 then
                local perArea = formatVolume(projection.liters / area)
                if projection.tons ~= nil then
                    perArea = perArea .. "  (" .. formatNumber(projection.tons / area, 1) .. " t)"
                end
                table.insert(details, {txt("fyf_perArea", "Per %s", unit), perArea})
            end

            if projection.usesPF then
                local pfText = txt("fyf_pfExpected", "%d%% expected", math.floor((projection.pfExpected or 0) * 100 + 0.5))
                if projection.maxMultiplier ~= nil then
                    pfText = pfText .. " " .. txt("fyf_pfPotential", "(potential %d%%)", math.floor(projection.maxMultiplier * 100 + 0.5))
                end

                table.insert(details, {txt("fyf_precisionFarming", "Precision Farming"), pfText})
            elseif projection.stateKnown then
                local bonusText = string.format("+%d%%", math.floor((projection.multiplier - 1) * 100 + 0.5))
                if projection.maxMultiplier ~= nil and projection.maxMultiplier > 1 then
                    bonusText = bonusText .. " " .. txt("fyf_ofMax", "of max +%d%%", math.floor((projection.maxMultiplier - 1) * 100 + 0.5))
                end
                table.insert(details, {txt("fyf_yieldBonus", "Yield bonus"), bonusText})
            else
                table.insert(details, {txt("fyf_yieldBonus", "Yield bonus"), txt("fyf_bonusUnknown", "unknown (base yield shown)")})
            end

            if self.cropRotation ~= nil then
                if projection.rotationCapped then
                    table.insert(details, {txt("fyf_cropRotation", "Crop rotation"), txt("fyf_rotationLost", "+%d%% lost to Row Crop System", math.floor((projection.rotationCapped - 1) * 100 + 0.5))})
                elseif projection.rotationMultiplier ~= nil then
                    local pct = math.floor((projection.rotationMultiplier - 1) * 100 + 0.5)
                    table.insert(details, {txt("fyf_cropRotation", "Crop rotation"), string.format("%d%% (%s%d%%)", math.floor(projection.rotationMultiplier * 100 + 0.5), pct >= 0 and "+" or "", pct)})
                else
                    table.insert(details, {txt("fyf_cropRotation", "Crop rotation"), txt("fyf_measuring", "measuring...")})
                end
            end
            if projection.calibration ~= nil then
                table.insert(details, {txt("fyf_calibrated", "Calibrated"), txt("fyf_calibratedValue", "x%.3f from your harvests", projection.calibration)})
            end
            if self.precisionFarming ~= nil and not projection.usesPF then
                table.insert(details, {txt("fyf_precisionFarming", "Precision Farming"), txt("fyf_pfNotRead", "could not read - base bonus shown")})
            end
        else
            table.insert(details, {txt("fyf_projectedYield", "Projected yield"), txt("fyf_pickCrop", "pick a crop (Alt+Left/Right)")})
        end
    end

    local detailLines = #details
    local totalH = padY * 2 + lineH * (1 + rows + detailLines) + (detailLines > 0 and padY or 0) + smallSize * 1.6

    -- keep the whole panel on screen, also after the UI scale changes
    self.POS_X = clamp(self.POS_X, width, 1)
    self.POS_Y = clamp(self.POS_Y, math.min(totalH, 1), 1)

    local x0 = self.POS_X - width
    local yTop = self.POS_Y
    local xLeft = x0 + padX
    local xRight = x0 + width - padX

    self.hitPanel = {x = x0, y = yTop - totalH, w = width, h = totalH}
    self.baseWidth = self.WIDTH * uiScale

    -- background
    if drawFilledRect ~= nil then
        drawFilledRect(x0, yTop - totalH, width, totalH, 0, 0, 0, 0.6)
    end

    local y = yTop - padY - size

    -- header: the title bar is the drag handle while the mouse cursor is shown
    self.hitHeader = {x = x0, y = y - size * 0.4, w = width, h = yTop - (y - size * 0.4)}
    if self.cursorActive and drawFilledRect ~= nil then
        local alpha = self.dragging ~= nil and 0.25 or 0.12
        drawFilledRect(self.hitHeader.x, self.hitHeader.y, self.hitHeader.w, self.hitHeader.h, 1, 1, 1, alpha)
    end
    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextBold(true)
    setTextColor(1, 1, 1, 1)
    local titleText = txt("fyf_title", "Yield Forecast - Owned Fields")
    renderText(xLeft, y, fitSize(titleText, size, width * 0.82 - padX), titleText)
    setTextBold(false)
    if fieldCount > 0 then
        setTextAlignment(RenderText.ALIGN_RIGHT)
        setTextColor(0.7, 0.7, 0.7, 1)
        renderText(xRight, y, smallSize, string.format("%d/%d", selectedIndex or 0, fieldCount))
    end
    y = y - lineH

    -- field list
    if fieldCount == 0 then
        setTextAlignment(RenderText.ALIGN_LEFT)
        setTextColor(0.7, 0.7, 0.7, 1)
        renderText(xLeft, y, size, txt("fyf_noFields", "No owned fields"))
        y = y - lineH
    else
        local first = 1
        if fieldCount > rows then
            first = clamp((selectedIndex or 1) - math.floor(rows / 2), 1, fieldCount - rows + 1)
        end

        for i = first, first + rows - 1 do
            local rowEntry = self.fields[i]
            local isSelected = i == selectedIndex
            table.insert(self.hitRows, {x = x0, y = y - size * 0.3, w = width, h = lineH, farmlandId = rowEntry.farmlandId})

            if isSelected then
                if drawFilledRect ~= nil then
                    drawFilledRect(x0, y - size * 0.3, width, lineH, 0.25, 0.55, 0.1, 0.55)
                end
                setTextBold(true)
                setTextColor(1, 1, 1, 1)
            else
                setTextBold(false)
                setTextColor(0.8, 0.8, 0.8, 1)
            end

            local area, unit = convertArea((self:getEffectiveAreaHa(rowEntry)))
            local plantedFruit = getPlantedFruit(rowEntry.state)

            setTextAlignment(RenderText.ALIGN_LEFT)
            renderText(xLeft, y, size, txt("fyf_field", "Field %s", tostring(rowEntry.farmlandId)))
            renderText(x0 + width * 0.55, y, size, plantedFruit ~= nil and getFruitTitle(plantedFruit) or "-")
            setTextAlignment(RenderText.ALIGN_RIGHT)
            renderText(x0 + width * 0.50, y, size, formatNumber(area, 2) .. " " .. unit)

            y = y - lineH
        end
        setTextBold(false)
    end

    -- details of the selected field
    if detailLines > 0 then
        y = y - padY
        for lineIndex, line in ipairs(details) do
            if lineIndex == 1 then
                self.hitCrop = {x = x0, y = y - size * 0.3, w = width, h = lineH}
                if self.cursorActive and drawFilledRect ~= nil then
                    drawFilledRect(x0, y - size * 0.3, width, lineH, 1, 1, 1, 0.08)
                end
            end
            local lineSize = size
            if getTextWidth ~= nil then
                local needed = getTextWidth(size, line[1]) + getTextWidth(size, line[2]) + padX * 2
                if needed > width - padX * 2 then
                    lineSize = size * (width - padX * 2) / needed
                end
            end
            setTextAlignment(RenderText.ALIGN_LEFT)
            setTextBold(false)
            setTextColor(0.7, 0.7, 0.7, 1)
            renderText(xLeft, y, lineSize, line[1])

            setTextAlignment(RenderText.ALIGN_RIGHT)
            if line[3] then
                setTextBold(true)
                setTextColor(1, 0.85, 0.2, 1)
            else
                setTextColor(1, 1, 1, 1)
            end
            renderText(xRight, y, lineSize, line[2])
            y = y - lineH
        end
    end

    -- resize handle in the bottom-left corner (the top-right corner stays in place)
    local handleW = 0.012 * uiScale
    local handleH = handleW * ((g_screenAspectRatio ~= nil and g_screenAspectRatio) or (16 / 9))
    self.hitResize = {x = x0, y = yTop - totalH, w = handleW, h = handleH}
    if self.cursorActive and drawFilledRect ~= nil then
        local alpha = self.resizing ~= nil and 0.6 or 0.35
        drawFilledRect(x0, yTop - totalH, handleW, handleH * 0.25, 1, 1, 1, alpha)
        drawFilledRect(x0, yTop - totalH, handleW * 0.25, handleH, 1, 1, 1, alpha)
    end

    -- key hints
    setTextBold(false)
    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextColor(0.6, 0.6, 0.6, 1)
    local hint = txt("fyf_hintKeys", "Alt+Up/Down: field   Alt+Left/Right: crop   Alt+M: mouse")
    if self.cursorActive then
        hint = txt("fyf_hintMouse", "Drag title: move  |  Drag corner or scroll title: size  |  Alt+M: done")
    end
    renderText(xLeft, yTop - totalH + padY * 0.7, fitSize(hint, smallSize, width - padX * 2), hint)

    -- reset text state for other HUD code
    setTextColor(1, 1, 1, 1)
    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextBold(false)
end

-- ---------------------------------------------------------------------------
-- Registration
-- ---------------------------------------------------------------------------
if PlayerInputComponent ~= nil and PlayerInputComponent.registerGlobalPlayerActionEvents ~= nil then
    PlayerInputComponent.registerGlobalPlayerActionEvents = Utils.appendedFunction(PlayerInputComponent.registerGlobalPlayerActionEvents, FYF.registerActionEvents)
elseif FSBaseMission ~= nil and FSBaseMission.registerActionEvents ~= nil then
    FSBaseMission.registerActionEvents = Utils.appendedFunction(FSBaseMission.registerActionEvents, FYF.registerActionEvents)
end

-- While the mouse cursor is in use, swallow the on-foot look input so the player camera stays still
if PlayerInputComponent ~= nil then
    for _, functionName in ipairs({"onInputLookLeftRight", "onInputLookUpDown"}) do
        if type(PlayerInputComponent[functionName]) == "function" then
            PlayerInputComponent[functionName] = Utils.overwrittenFunction(PlayerInputComponent[functionName], function(inputComponent, superFunc, ...)
                if FYF.cursorActive then
                    return
                end
                return superFunc(inputComponent, ...)
            end)
        end
    end
end

addModEventListener(FYF)
