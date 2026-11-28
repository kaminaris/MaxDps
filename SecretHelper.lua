local addonName, MaxDps = ...

local GetTime = GetTime
local ipairs = ipairs
local pcall = pcall
local C_Spell_GetOverrideSpell          = C_Spell and C_Spell.GetOverrideSpell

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
    8075,
    8835,
    3599,
    8190,
}

local function IsPlayerScoped(spellID)
    if not spellID then return false end
    if C_Spell.IsSpellHelpful(spellID) then return true end
    local name = C_Spell.GetSpellName(spellID)
    if not name then return false end
    for i = 1, #PLAYER_SCOPED_IDS do
        if C_Spell.GetSpellName(PLAYER_SCOPED_IDS[i]) == name then return true end
    end
    return false
end

local MAX_TOTEM_SLOTS = MAX_TOTEMS or 4
local TOTEM_PAIR_WINDOW = 0.2

local totemSlotSpell = {}
local knownTotemNames = {}
local pendingSlots = {}
local lastCastName, lastCastTime = nil, 0

local function TotemSlotUp(slot)
    if not GetTotemDuration then return false end
    local ok, dur = pcall(GetTotemDuration, slot)
    if not ok then return false end
    if MaxDps:issecretvalue(dur) then return true end
    return dur ~= nil
end

local function AssignSlot(slot, name)
    totemSlotSpell[slot] = name
    knownTotemNames[name] = true
end

local function SeedTotemSlots()
    if not GetTotemInfo then return end
    for slot = 1, MAX_TOTEM_SLOTS do
        if not TotemSlotUp(slot) then
            totemSlotSpell[slot] = nil
        elseif not totemSlotSpell[slot] then
            local ok, _, totemName = pcall(GetTotemInfo, slot)
            if ok and type(totemName) == "string" and not MaxDps:issecretvalue(totemName)
               and totemName ~= "" then
                AssignSlot(slot, (totemName:gsub("%s+[IVXLC]+$", "")))
            end
        end
    end
end

local totemFrame = CreateFrame("Frame")
totemFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
totemFrame:RegisterEvent("PLAYER_TOTEM_UPDATE")
totemFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
totemFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
totemFrame:SetScript("OnEvent", function(_, event, arg1, _, spellId)
    local now = GetTime()
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        if MaxDps:issecretvalue(spellId) then return end
        local name = spellId and C_Spell.GetSpellName(spellId)
        if not name then return end
        lastCastName, lastCastTime = name, now
        for slot, filledAt in pairs(pendingSlots) do
            if now - filledAt <= TOTEM_PAIR_WINDOW then
                AssignSlot(slot, name)
            end
            pendingSlots[slot] = nil
        end
    elseif event == "PLAYER_TOTEM_UPDATE" then
        local slot = arg1
        if MaxDps:issecretvalue(slot) or type(slot) ~= "number" then return end
        if TotemSlotUp(slot) then
            if lastCastName and now - lastCastTime <= TOTEM_PAIR_WINDOW then
                AssignSlot(slot, lastCastName)
            else
                pendingSlots[slot] = now
            end
        else
            totemSlotSpell[slot] = nil
            pendingSlots[slot] = nil
        end
    else
        SeedTotemSlots()
    end
end)

local function TotemActive(spellName)
    if not spellName then return nil end
    for slot = 1, MAX_TOTEM_SLOTS do
        if totemSlotSpell[slot] == spellName then
            if TotemSlotUp(slot) then return true end
            totemSlotSpell[slot] = nil
        end
    end
    if knownTotemNames[spellName] then return false end
    return nil
end

function MaxDps.IsTotemActive(spellID)
    return TotemActive(spellID and C_Spell.GetSpellName(spellID)) == true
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
                local spellName = C_Spell.GetSpellName(itemInfo.spellID)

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
        spellNameDuration[C_Spell.GetSpellName(id)] = duration
    end

    local categories = GetCategoryEnum()
    for _, categoryName in ipairs(AURA_CATEGORY_NAMES) do
        local category = categories[categoryName]
        local cooldownIDs = category and SafeCategorySet(category)
        if cooldownIDs then
            for _, id in ipairs(cooldownIDs) do
                local ok, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, id)
                if ok and info and info.spellID then
                    local name = C_Spell.GetSpellName(info.spellID)
                    if name and not spellNameTrackedID[name] then
                        spellNameTrackedID[name] = info.spellID
                    end
                    if type(info.linkedSpellIDs) == "table" then
                        for _, linkedID in ipairs(info.linkedSpellIDs) do
                            local linkedName = type(linkedID) == "number" and C_Spell.GetSpellName(linkedID)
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
        MaxDps.DOTSName[C_Spell.GetSpellName(spellID)] = duration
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
            local origSpellName = C_Spell.GetSpellName(spellId)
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
    local origSpellName = C_Spell.GetSpellName(spellID)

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
        return viewerBuff or (not IsInInstance() and MaxDps.watcherExpires[UID] and MaxDps.watcherExpires[UID][origSpellName] and GetTime() < MaxDps.watcherExpires[UID][origSpellName])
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
    local origSpellName = C_Spell.GetSpellName(spellID)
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
    local spellName = C_Spell.GetSpellName(spellID)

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
