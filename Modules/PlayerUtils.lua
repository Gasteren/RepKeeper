-- Modules/PlayerUtils.lua
-- Helpers for resolving player identities from various WoW APIs and formatting
-- them consistently.

local addonName, ns = ...
local C = ns.Constants

local PlayerUtils = {}
ns.PlayerUtils = PlayerUtils

function PlayerUtils:Initialize()
    self.loggedIn = true
end

-- WoW Forever has first and last names ("Frost Paladin", regional unique names).
-- Its UnitName returns the two parts as name and realm, so a player met in a
-- group is saved as name "Frost", realm "Paladin", while chat gives
-- "Frost Paladin" with the server's realm.
local twoPart
function PlayerUtils:TwoPartNames()
    if twoPart ~= nil then return twoPart end
    local f = RegionalUniqueNamesEnabled
    if type(f) ~= "function" then
        twoPart = false
        return false
    end
    local ok, on = pcall(f)
    on = ok and on == true
    if on or self.loggedIn then twoPart = on end
    return on
end

local function realmKey(realm)
    return (tostring(realm or ""):gsub("%s", ""):lower())
end

function PlayerUtils:IsOwnRealm(realm)
    local own = GetNormalizedRealmName and GetNormalizedRealmName() or GetRealmName()
    return own ~= nil and realmKey(own) == realmKey(realm)
end

-- The character's own name, without a realm. On WoW Forever a name saved as
-- name + surname-as-realm comes back as "First Surname"; the second return
-- value says the realm field held the surname.
function PlayerUtils:BaseName(rec)
    local name = rec.name or "?"
    if self:TwoPartNames() and not name:find(" ", 1, true)
       and rec.realm and rec.realm ~= "" and not self:IsOwnRealm(rec.realm) then
        return name .. " " .. rec.realm, true
    end
    return name, false
end

-- What to whisper: "First Surname" on WoW Forever, Name-Realm elsewhere.
function PlayerUtils:WhisperTarget(rec)
    if not rec or not rec.name then return nil end
    if self:TwoPartNames() then
        return (self:BaseName(rec))
    end
    if rec.realm and rec.realm ~= "" then
        return rec.name .. "-" .. rec.realm
    end
    return rec.name
end

-- A name typed in by the player, made ready for Database:GetOrCreatePlayer.
-- On WoW Forever "First Last" (or "First Last-Realm") is saved like the game's
-- units give it (name First, realm Last), so tooltips and group checks find it.
function PlayerUtils:TypedName(text)
    text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if self:TwoPartNames() then
        local first, last = text:match("^([^%s%-]+)[%s%-]+([^%s%-]+)")
        if first then
            return first .. "-" .. last
        end
    end
    return text
end

-- Resolve a unit token (e.g. "target", "party2", "raid1") into a normalized key.
-- Returns key, name, realm, or nil if unit doesn't exist or isn't a player.
function PlayerUtils:KeyFromUnit(unit)
    if not unit or not UnitExists(unit) or not UnitIsPlayer(unit) then return nil end
    local name, realm = UnitName(unit)
    if not name then return nil end

    -- In 12.1, both `name` and `realm` from UnitName can come back as WoW
    -- "secret" strings for certain unit kinds (some delve followers,
    -- restricted cross-realm units, etc). Even reading the length of a
    -- secret string taints us. Wrap every content read in pcall so we
    -- bail cleanly on secret data instead of poisoning execution.
    local ok, realmLen = pcall(function() return type(realm) == "string" and #realm or 0 end)
    if not ok then return nil end

    if not realm or realmLen == 0 then
        realm = GetNormalizedRealmName and GetNormalizedRealmName() or GetRealmName()
    end
    if not realm then return nil end

    -- gsub/lower are also content reads. Same protection.
    local ok2, cleaned = pcall(function() return realm:gsub("%s", "") end)
    if not ok2 then return nil end
    realm = cleaned

    local ok3, key = pcall(function() return name:lower() .. "-" .. realm:lower() end)
    if not ok3 then return nil end
    return key, name, realm
end

-- Resolve from a chat sender string, which can be "Name" or "Name-Realm". Nil for a sender the game keeps from addons
-- (a secret value, like who whispered during a chat lockdown): comparing or reading one is an error.
function PlayerUtils:KeyFromSender(sender)
    if not sender or (issecretvalue and issecretvalue(sender)) or sender == "" then return nil end
    if not sender:find("-") then
        local realm = GetNormalizedRealmName and GetNormalizedRealmName() or GetRealmName()
        if not realm then return nil end
        sender = sender .. "-" .. realm:gsub("%s", "")
    end
    return ns.Database:NormalizeKey(sender)
end

-- Color player name by class (returns a colorized string)
function PlayerUtils:ColorizeByClass(name, classFile)
    if not classFile or not RAID_CLASS_COLORS or not RAID_CLASS_COLORS[classFile] then
        return name
    end
    local c = RAID_CLASS_COLORS[classFile]
    return string.format("|cff%02x%02x%02x%s|r",
        math.floor(c.r * 255), math.floor(c.g * 255), math.floor(c.b * 255), name)
end

function PlayerUtils:RepColor(level)
    local c = C.REP_COLORS[level] or C.REP_COLORS[0]
    return c.r, c.g, c.b
end

-- Format a timestamp as a relative phrase ("today", "yesterday", "3d ago",
-- "2w ago", "5mo ago", "2y ago"). For values older than a year we round to
-- whole years. Returns "never" for nil/zero timestamps.
function PlayerUtils:RelativeTime(ts)
    if not ts or ts == 0 then return "never" end
    local now = time()
    local diff = now - ts
    if diff < 0 then diff = 0 end

    -- Same calendar day?
    local today = date("*t", now)
    local then_ = date("*t", ts)
    if today.year == then_.year and today.yday == then_.yday then
        return "today"
    end
    -- Yesterday?
    local yest = date("*t", now - 86400)
    if yest.year == then_.year and yest.yday == then_.yday then
        return "yesterday"
    end

    if diff < 7 * 86400 then
        return math.floor(diff / 86400) .. "d ago"
    elseif diff < 30 * 86400 then
        return math.floor(diff / (7 * 86400)) .. "w ago"
    elseif diff < 365 * 86400 then
        return math.floor(diff / (30 * 86400)) .. "mo ago"
    end
    return math.floor(diff / (365 * 86400)) .. "y ago"
end

function PlayerUtils:RepColorHex(level)
    local r, g, b = self:RepColor(level)
    return string.format("ff%02x%02x%02x",
        math.floor(r * 255), math.floor(g * 255), math.floor(b * 255))
end

-- "2 days ago" style relative time
function PlayerUtils:RelativeTime(epoch)
    if not epoch or epoch == 0 then return ns.L["never"] end
    local diff = time() - epoch
    if diff < 60 then return ns.L["just now"] end
    if diff < 3600 then return string.format(ns.L["%d minute(s) ago"], math.floor(diff / 60)) end
    if diff < 86400 then return string.format(ns.L["%d hour(s) ago"], math.floor(diff / 3600)) end
    if diff < 86400 * 30 then return string.format(ns.L["%d day(s) ago"], math.floor(diff / 86400)) end
    if diff < 86400 * 365 then return string.format(ns.L["%d month(s) ago"], math.floor(diff / (86400 * 30))) end
    return string.format(ns.L["%d year(s) ago"], math.floor(diff / (86400 * 365)))
end

-- For streamer mode: anonymize a name by hashing to "Player###"
function PlayerUtils:Anonymize(rec)
    if not rec then return "?" end
    -- Stable hash from normalizedKey so the same player always gets the same alias
    local hash = 0
    for i = 1, #rec.normalizedKey do
        hash = (hash * 31 + rec.normalizedKey:byte(i)) % 9999
    end
    return "Player" .. string.format("%04d", hash)
end

-- Decide whether to hide realm suffixes in the UI. Auto-detects the client
-- and lets the user override.
--
-- Client detection uses WOW_PROJECT_ID. On retail mainline the realm is
-- meaningful (users transfer between them, cross-realm groups etc). On
-- every other project (Classic, Wrath, Cata, and by extension private
-- servers running those clients like Forever WoW) the realm shown by
-- UnitName/CHAT_MSG_* is a backend-only fake string that never appears in
-- game, so we hide it by default.
--
-- The setting accepts three values:
--   "auto"        - follow client detection (default)
--   true          - always hide realms
--   false         - always show realms
function PlayerUtils:ShouldHideRealms()
    local pref = ns.db.global.settings.hideRealms
    if pref == true then return true end
    if pref == false then return false end
    -- "auto" (or anything unexpected): follow client. Realms are only server
    -- names where characters have first and last names (WoW Forever).
    if self:TwoPartNames() then
        return true
    end
    if WOW_PROJECT_ID and WOW_PROJECT_MAINLINE
       and WOW_PROJECT_ID ~= WOW_PROJECT_MAINLINE then
        return true
    end
    return false
end

function PlayerUtils:DisplayName(rec, opts)
    if not rec then return "?" end
    opts = opts or {}
    if ns.db.global.settings.streamerMode and not opts.bypassStreamer then
        return self:Anonymize(rec)
    end
    local name, surnamed = self:BaseName(rec)
    if opts.colorize and rec.class then
        name = self:ColorizeByClass(name, rec.class)
    end
    if opts.includeRealm ~= false and not surnamed and not self:ShouldHideRealms()
       and rec.realm and rec.realm ~= "" then
        name = name .. "|cff888888-" .. rec.realm .. "|r"
    end
    return name
end

-- Plain text (no color codes) name for chat prints and log messages.
function PlayerUtils:DisplayNamePlain(rec)
    if not rec then return "?" end
    local name, surnamed = self:BaseName(rec)
    if surnamed or self:ShouldHideRealms() or not rec.realm or rec.realm == "" then
        return name
    end
    return name .. "-" .. rec.realm
end
