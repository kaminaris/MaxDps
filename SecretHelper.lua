local addonName, MaxDps = ...

local GetTime = GetTime
local ipairs = ipairs
local pcall = pcall
local C_Spell_GetOverrideSpell = C_Spell and C_Spell.GetOverrideSpell
local C_Spell_GetSpellName = MaxDps and function(spellID)
    return MaxDps:GetSpellName(spellID)
end

local overrideSpellCache = {}
local overrideCacheTime = -1

local spellBookCache = {}
local spellNameDuration = {}
local spellNameTrackedID = {}
MaxDps.DOTSName = {}

local CATEGORY_FALLBACK = {
    HiddenAura  = -2,
    HiddenSpell = -1,
    Essential   = 0,
    Utility     = 1,
    TrackedBuff = 2,
    TrackedBar  = 3,
}

local function GetCategoryEnum()
    local categories = Enum and Enum.CooldownViewerCategory
    if type(categories) == "table" and next(categories) then
        return categories
    end
    return CATEGORY_FALLBACK
end

local allCategoryValues
local function GetAllCategoryValues()
    if allCategoryValues then return allCategoryValues end
    allCategoryValues = {}
    local seen = {}
    for _, value in pairs(GetCategoryEnum()) do
        if type(value) == "number" and not seen[value] then
            seen[value] = true
            allCategoryValues[#allCategoryValues + 1] = value
        end
    end
    table.sort(allCategoryValues, function(a, b) return a > b end)
    return allCategoryValues
end

local AURA_CATEGORY_NAMES = { "TrackedBuff", "TrackedBar", "HiddenAura" }

local function SafeCategorySet(category)
    if not (C_CooldownViewer and C_CooldownViewer.GetCooldownViewerCategorySet) then return nil end
    local ok, ids = pcall(C_CooldownViewer.GetCooldownViewerCategorySet, category, true)
    if ok and type(ids) == "table" then return ids end
    return nil
end

local PLAYER_SCOPED_IDS = {
    8075, -- Strength of Earth Totem
    8835, -- Grace of Air Totem
    3599, -- Searing Totem
    8190, -- Magma Totem
    5171, -- Slice and Dice Rank 1
    6774, -- Slice and Dice Rank 2
}

local function IsPlayerScoped(spellID)
    if not spellID then return false end
    if C_Spell.IsSpellHelpful(spellID) then return true end
    local name = C_Spell_GetSpellName(spellID)
    if not name then return false end
    for i = 1, #PLAYER_SCOPED_IDS do
        if C_Spell_GetSpellName(PLAYER_SCOPED_IDS[i]) == name then return true end
    end
    return false
end

-- totem tracking that understands Call of the Elements/Ancestors/Spirits
local MAX_TOTEM_SLOTS = MAX_TOTEMS or 4
local TOTEM_PAIR_WINDOW = 0.5

local FIRE_SLOT  = FIRE_TOTEM_SLOT  or 1
local EARTH_SLOT = EARTH_TOTEM_SLOT or 2
local WATER_SLOT = WATER_TOTEM_SLOT or 3
local AIR_SLOT   = AIR_TOTEM_SLOT   or 4

-- English fallback for which slot a totem lives in (used only when the game
-- cannot tell us via GetMultiCastTotemSpells)
local TOTEM_ELEMENT = {
    ["Searing Totem"] = FIRE_SLOT, ["Fire Nova Totem"] = FIRE_SLOT, ["Magma Totem"] = FIRE_SLOT,
    ["Flametongue Totem"] = FIRE_SLOT, ["Frost Resistance Totem"] = FIRE_SLOT, ["Totem of Wrath"] = FIRE_SLOT,
    ["Fire Elemental Totem"] = FIRE_SLOT,
    ["Stoneskin Totem"] = EARTH_SLOT, ["Earthbind Totem"] = EARTH_SLOT, ["Stoneclaw Totem"] = EARTH_SLOT,
    ["Strength of Earth Totem"] = EARTH_SLOT, ["Tremor Totem"] = EARTH_SLOT, ["Earth Elemental Totem"] = EARTH_SLOT,
    ["Healing Stream Totem"] = WATER_SLOT, ["Mana Spring Totem"] = WATER_SLOT, ["Poison Cleansing Totem"] = WATER_SLOT,
    ["Disease Cleansing Totem"] = WATER_SLOT, ["Fire Resistance Totem"] = WATER_SLOT, ["Mana Tide Totem"] = WATER_SLOT,
    ["Cleansing Totem"] = WATER_SLOT,
    ["Grounding Totem"] = AIR_SLOT, ["Nature Resistance Totem"] = AIR_SLOT, ["Windfury Totem"] = AIR_SLOT,
    ["Sentry Totem"] = AIR_SLOT, ["Windwall Totem"] = AIR_SLOT, ["Grace of Air Totem"] = AIR_SLOT,
    ["Tranquil Air Totem"] = AIR_SLOT, ["Wrath of Air Totem"] = AIR_SLOT,
}

local CALL_SPELL_IDS = { [66842] = 1, [66843] = 2, [66844] = 3 } -- Call of the Elements / Ancestors / Spirits

local slotNames = {}       -- slot -> { [totemName] = true }
local slotStamp = {}       -- slot -> time the slot came up
local knownTotemNames = {}
local recentCasts = {}     -- { name = ..., t = ... }

local function Norm(name)
    if type(name) ~= "string" then return nil end
    name = name:gsub("%s+[IVXLC]+$", "")
    return name
end

local function SlotUp(slot)
    if not GetTotemDuration then return false end
    local ok, dur = pcall(GetTotemDuration, slot)
    if not ok then return false end
    if MaxDps:issecretvalue(dur) then return true end
    return dur ~= nil
end

local function ReadSlotName(slot)
    if not GetTotemInfo then return nil end
    local ok, _, totemName = pcall(GetTotemInfo, slot)
    if ok and not MaxDps:issecretvalue(totemName) and type(totemName) == "string" and totemName ~= "" then
        return Norm(totemName)
    end
end

local multiCastCache = {}
local function SlotAllows(slot, name)
    local elem = TOTEM_ELEMENT[name]
    if elem then return elem == slot end
    if GetMultiCastTotemSpells then
        local list = multiCastCache[slot]
        if list == nil then
            list = {}
            local ok, spells = pcall(function() return { GetMultiCastTotemSpells(slot) } end)
            if ok and spells then
                for _, id in ipairs(spells) do
                    local n = type(id) == "number" and C_Spell_GetSpellName(id)
                    if n then list[Norm(n)] = true end
                end
            end
            multiCastCache[slot] = list
        end
        if next(list) then return list[name] == true end
    end
    return true -- unknown: allow
end

local function IsCallSpell(spellId, name)
    if CALL_SPELL_IDS[spellId] then return CALL_SPELL_IDS[spellId] end
    for id, page in pairs(CALL_SPELL_IDS) do
        if C_Spell_GetSpellName(id) == name then return page end
    end
    if name and name:find("^Call of the ") then
        if name:find("Elements") then return 1 elseif name:find("Ancestors") then return 2 elseif name:find("Spirits") then return 3 end
    end
end

local function CallPageNames(page)
    local names = {}
    if not GetActionInfo then return names end
    for i = 1, 4 do
        local ok, actionType, id = pcall(GetActionInfo, 132 + (page - 1) * 4 + i)
        if ok and actionType == "spell" and type(id) == "number" and not MaxDps:issecretvalue(id) then
            local n = Norm(C_Spell_GetSpellName(id))
            if n then names[#names + 1] = n end
        end
    end
    return names
end

local function AddToSlot(slot, name)
    if not SlotAllows(slot, name) then return end
    slotNames[slot] = slotNames[slot] or {}
    slotNames[slot][name] = true
    knownTotemNames[name] = true
end

local function SetExact(slot, name)
    slotNames[slot] = { [name] = true }
    knownTotemNames[name] = true
end

local function NoteCast(name, now)
    recentCasts[#recentCasts + 1] = { name = name, t = now }
    for slot, stamp in pairs(slotStamp) do
        if now - stamp <= TOTEM_PAIR_WINDOW then AddToSlot(slot, name) end
    end
end

local function SlotCameUp(slot, now)
    local exact = ReadSlotName(slot)
    if exact then SetExact(slot, exact); slotStamp[slot] = nil; return end
    slotNames[slot] = {}
    slotStamp[slot] = now
    for i = #recentCasts, 1, -1 do
        local c = recentCasts[i]
        if now - c.t > TOTEM_PAIR_WINDOW then break end
        AddToSlot(slot, c.name)
    end
end

local function SeedTotemSlots()
    for slot = 1, MAX_TOTEM_SLOTS do
        if not SlotUp(slot) then
            slotNames[slot] = nil
        else
            local exact = ReadSlotName(slot)
            if exact then SetExact(slot, exact) end
        end
    end
    slotStamp = {}
end

local totemFrame = CreateFrame("Frame")
totemFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
totemFrame:RegisterEvent("PLAYER_TOTEM_UPDATE")
totemFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
totemFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
totemFrame:RegisterEvent("ACTIONBAR_SLOT_CHANGED")
totemFrame:SetScript("OnEvent", function(_, event, arg1, _, spellId)
    local now = GetTime()
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        if MaxDps:issecretvalue(spellId) then return end
        local name = spellId and C_Spell_GetSpellName(spellId)
        if not name then return end
        local page = IsCallSpell(spellId, name)
        if page then
            for _, n in ipairs(CallPageNames(page)) do NoteCast(n, now) end
        else
            NoteCast(Norm(name), now)
        end
        while #recentCasts > 0 and now - recentCasts[1].t > TOTEM_PAIR_WINDOW do
            table.remove(recentCasts, 1)
        end
    elseif event == "PLAYER_TOTEM_UPDATE" then
        local slot = arg1
        if MaxDps:issecretvalue(slot) or type(slot) ~= "number" then return end
        if SlotUp(slot) then
            SlotCameUp(slot, now)
        else
            slotNames[slot] = nil
            slotStamp[slot] = nil
        end
    elseif event == "ACTIONBAR_SLOT_CHANGED" then
        multiCastCache = {}
    else
        multiCastCache = {}
        SeedTotemSlots()
    end
end)

local function TotemActive(spellName)
    spellName = Norm(spellName)
    if not spellName then return nil end
    for slot = 1, MAX_TOTEM_SLOTS do
        local names = slotNames[slot]
        if names and names[spellName] then
            if SlotUp(slot) then return true end
            slotNames[slot] = nil
        end
    end
    if knownTotemNames[spellName] then return false end
    return nil
end

function MaxDps.IsTotemActive(spellID)
    return TotemActive(spellID and C_Spell_GetSpellName(spellID)) == true
end

function MaxDps.CacheSpells()

    local skillLineIndex = 1

    while true do
        local skillLineInfo = C_SpellBook.GetSpellBookSkillLineInfo(skillLineIndex)

        if not skillLineInfo then
            break
        end

        for slot = skillLineInfo.itemIndexOffset + 1,
                    skillLineInfo.itemIndexOffset + skillLineInfo.numSpellBookItems do

            local itemInfo = C_SpellBook.GetSpellBookItemInfo(
                slot,
                Enum.SpellBookSpellBank.Player
            )

            if itemInfo and itemInfo.spellID then
                local spellName = C_Spell_GetSpellName(itemInfo.spellID)

                if spellName then
                    spellBookCache[spellName] = spellBookCache[spellName] or {}
                    table.insert(spellBookCache[spellName], itemInfo.spellID)
                end
            end
        end

        skillLineIndex = skillLineIndex + 1
    end
    for id,duration in pairs(MaxDps.SHORT_BUFFS) do
        C_Spell.RequestLoadSpellData(id)
        local n = C_Spell_GetSpellName(id)
        if n then spellNameDuration[n] = duration end
    end

    local categories = GetCategoryEnum()
    for _, categoryName in ipairs(AURA_CATEGORY_NAMES) do
        local category = categories[categoryName]
        local cooldownIDs = category and SafeCategorySet(category)
        if cooldownIDs then
            for _, id in ipairs(cooldownIDs) do
                local ok, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, id)
                if ok and info and info.spellID then
                    local name = C_Spell_GetSpellName(info.spellID)
                    if name and not spellNameTrackedID[name] then
                        spellNameTrackedID[name] = info.spellID
                    end
                    if type(info.linkedSpellIDs) == "table" then
                        for _, linkedID in ipairs(info.linkedSpellIDs) do
                            local linkedName = type(linkedID) == "number" and C_Spell_GetSpellName(linkedID)
                            if linkedName and not spellNameTrackedID[linkedName] then
                                spellNameTrackedID[linkedName] = info.spellID
                            end
                        end
                    end
                end
            end
        end
    end
    for spellID, duration in pairs(MaxDps.DOTS) do
        local n = C_Spell_GetSpellName(spellID)
        if n then MaxDps.DOTSName[n] = duration end
    end
end

function MaxDps.GetDisplaySpellID(spellID)
    if not spellID or spellID <= 0 then return spellID end
    if not C_Spell_GetOverrideSpell then return spellID end

    local now = GetTime()
    if now ~= overrideCacheTime then
        wipe(overrideSpellCache)
        overrideCacheTime = now
    end
    local cached = overrideSpellCache[spellID]
    if cached ~= nil then
        return cached
    end

    local override = C_Spell_GetOverrideSpell(spellID)
    local result = spellID
    if override and override ~= 0 and override ~= spellID and not (IsPassiveID and IsPassiveID(override)) then
        result = override
    end
    result = PressedRank and PressedRank(result) or result
    overrideSpellCache[spellID] = result
    return result
end

local function Matches(entry, info)
    if type(info) ~= "table" then return false end
    local function hit(value)
        return type(value) == "number"
            and (value == entry.cast or value == entry.aura
                or MaxDps.GetDisplaySpellID(value) == MaxDps.GetDisplaySpellID(entry.aura))
    end
    if hit(info.spellID) or hit(info.overrideSpellID)
       or hit(info.overrideTooltipSpellID) or hit(info.linkedSpellID) then
        return true
    end
    local linkedSpellIDs = info.linkedSpellIDs
    if type(linkedSpellIDs) == "table" then
        for i = 1, #linkedSpellIDs do
            if hit(linkedSpellIDs[i]) then return true end
        end
    end
    return false
end

local function ResolveCooldownIDs(entry)
    if entry.cooldownIDs ~= nil then return entry.cooldownIDs end
    entry.cooldownIDs = {}

    local cooldownViewer = C_CooldownViewer
    if not (cooldownViewer and cooldownViewer.GetCooldownViewerCategorySet
            and cooldownViewer.GetCooldownViewerCooldownInfo) then
        return entry.cooldownIDs
    end

    for _, category in ipairs(GetAllCategoryValues()) do
        local cooldownIDs = SafeCategorySet(category)
        if cooldownIDs then
            for i = 1, #cooldownIDs do
                local cooldownID = cooldownIDs[i]
                local okInfo, info = pcall(cooldownViewer.GetCooldownViewerCooldownInfo, cooldownID)
                if okInfo and Matches(entry, info) and type(cooldownID) == "number"
                   and entry.cooldownIDs[cooldownID] == nil then
                    entry.cooldownIDs[cooldownID] = category
                end
            end
        end
    end

    return entry.cooldownIDs
end

local auraCategories
local function IsAuraCategory(category)
    if not auraCategories then
        local categories = GetCategoryEnum()
        auraCategories = {}
        for _, name in ipairs(AURA_CATEGORY_NAMES) do
            if categories[name] then auraCategories[categories[name]] = true end
        end
    end
    return auraCategories[category] == true
end

local BUFF_VIEWER_NAMES = { "BuffIconCooldownViewer", "BuffBarCooldownViewer" }

local function ViewerBuffActive(entry)
    local cooldownIDs = ResolveCooldownIDs(entry)
    if not next(cooldownIDs) then return nil end

    local sawFalse = false
    for i = 1, #BUFF_VIEWER_NAMES do
        local viewer = _G[BUFF_VIEWER_NAMES[i]]
        local pool = viewer and viewer.IsShown and viewer:IsShown() and viewer.itemFramePool
        if pool and pool.EnumerateActive then
            for item in pool:EnumerateActive() do
                local ok, cooldownID = pcall(item.GetCooldownID, item)
                if ok and type(cooldownID) == "number" and cooldownIDs[cooldownID]
                   and IsAuraCategory(cooldownIDs[cooldownID]) then
                    local active = item.isActive
                    if not MaxDps:issecretvalue(active) then
                        if active == true then return true end
                        if active == false then sawFalse = true end
                    end
                end
            end
        end
    end

    if sawFalse then return false end
    return nil
end

local trackedEntries = {}
local TRACKED_RESCAN = 5

local function S(name, fallback)
    if C_Spell and C_Spell.GetSpellInfo then
        local ok, info = pcall(C_Spell.GetSpellInfo, name)
        if ok and info and info.spellID then return info.spellID end
    end
    return fallback
end

MaxDps.watcherExpires = {}
MaxDps.watcherStacks = {}
local function makeWatcher()
    if not MaxDps.CooldownViewerWatcher then
        local watcherExpire = 0
        local watcher = CreateFrame("Frame")
        watcher:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        watcher:SetScript("OnEvent", function(_, _, _, _, spellId)
            if MaxDps:issecretvalue(spellId) then return end
            local origSpellName = C_Spell_GetSpellName(spellId)
            if origSpellName then
                watcherExpire = MaxDps.DOTS[spellId] and GetTime() + MaxDps.DOTS[spellId]
                or MaxDps.DOTSName[origSpellName] and GetTime() + MaxDps.DOTSName[origSpellName]
                or C_Spell.IsSpellHelpful(spellId) and  spellNameDuration[origSpellName] and GetTime() + spellNameDuration[origSpellName]
                or C_Spell.IsSpellHelpful(spellId) and GetTime() + 60
                or GetTime() + 9
                local targetGUID = not C_Secrets.ShouldUnitIdentityBeSecret("target") and UnitGUID("target")
                local UID
                if IsPlayerScoped(spellId) then
                    UID = "player"
                elseif targetGUID and not MaxDps:issecretvalue(targetGUID) then
                    UID = targetGUID
                else
                    UID = "target"
                end
                if not MaxDps:issecretvalue(UID) then
                    if not MaxDps.watcherExpires[UID] then
                        MaxDps.watcherExpires[UID] = {}
                    end
                    MaxDps.watcherExpires[UID][origSpellName] = watcherExpire
                    if MaxDps.DOTS[spellId] then
                        local now = GetTime()
                        local duration = MaxDps.DOTS[spellId]

                        MaxDps.watcherStacks[UID] = MaxDps.watcherStacks[UID] or {}

                        local dot = MaxDps.watcherStacks[UID][origSpellName]

                        if not dot or (now - dot.lastCast) > duration then
                            dot = {
                                lastCast = now,
                                count = 1
                            }
                            MaxDps.watcherStacks[UID][origSpellName] = dot
                        else
                            dot.count = dot.count + 1
                            dot.lastCast = now
                        end
                    end
                end

                for guid, spells in pairs(MaxDps.watcherExpires) do
                    for ID, Expire in pairs(spells) do
                        if not C_Spell.IsSpellHelpful(ID) then
                            if GetTime() - Expire > 60 then
                                MaxDps.watcherExpires[guid][ID] = nil
                            end
                        end
                    end
                end
            end
        end)
        if not MaxDps.CooldownViewerWatcher then
            MaxDps.CooldownViewerWatcher = watcher
        end
    end
end

function MaxDps.IsTrackedAuraActive(spellID)
    if not spellID then return nil end
    local origSpellName = C_Spell_GetSpellName(spellID)

    local spells = spellBookCache[origSpellName]
    local highestSpellRank = nil
    if spells and #spells > 0 then
        local lastSpellID = spells[#spells]
        highestSpellRank = lastSpellID
    end
    if highestSpellRank then
        spellID = highestSpellRank
    end
    if spellNameTrackedID and spellNameTrackedID[origSpellName] then
        spellID = spellNameTrackedID[origSpellName]
    end
    makeWatcher()
    --if spells and #spells > 0 then
    --    local highestSpellID = spells[1]
    --    for i = 2, #spells do
    --        if spells[i] > highestSpellID then
    --            highestSpellID = spells[i]
    --        end
    --    end
    --    spellID = highestSpellID
    --end

    local entry = trackedEntries[spellID]
    if not entry then
        entry = { cast = spellID, aura = spellID }
        trackedEntries[spellID] = entry
    end

    if entry.cooldownIDs and not next(entry.cooldownIDs)
       and GetTime() - (entry.resolvedAt or 0) > TRACKED_RESCAN then
        entry.cooldownIDs = nil
    end
    if entry.cooldownIDs == nil then entry.resolvedAt = GetTime() end
    local targetGUID = UnitGUID("target")
    local UID
    if IsPlayerScoped(spellID) then
        UID = "player"
    elseif targetGUID and not MaxDps:issecretvalue(targetGUID) then
        UID = targetGUID
    else
        UID = "target"
    end

    local enabled = GetCVar("cooldownViewerEnabled")
    local viewerBuff = ViewerBuffActive(entry)
    if enabled == "1" and viewerBuff then
        return viewerBuff
    else
        return viewerBuff or (MaxDps.watcherExpires[UID] and MaxDps.watcherExpires[UID][origSpellName] and GetTime() < MaxDps.watcherExpires[UID][origSpellName])
    end
end

local scratchCooldown
local function DurationObjectActive(durObj)
    if durObj == nil then return false end
    if not scratchCooldown then
        local holder = CreateFrame("Frame", nil, UIParent)
        holder:Hide()
        scratchCooldown = CreateFrame("Cooldown", nil, holder, "CooldownFrameTemplate")
    end
    if not scratchCooldown.SetCooldownFromDurationObject then return false end
    scratchCooldown:SetCooldownFromDurationObject(durObj)
    local shown = scratchCooldown:IsShown()
    scratchCooldown:SetCooldown(0, 0)
    return shown and true or false
end

function MaxDps.IsDurationObjectActive(durObj)
    return DurationObjectActive(durObj)
end

function MaxDps.IsSpellOnCooldown(spellID, ignoregcd)
    local origSpellName = C_Spell_GetSpellName(spellID)
    local spells = spellBookCache[origSpellName]
    if not spells or #spells == 0 then return true end
    local lastSpellID = spells[#spells]
    if lastSpellID then
        spellID = lastSpellID
    end
    if not (spellID and C_Spell and C_Spell.GetSpellCooldownDuration) then return false end
    if not (spellID and C_Spell and C_Spell.IsSpellUsable and C_Spell.IsSpellUsable(spellID)) then return true end
    --if not (spellID and C_SpellBook and C_SpellBook.IsSpellKnown and C_SpellBook.IsSpellKnown(spellID)) then return true end
    local ok, dur = pcall(C_Spell.GetSpellCooldownDuration, spellID, ignoregcd)
    return ok and DurationObjectActive(dur) or false
end

local clearAuraTableFrame
if MaxDps:IsForeverWow() then
    if not clearAuraTableFrame then
        clearAuraTableFrame = CreateFrame("Frame")
    end
    clearAuraTableFrame:SetScript("OnEvent", function(self, event, unitTarget, updateInfo)
        MaxDps.watcherExpires = {}
    end)
    clearAuraTableFrame:RegisterEvent("PLAYER_DEAD")
end

function MaxDps.Power(resource, isPercent)
    if resource == "mana" then
        resource = "Mana"
    end
    if resource == "energy" then
        resource = "Energy"
    end
    if resource == "rage" then
        resource = "Rage"
    end
    if resource == "combo_points" then
        resource = "ComboPoints"
    end
    local powerTypes = Enum and Enum.PowerType
    local powerType = powerTypes and powerTypes[resource]
    local current = UnitPower("player", powerType)
    if not MaxDps:issecretvalue(current) then
        if not isPercent then return current end
        local maximum = UnitPowerMax("player", powerType)
        return maximum > 0 and current / maximum * 100 or 0
    else
        if resource == "Mana" or resource == "Energy" or resource == "rage" then
            return math.huge
        end
        if resource ~= "ComboPoints" then
            return 1
        end
    end
end

function MaxDps.Stacks(_unit, spellID, filter)
    local targetGUID = UnitGUID("target")
    local UID
    if IsPlayerScoped(spellID) then
        UID = "player"
    elseif targetGUID and not MaxDps:issecretvalue(targetGUID) then
        UID = targetGUID
    else
        UID = "target"
    end
    local spellName = C_Spell_GetSpellName(spellID)

    local tracked =
        UID and
        spellName and
        MaxDps.watcherStacks[UID] and
        MaxDps.watcherStacks[UID][spellName]

    if tracked then
        return tracked.count
    end

    -- Fallback to aura-based detection
    return MaxDps.IsTrackedAuraActive(spellID) and 1 or 0
end

function MaxDps.Near(yards)
    if not UnitExists("target") then return false end
    local rangeCheck = LibStub and LibStub("LibRangeCheck-3.0", true)
    if rangeCheck then
        local minimum, maximum = rangeCheck:GetRange("target")
        return maximum ~= nil and maximum <= yards
    end
    return yards == 10 and CheckInteractDistance("target", 3) or false
end

function MaxDps.Starved()
    local insufficientPower
    local _, _, classId = UnitClass("player") -- "Mage", "MAGE", 8
    if not MaxDps:issecretvalue(classId) then
        if classId == 1 then -- Warrior
            MaxDps.checkStarvedSpell = 100 --  Charge
        end
        if classId == 2 then -- Paladin
            MaxDps.checkStarvedSpell = 639 --  Holy Light
        end
        if classId == 3 then -- Hunter
            MaxDps.checkStarvedSpell = 2973 --  Raptor Strike
        end
        if classId == 4 then
            MaxDps.checkStarvedSpell = 1752 --  Sinister Strike
        end
        if classId == 5 then -- Priest
            MaxDps.checkStarvedSpell = 585 --  Smite
        end
        if classId == 7 then -- Shaman
            MaxDps.checkStarvedSpell = 403 --  Lightning Bolt
        end
        if classId == 8 then -- Mage
            MaxDps.checkStarvedSpell = 116 --  Frostbolt
        end
        if classId == 9 then -- Warlock
            MaxDps.checkStarvedSpell = 686 --  Shadow Bolt
        end
        if classId == 11 then -- Druid
            MaxDps.checkStarvedSpell = 5176 --  Wrath
        end
    end
    if MaxDps.checkStarvedSpell then
        _, insufficientPower = C_Spell.IsSpellUsable(MaxDps.checkStarvedSpell)
        if insufficientPower then
            return true
        end
    end
    return false
end
