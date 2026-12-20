local HL = HelloLog
local Gathering = {}
HL.Gathering = Gathering

-- Bare GetSpellInfo is a CVar-gated deprecation shim since 1.15.9.
local GetSpellName = (C_Spell and C_Spell.GetSpellName)
    or function(id) return (GetSpellInfo(id)) end

-- Rank 1 profession spells. Gathering casts share their (localized) name
-- across ranks, so we match on name rather than on a list of spell IDs.
local KIND_BY_SPELL = {
    [2575] = "mining", -- Mining
    [2366] = "herb",   -- Herb Gathering
    [8613] = "skin",   -- Skinning
}

-- Skinning loots the corpse; mining and herbs loot a game object.
local function isSourceGUID(guid, kind)
    if kind == "skin" then return guid:match("^Creature%-") ~= nil end
    return guid:match("^GameObject%-") ~= nil
end

local kindByName
local function gatherKind(spellID)
    if KIND_BY_SPELL[spellID] then return KIND_BY_SPELL[spellID] end
    if not kindByName then
        kindByName = {}
        for id, kind in pairs(KIND_BY_SPELL) do
            local name = GetSpellName(id)
            if name then kindByName[name] = kind end
        end
    end
    local name = GetSpellName(spellID)
    return name and kindByName[name]
end

-- Cast sent at a node: { castGUID, node, kind }
local pendingCast
-- Node whose loot window is open (or about to open): { node, kind, token }
local activeNode
local activeToken = 0

local function clearActiveLater(token, delay)
    local function clear()
        if activeNode and activeNode.token == token then activeNode = nil end
    end
    if C_Timer and C_Timer.After then
        C_Timer.After(delay, clear)
    else
        clear()
    end
end

-- Node spawns already counted, keyed by GameObject GUID. A rich vein
-- takes several casts but keeps one GUID, so this separates "nodes" from
-- "casts". Kept in memory only: a /reload mid-vein can count it twice.
local seenNodes = {}

local function nodeEntry(node, kind)
    if not HL.Session:IsRecording() then return nil end
    local sess = HL.Session:Current()
    if not sess then return nil end
    sess.perNode = sess.perNode or {}
    local per = sess.perNode[node]
    if not per then
        per = { items = {}, gathers = 0, nodes = 0, kind = kind }
        sess.perNode[node] = per
    end
    return per
end

local function recordGather(node, kind)
    local per = nodeEntry(node, kind)
    if not per then return end
    per.gathers = (per.gathers or 0) + 1
    HL.UI:Refresh()
end

-- GUID of the node or corpse whose loot window is open, if any.
local function lootSourceObject(kind)
    if not GetLootSourceInfo or not GetNumLootItems then return nil end
    for slot = 1, GetNumLootItems() do
        local guid = GetLootSourceInfo(slot)
        if guid and isSourceGUID(guid, kind) then return guid end
    end
    return nil
end

local function recordNodeSpawn()
    local cast = activeNode or pendingCast
    if not cast then return end
    local guid = lootSourceObject(cast.kind)
    if not guid or seenNodes[guid] then return end
    local per = nodeEntry(cast.node, cast.kind)
    if not per then return end
    seenNodes[guid] = true
    per.nodes = (per.nodes or 0) + 1
    HL.UI:Refresh()
end

-- Distinct nodes for one perNode entry. Entries recorded before node
-- GUIDs were tracked only have casts, so fall back to those.
function Gathering:NodeCount(per)
    if per.nodes and per.nodes > 0 then return per.nodes end
    return per.gathers or 0
end

-- Name of the node whose loot is being received, if any. Loot uses this
-- to attribute CHAT_MSG_LOOT items to the node instead of a mob.
function Gathering:ActiveNode()
    return activeNode and activeNode.node
end

-- Mining and herb nodes; skinned corpses are counted by TotalSkins.
function Gathering:TotalNodes(sess)
    local n = 0
    for _, per in pairs(sess and sess.perNode or {}) do
        if per.kind ~= "skin" then n = n + Gathering:NodeCount(per) end
    end
    return n
end

function Gathering:TotalSkins(sess)
    local n = 0
    for _, per in pairs(sess and sess.perNode or {}) do
        if per.kind == "skin" then n = n + Gathering:NodeCount(per) end
    end
    return n
end

-- Copper value of a perNode entry's items: AH price where Auctionator
-- knows it, vendor price otherwise.
function Gathering:SourceValue(sess, per)
    local total = 0
    for itemID, count in pairs(per.items or {}) do
        local bucket = sess.items and sess.items[itemID]
        if bucket and count > 0 then
            local price = HL.Loot:AHPrice(bucket) or HL.Loot:SellPrice(bucket)
            if price then total = total + price * count end
        end
    end
    return total
end

function Gathering:TotalValue(sess)
    local total = 0
    for _, per in pairs(sess and sess.perNode or {}) do
        total = total + self:SourceValue(sess, per)
    end
    return total
end

function Gathering:Init()
    HL:RegisterEvent("UNIT_SPELLCAST_SENT", function(unit, target, castGUID, spellID)
        if unit ~= "player" then return end
        local kind = gatherKind(spellID)
        if not kind or not target or target == "" then
            pendingCast = nil
            return
        end
        pendingCast = { castGUID = castGUID, node = target, kind = kind }
    end)

    HL:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED", function(unit, castGUID)
        if unit ~= "player" or not pendingCast then return end
        if pendingCast.castGUID ~= castGUID then return end
        local cast = pendingCast
        pendingCast = nil
        recordGather(cast.node, cast.kind)
        activeToken = activeToken + 1
        activeNode = { node = cast.node, kind = cast.kind, token = activeToken }
        -- Safety net in case no loot window follows (e.g. bags full).
        clearActiveLater(activeToken, 10)
    end)

    local function clearPending(unit, castGUID)
        if unit ~= "player" or not pendingCast then return end
        if pendingCast.castGUID == castGUID then pendingCast = nil end
    end
    HL:RegisterEvent("UNIT_SPELLCAST_FAILED",      clearPending)
    HL:RegisterEvent("UNIT_SPELLCAST_INTERRUPTED", clearPending)

    -- Order against UNIT_SPELLCAST_SUCCEEDED isn't guaranteed, so this
    -- accepts either the pending or the succeeded cast. Both events may
    -- fire for one window; the GUID set keeps that from double counting.
    HL:RegisterEvent("LOOT_READY",  recordNodeSpawn)
    HL:RegisterEvent("LOOT_OPENED", recordNodeSpawn)

    -- Loot chat lines can trail LOOT_CLOSED slightly with auto-loot, so
    -- keep the node attached for a moment after the window closes.
    HL:RegisterEvent("LOOT_CLOSED", function()
        if activeNode then clearActiveLater(activeNode.token, 1) end
    end)
end
