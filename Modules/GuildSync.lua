-- Modules/GuildSync.lua
-- Shares players with guildmates who use RepKeeper too: your blacklist, and if you choose, the players you rated
-- Positive and your notes. Off until you turn it on.
--
-- How guildmates talk (addon messages through AceComm):
--   HELLO    to the guild when you log in, every 10 minutes, and soon after a player you share changes: how far your
--            shared list has come (latest). The first one after logging in (hi) gets a HELLO back from everyone, so
--            both sides catch up at once.
--   REQUEST  whispered to a guildmate you trust whose list changed since RepKeeper last read it.
--   DELTA    whispered back to any guildmate who asks: the players you share that changed since then, the tags of
--            your own they use, and upto, where the next REQUEST starts.
-- A player you share changes when what guildmates get of them changes (rating, tags, the note when you share notes),
-- or when they start being shared: each change gets the next number of your account's count (seq). Seeing a player
-- again doesn't count. The count never falls behind your clock (seconds x 1000): after a crash, when the saved data
-- goes back, new changes still get higher numbers than guildmates have read. A guildmate's list is read per account
-- (id), whichever of their characters sends it.
-- What a guildmate shares waits in Options > Guild sync until you accept it (Ask me first), or is added at once (Add it
-- right away). Nothing is ever taken off your list: a rating only changes to a worse one, tags are added, a note only
-- fills an empty one. What waits, and how far each guildmate's list was read, is saved: what you declined or already
-- have doesn't come back. Messages are only taken from members of your guild (the guild roster), and none are sent in
-- instances, where the game doesn't let addons talk to other players.

local addonName, ns = ...
local C = ns.Constants

local GuildSync = {}
ns.GuildSync = GuildSync

local Addon = ns.Addon
local AceSerializer = LibStub("AceSerializer-3.0")
local LibDeflate = LibStub("LibDeflate")

local PROTO = C.PROTOCOL_VERSION
local PREFIX = C.COMM_PREFIX
local format = string.format

local MSG = {
    HELLO = "H",   -- { id, latest, hi }
    REQUEST = "R", -- { since }
    DELTA = "D",   -- { id, upto, players = { { name, realm, reputation, tags = { tagID }, notes } },
                   --   tags = { [tagID] = { name, tier } } }
}

local HEARTBEAT = 600   -- seconds between HELLOs
local CHANGE_DELAY = 10 -- the HELLO after a shared player changes (more changes meanwhile: still one HELLO)
local LOCKED_RETRY = 30 -- in an instance a HELLO waits: whether you are out is looked at this often
local ASK_AGAIN = 30    -- seconds before a guildmate is asked again while their answer is on its way
local PEER_WINDOW, PEER_MAX = 60, 30 -- at most this many messages a minute from one guildmate
local NAME_MAX, NOTE_MAX, TAG_MAX, ID_MAX = 64, 1000, 40, 40

-- What waits for you: [playerKey][guildmate] = { key, name, realm, reputation, tags, tagDefs, notes, receivedAt }.
-- The saved table once RepKeeper has started.
GuildSync.pendingSuggestions = {}

-- Saved: pending (above), seen ([account id] = { upto }: how far a guildmate's list was read) and me
-- ({ id, seq, stamps = { [playerKey] = { sig, at } } }: your shared players and the number of their last change).
local function saved()
    return ns.db.global.guildSync
end

local function chatLocked()
    return C_ChatInfo and C_ChatInfo.InChatMessagingLockdown and C_ChatInfo.InChatMessagingLockdown() == true
end

-- ==========================================================================
-- Guildmates: who they are, and their rank
-- ==========================================================================

-- A guildmate's name as RepKeeper compares it: the game's chat form (no realm for players from yours), in lower case.
-- On WoW Forever only the first and last name, whatever is between them: chat takes "First Last" and "First-Last".
local function nameKey(name)
    if type(name) ~= "string" or name == "" then return nil end
    name = Ambiguate(name, "none"):lower()
    if ns.PlayerUtils:TwoPartNames() then
        local first, last = name:match("^([^%s%-]+)[%s%-]+([^%s%-]+)")
        if first then
            return first .. " " .. last
        end
    end
    return (name:gsub("%s", ""))
end

local roster = {}  -- the guild roster as RepKeeper last read it: [nameKey] = rank (0 is the Guild Master)
local mine = {}    -- your own name: the game sends your guild messages back to you
local waiting = {} -- messages from someone the roster didn't have, looked at again when it comes
local retrying = false

-- The game sends the roster when asked, then GUILD_ROSTER_UPDATE (and on its own when the guild changes).
local function requestRoster()
    if IsInGuild() and C_GuildInfo and C_GuildInfo.GuildRoster then
        C_GuildInfo.GuildRoster()
    end
end

local function readRoster()
    wipe(roster)
    local me = UnitGUID("player")
    for i = 1, GetNumGuildMembers() or 0 do
        local name, _, rank, _, _, _, _, _, _, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
        local key = nameKey(name)
        if key and type(rank) == "number" then
            roster[key] = rank
            if guid ~= nil and guid == me then
                mine[key] = true
            end
        end
    end
end

local function rememberMe()
    local name, last = UnitName("player")
    if last and last ~= "" and ns.PlayerUtils:TwoPartNames() then
        name = name .. " " .. last
    end
    local key = nameKey(name)
    if key then
        mine[key] = true
    end
end

-- A guildmate who just joined, or the roster hadn't come yet: it is asked for, and the message looked at again then.
local function placeLater(prefix, data, channel, sender)
    if #waiting >= 30 then return end
    waiting[#waiting + 1] = { prefix, data, channel, sender }
    requestRoster()
    -- The game answers one roster request every 10 seconds: in case this one came too soon, once more after that.
    if not retrying then
        retrying = true
        C_Timer.After(11, function()
            retrying = false
            if #waiting > 0 then
                requestRoster()
            end
        end)
    end
end

local frame = CreateFrame("Frame")
frame:SetScript("OnEvent", function()
    readRoster()
    local list = waiting
    waiting = {}
    for _, m in ipairs(list) do
        -- Still not in the roster: not in your guild, and never answered.
        if roster[nameKey(m[4])] then
            GuildSync:OnCommReceived(m[1], m[2], m[3], m[4])
        end
    end
end)

-- ==========================================================================
-- What you share
-- ==========================================================================

local function shares(rec)
    local s, rep = ns.S, rec.reputation or 0
    return (rep <= C.REP.BLACKLIST and s.guildSyncShareBlacklist) or (rep >= C.REP.POSITIVE and s.guildSyncShareFavorites)
        or false
end

-- A player's tags that RepKeeper knows, in order.
local function tagsOf(rec)
    local ids = {}
    for id in pairs(rec.tags or {}) do
        if ns.Database:GetTagDef(id) then
            ids[#ids + 1] = id
        end
    end
    table.sort(ids)
    return ids
end

-- What guildmates get of a player, as a number (djb2): when it differs, the player changed for them.
local function signature(rec, notes)
    local text = ((rec.reputation or 0) <= C.REP.BLACKLIST and "b" or "p") .. "|" .. table.concat(tagsOf(rec), ",")
        .. "|" .. (notes and rec.notes or "")
    local h = 5381
    for i = 1, #text do
        h = (h * 33 + text:byte(i)) % 4294967296
    end
    return h
end

-- Brings your shared players' stamps up to date: a player new to the list, or changed, gets the next number. Returns
-- the stamps and the latest number.
local function stamp()
    local me = saved().me
    local notes = ns.S.guildSyncShareNotes
    local old, fresh = me.stamps or {}, {}
    for key, rec in pairs(ns.db.global.players) do
        if shares(rec) then
            local sig = signature(rec, notes)
            local was = old[key]
            if was and was.sig == sig then
                fresh[key] = was
            else
                me.seq = math.max((me.seq or 0) + 1, time() * 1000)
                fresh[key] = { sig = sig, at = me.seq }
            end
        end
    end
    me.stamps = fresh
    return fresh, me.seq or 0
end

-- The players you share that changed after `since`, the tags of your own they use, and the latest number.
function GuildSync:CollectDeltas(since)
    local stamps, latest = stamp()
    local notes = ns.S.guildSyncShareNotes
    local players, tags = {}, {}
    for key, st in pairs(stamps) do
        local rec = ns.db.global.players[key]
        if st.at > (since or 0) and rec.name and rec.realm then
            local ids = tagsOf(rec)
            for _, id in ipairs(ids) do
                local def = C.BUILTIN_TAGS[id] == nil and ns.Database:GetTagDef(id)
                if def then
                    tags[id] = { name = def.name, tier = def.tier or (def.negative and "negative" or "neutral") }
                end
            end
            players[#players + 1] = {
                name = rec.name,
                realm = rec.realm,
                reputation = (rec.reputation or 0) <= C.REP.BLACKLIST and C.REP.BLACKLIST or C.REP.POSITIVE,
                tags = ids,
                notes = notes and rec.notes ~= "" and rec.notes or nil,
            }
        end
    end
    return players, tags, latest
end

-- ==========================================================================
-- Wire encoding
-- ==========================================================================

function GuildSync:Encode(msgType, payload)
    local envelope = { v = PROTO, t = msgType, p = payload, ts = time() }
    local serialized = AceSerializer:Serialize(envelope)
    local compressed = LibDeflate:CompressDeflate(serialized, { level = 6 })
    return LibDeflate:EncodeForWoWAddonChannel(compressed)
end

function GuildSync:Decode(data)
    if not data or data == "" then return nil end
    local compressed = LibDeflate:DecodeForWoWAddonChannel(data)
    if not compressed then return nil end
    local serialized = LibDeflate:DecompressDeflate(compressed)
    if not serialized then return nil end
    local ok, envelope = AceSerializer:Deserialize(serialized)
    if not ok then return nil end
    return envelope
end

-- ==========================================================================
-- Sending
-- ==========================================================================

-- To the guild, or whispered to one guildmate. Nothing in instances: the game doesn't let addons talk there.
function GuildSync:Send(msgType, payload, target)
    if not IsInGuild() or chatLocked() then return false end
    Addon:SendCommMessage(PREFIX, self:Encode(msgType, payload), target and "WHISPER" or "GUILD", target, "BULK")
    return true
end

function GuildSync:SendHello()
    if not self.started or not ns.S.guildSyncEnabled then return end
    local _, latest = stamp()
    -- The first HELLO since you logged in asks everyone for theirs.
    local hello = { id = saved().me.id, latest = latest, hi = not self.greeted or nil }
    if self:Send(MSG.HELLO, hello) then
        self.greeted = true
    end
end

-- A HELLO in `delay` seconds. In an instance, where addons can't talk, it waits until you are out of it.
function GuildSync:HelloSoon(delay)
    if self.helloSoon then return end
    self.helloSoon = true
    local function try()
        if chatLocked() and ns.S.guildSyncEnabled then
            C_Timer.After(LOCKED_RETRY, try)
            return
        end
        self.helloSoon = false
        self:SendHello()
    end
    C_Timer.After(delay, try)
end

-- A player you share changed for guildmates: the guild hears of it in a few seconds, not at the next HELLO. Seeing
-- them again (a group, a dungeon) changes nothing guildmates get.
function GuildSync:OnPlayerChanged(_, rec)
    if self.helloSoon or not ns.S.guildSyncEnabled or not rec or not shares(rec) then return end
    local was = saved().me.stamps[rec.normalizedKey]
    if was and was.sig == signature(rec, ns.S.guildSyncShareNotes) then return end
    self:HelloSoon(CHANGE_DELAY)
end

-- ==========================================================================
-- Receiving
-- ==========================================================================

local counts = {}
local function tooMany(sender)
    local now = GetTime()
    local c = counts[sender]
    if not c or now - c.start > PEER_WINDOW then
        c = { n = 0, start = now }
        counts[sender] = c
    end
    c.n = c.n + 1
    return c.n > PEER_MAX
end

function GuildSync:OnCommReceived(prefix, data, channel, sender)
    if not self.started or not ns.S.guildSyncEnabled or not IsInGuild() then return end
    if prefix ~= PREFIX or (channel ~= "GUILD" and channel ~= "WHISPER") or type(data) ~= "string" then return end
    local who = nameKey(sender)
    if not who or mine[who] then return end
    if not next(roster) then
        readRoster()
    end
    local rank = roster[who]
    if not rank then
        placeLater(prefix, data, channel, sender)
        return
    end
    if tooMany(sender) then return end
    local ok, envelope = pcall(self.Decode, self, data)
    if not ok or type(envelope) ~= "table" or envelope.v ~= PROTO or type(envelope.p) ~= "table" then return end
    -- The rank only limits what you take in: any guildmate may ask for what you share.
    local trusted = rank <= (ns.S.guildSyncMinRank or 0)
    if envelope.t == MSG.HELLO then
        self:OnHello(sender, envelope.p, channel == "GUILD", trusted)
    elseif envelope.t == MSG.REQUEST and channel == "WHISPER" then
        self:OnRequest(sender, envelope.p)
    elseif envelope.t == MSG.DELTA and channel == "WHISPER" and trusted then
        self:OnDelta(sender, envelope.p)
    end
end

local asked = {} -- [guildmate] = when RepKeeper asked for their list (until it comes)

-- Whose list a message is about: the account's id (all of a guildmate's characters share one list), else the name.
local function listOf(message, sender)
    local id = message.id
    if type(id) == "string" and id ~= "" and #id <= ID_MAX then
        return id
    end
    return sender
end

function GuildSync:OnHello(sender, hello, toGuild, trusted)
    if toGuild and hello.hi then
        -- They just logged in: a HELLO back lets them ask for your list now, not at your next one.
        local _, latest = stamp()
        if latest > 0 then
            self:Send(MSG.HELLO, { id = saved().me.id, latest = latest }, sender)
        end
    end
    if not trusted or (ns.S.guildSyncTrustLevel or 1) == 0 then return end
    local read = saved().seen[listOf(hello, sender)]
    local since = read and tonumber(read.upto) or 0
    if (tonumber(hello.latest) or 0) <= since then return end
    if asked[sender] and GetTime() - asked[sender] < ASK_AGAIN then return end
    if self:Send(MSG.REQUEST, { since = since }, sender) then
        asked[sender] = GetTime()
    end
end

function GuildSync:OnRequest(sender, request)
    local players, tags, latest = self:CollectDeltas(tonumber(request.since) or 0)
    -- Sent when nothing changed too: upto is where their next REQUEST starts.
    self:Send(MSG.DELTA, { id = saved().me.id, upto = latest, players = players, tags = tags }, sender)
end

-- Whether a guildmate's player would change anything on your list.
local function changes(rec, entry)
    if not rec then return true end
    if entry.reputation < (rec.reputation or 0) then return true end
    for _, id in ipairs(entry.tags or {}) do
        if not (rec.tags and rec.tags[id]) then return true end
    end
    return entry.notes ~= nil and (rec.notes or "") == ""
end

local function tagID(id)
    return type(id) == "string" and #id <= TAG_MAX and id:find("^[%w_]+$") ~= nil
end

-- A player from a guildmate's DELTA, checked (it comes from another computer), or nil.
local function clean(p, defs)
    if type(p) ~= "table" or type(p.name) ~= "string" or type(p.realm) ~= "string" then return nil end
    if #p.name > NAME_MAX or #p.realm > NAME_MAX then return nil end
    if p.reputation ~= C.REP.BLACKLIST and p.reputation ~= C.REP.POSITIVE then return nil end
    local key, name, realm = ns.Database:NormalizeKey(p.name .. "-" .. p.realm)
    if not key then return nil end
    local entry = { key = key, name = name, realm = realm, reputation = p.reputation, tags = {} }
    for _, id in ipairs(type(p.tags) == "table" and p.tags or {}) do
        if tagID(id) then
            local def = defs[id]
            if ns.Database:GetTagDef(id) then
                entry.tags[#entry.tags + 1] = id
            elseif type(def) == "table" and type(def.name) == "string" and def.name ~= "" and #def.name <= TAG_MAX then
                -- A tag of their own: made on your side too when you take the player in.
                entry.tags[#entry.tags + 1] = id
                entry.tagDefs = entry.tagDefs or {}
                entry.tagDefs[id] = { name = def.name, tier = type(def.tier) == "string" and def.tier or nil }
            end
        end
    end
    if type(p.notes) == "string" and p.notes ~= "" then
        entry.notes = p.notes:sub(1, NOTE_MAX)
    end
    return entry
end

function GuildSync:OnDelta(sender, delta)
    asked[sender] = nil
    local trust = ns.S.guildSyncTrustLevel or 1
    if trust == 0 or type(delta.players) ~= "table" then return end
    local defs = type(delta.tags) == "table" and delta.tags or {}
    local pending = saved().pending
    local new = 0
    for _, p in ipairs(delta.players) do
        local entry = clean(p, defs)
        if entry then
            local waits = pending[entry.key]
            if not changes(ns.db.global.players[entry.key], entry) then
                -- Nothing new for you: what waited from them for this player is done too.
                if waits then
                    waits[sender] = nil
                    if not next(waits) then
                        pending[entry.key] = nil
                    end
                end
            elseif trust >= 2 then
                self:Merge(entry, sender)
                new = new + 1
            else
                if not (waits and waits[sender]) then
                    new = new + 1
                end
                entry.receivedAt = time()
                pending[entry.key] = waits or {}
                pending[entry.key][sender] = entry
            end
        end
    end
    if type(delta.upto) == "number" then
        saved().seen[listOf(delta, sender)] = { upto = delta.upto }
    end
    if new > 0 then
        local L = ns.L
        if trust >= 2 then
            Addon:Printf(new == 1 and L["%s shared a player with you: it is on your list now."]
                or L["%s shared %d players with you: they are on your list now."], sender, new)
        else
            Addon:Printf(new == 1 and L["%s shared a player with you: it waits for you on the Options tab, under Guild sync."]
                or L["%s shared %d players with you: they wait for you on the Options tab, under Guild sync."], sender, new)
        end
    end
    if ns.MainFrame then
        ns.MainFrame:Refresh()
    end
end

-- Takes a guildmate's player in (what can change: see the top of this file).
function GuildSync:Merge(entry, sender)
    local rec, created = ns.Database:GetOrCreatePlayer(entry.name .. "-" .. entry.realm)
    if not rec or (not created and not changes(rec, entry)) then return end
    for id, def in pairs(entry.tagDefs or {}) do
        if not ns.Database:GetTagDef(id) then
            ns.Database:AddCustomTag(id, def.name, def.tier)
        end
    end
    if created then
        rec.source = "guildsync"
        rec.sourcePeer = sender
    end
    if created or entry.reputation < (rec.reputation or 0) then
        rec.reputation = entry.reputation
    end
    rec.tags = rec.tags or {}
    for _, id in ipairs(entry.tags or {}) do
        if ns.Database:GetTagDef(id) then
            rec.tags[id] = true
        end
    end
    if entry.notes and (rec.notes or "") == "" then
        rec.notes = entry.notes
    end
    ns.Timeline:Append(rec, "system", format(ns.L["Suggested by %s"], sender), { sourcePeer = sender })
end

-- ==========================================================================
-- What waits for you
-- ==========================================================================

-- Drops what no longer changes anything (another guildmate's suggestion for the same player, say).
local function settle(key)
    local pending = saved().pending
    local waits = pending[key]
    if not waits then return end
    local rec = ns.db.global.players[key]
    for sender, entry in pairs(waits) do
        if not changes(rec, entry) then
            waits[sender] = nil
        end
    end
    if not next(waits) then
        pending[key] = nil
    end
end

function GuildSync:AcceptSuggestion(key, sender)
    local waits = saved().pending[key]
    local entry = waits and waits[sender]
    if not entry then return end
    waits[sender] = nil
    self:Merge(entry, sender)
    settle(key)
end

function GuildSync:DeclineSuggestion(key, sender)
    local pending = saved().pending
    if pending[key] then
        pending[key][sender] = nil
        if not next(pending[key]) then
            pending[key] = nil
        end
    end
end

function GuildSync:AcceptAll()
    local list = {}
    for key, waits in pairs(saved().pending) do
        for sender, entry in pairs(waits) do
            list[#list + 1] = { key = key, sender = sender, at = entry.receivedAt or 0 }
        end
    end
    table.sort(list, function(a, b)
        return a.at < b.at
    end)
    for _, it in ipairs(list) do
        self:AcceptSuggestion(it.key, it.sender)
    end
end

function GuildSync:DeclineAll()
    wipe(saved().pending)
end

-- How many players wait for you.
function GuildSync:CountPending()
    local n = 0
    for _ in pairs(self.pendingSuggestions or {}) do
        n = n + 1
    end
    return n
end

-- ==========================================================================
-- Start
-- ==========================================================================

function GuildSync:Initialize()
    self.pendingSuggestions = saved().pending
    Addon:RegisterComm(PREFIX, function(...) self:OnCommReceived(...) end)
    -- Turning it on takes effect after a reload (the Options tab asks for one).
    if not ns.S.guildSyncEnabled then return end
    self.started = true
    local me = saved().me
    if not me.id then
        -- Your account's list, to guildmates: the same for all your characters, new if the saved data is lost.
        me.id = format("%d-%d", time(), math.random(100000, 999999))
    end
    rememberMe()
    frame:RegisterEvent("GUILD_ROSTER_UPDATE")
    readRoster()
    requestRoster()
    ns.Database.RegisterCallback(self, "OnPlayerChanged", "OnPlayerChanged")
    self:HelloSoon(8)
    Addon:ScheduleRepeatingTimer(function() self:SendHello() end, HEARTBEAT)
end
