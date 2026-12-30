-- Devourer Compare: shows log statistics saved by the updater.
-- It reads no live combat data, so Midnight's combat addon limits don't apply.
local GROUPS = {
    { key = "ALL", label = "Top logs" }, { key = "T10", label = "Top 10" },
    { key = "ANN", label = "Annihilator" }, { key = "SCAR", label = "Void-Scarred" },
    { key = "SIM", label = "Players like you" },
}
local DIFFS = { { key = "bosses", label = "Mythic" }, { key = "heroic", label = "Heroic" }, { key = "keys", label = "Mythic+" } }
local TREES = { ANN = "Annihilator", SCAR = "Void-Scarred", OTHER = "Unknown build" }
local CORE_BUFFS = { ["Void Metamorphosis"] = true, ["Feast of Souls"] = true }
-- These hit under another spell's name, so the logs show their casts without damage.
local HITS_AS_OTHER = { ["Reaper's Toll"] = true, ["Predator's Wake"] = true, ["Pierce the Veil"] = true }
-- The most used pages have their own button, the rest are in the More pages dropdown.
local TABS = { { "tips", "What to fix" }, { "damage", "Damage" }, { "casts", "Casts" }, { "buffs", "Buffs" } }
local MORE = { { "meta", "Void Meta" }, { "build", "Build" }, { "opener", "Opener" }, { "progress", "Progress" }, { "all", "All bosses" } }
local ROW, WIDTH = 20, 660
local state = { diff = 1, boss = 1, kill = 1, group = 1, tab = "tips", meta = 1 }
local frame, rows, Refresh = nil, {}, nil

local function Short(n)
    n = n or 0
    if n >= 1e6 then return string.format("%.2fm", n / 1e6) end
    if n >= 1000 then return string.format("%.1fk", n / 1000) end
    return string.format("%.0f", n)
end
local function Time(s) return string.format("%d:%02d", math.floor(s / 60), math.floor(s % 60)) end
local function Colored(mine, top)
    if top <= 0 then return "ffffff" end
    local r = mine / top
    if r >= 0.95 then return "40ff40" elseif r >= 0.8 then return "ffd100" end
    return "ff5050"
end
local function IsDamagePotion(name)
    return name:find("Potion") and not name:find("Heal") and not name:find("Mana")
end

local function Bosses() return DevourerCompareData and DevourerCompareData[DIFFS[state.diff].key] or {} end

-- "Players like you" belongs to one kill; the other groups belong to the boss.
local function GetGroup(boss, mine, key)
    if key == "SIM" then return mine and mine.sim end
    return boss.groups[key]
end

local function Current()
    local data, boss = DevourerCompareData, Bosses()[state.boss]
    if not boss then return end
    return data, boss, boss.mine[state.kill], GetGroup(boss, boss.mine[state.kill], GROUPS[state.group].key)
end

-- Talent names come from the game itself, because the logs only hold their numbers.
local talentNames = {}
local function TalentName(id)
    if talentNames[id] then return talentNames[id] end
    local ok, name = pcall(function()
        local entry = C_Traits.GetEntryInfo(C_ClassTalents.GetActiveConfigID(), id)
        if entry.subTreeID and not entry.definitionID then return false end -- the hero tree itself
        local def = C_Traits.GetDefinitionInfo(entry.definitionID)
        if def.overrideName and def.overrideName ~= "" then return def.overrideName end
        return C_Spell.GetSpellName(def.overriddenSpellID or def.spellID)
    end)
    if ok and name then talentNames[id] = name return name end
    if ok and name == false then return nil end
    return "Talent " .. id
end

local SLOTS = {
    INVTYPE_HEAD = "Head", INVTYPE_NECK = "Neck", INVTYPE_SHOULDER = "Shoulder", INVTYPE_CLOAK = "Back",
    INVTYPE_CHEST = "Chest", INVTYPE_ROBE = "Chest", INVTYPE_WRIST = "Wrist", INVTYPE_HAND = "Hands",
    INVTYPE_WAIST = "Waist", INVTYPE_LEGS = "Legs", INVTYPE_FEET = "Feet", INVTYPE_FINGER = "Ring",
    INVTYPE_TRINKET = "Trinket", INVTYPE_WEAPON = "Weapon", INVTYPE_WEAPONMAINHAND = "Weapon",
    INVTYPE_WEAPONOFFHAND = "Weapon", INVTYPE_2HWEAPON = "Weapon",
}
local function SlotOf(id)
    local loc = select(4, C_Item.GetItemInfoInstant(id))
    return SLOTS[loc or ""]
end

-- Share of a group's items in each slot that carry an enchant.
local function EnchantShare(group)
    local sum, enchanted = {}, {}
    for id, item in pairs(group.it or {}) do
        local slot = SlotOf(id)
        if slot then
            sum[slot] = (sum[slot] or 0) + item.u
            enchanted[slot] = (enchanted[slot] or 0) + item.u * item.e / 100
        end
    end
    local share = {}
    for slot, n in pairs(sum) do share[slot] = 100 * enchanted[slot] / n end
    return share
end

-- Talents most of the group takes and this kill lacks, and the other way round.
local function TalentDiff(mine, group)
    local missing, rare = {}, {}
    if not mine.tal or not next(mine.tal) or not group.tal or not next(group.tal) then return end
    for id, u in pairs(group.tal) do
        if u >= 60 and not mine.tal[id] then
            local name = TalentName(id)
            if name then missing[#missing + 1] = { name = name, u = u } end
        end
    end
    for id in pairs(mine.tal) do
        local u = group.tal[id] or 0
        if u <= 30 then
            local name = TalentName(id)
            if name then rare[#rare + 1] = { name = name, u = u } end
        end
    end
    table.sort(missing, function(a, b) if a.u == b.u then return a.name < b.name end return a.u > b.u end)
    table.sort(rare, function(a, b) if a.u == b.u then return a.name < b.name end return a.u < b.u end)
    return missing, rare
end

-- Biggest differences first, scored by the damage or uptime behind them.
local function BuildTips(mine, group)
    local tips = {}
    local function Add(score, text, key) tips[#tips + 1] = { score = score, text = text, key = key } end
    -- Dying early lowers casts and uptime, so those tips get a note instead of looking like rotation mistakes.
    local list, first = {}, nil
    for _, d in ipairs(mine.deaths or {}) do
        first = first or d.t
        list[#list + 1] = string.format("%s (%s)", Time(d.t), d.by)
    end
    local early = first and first < mine.dur * 0.9
    local note = early and " |cffffa040Partly because you died.|r" or ""
    if first then
        Add(1e10, string.format("|cffff5050You died at %s.|r %s", table.concat(list, " and "),
            early and "Fix this first." or "It was close to the end, so it cost little damage."), early and "Dying")
    end
    if mine.cpm < group.cpm * 0.9 then
        Add(1e9, string.format("Cast more: %.1f casts per minute, top players do %.1f.%s", mine.cpm, group.cpm, note), "Too few casts")
    end
    for name, a in pairs(group.ab) do
        local m = mine.ab[name]
        if IsDamagePotion(name) then
            -- handled below, because players use different potions
        elseif not m and a.u >= 60 and a.d > group.dps * 0.02 then
            Add(a.d * 2, string.format("%s: %d%% of these players use it (%s DPS). You did no damage with it. Check your talents.", name, a.u, Short(a.d)), name .. " not used")
        elseif m and a.u >= 60 and a.c >= 0.5 and m.c < a.c * 0.8 and a.d > group.dps * 0.02 then
            Add(math.max(a.d - m.d, 1), string.format("%s: %.1f casts per minute, top players do %.1f.%s", name, m.c, a.c, note), name .. " cast too rarely")
        elseif m and a.u >= 60 and a.d - m.d > group.dps * 0.03 then
            Add(a.d - m.d, string.format("%s: %s less DPS than top players (%s, they do %s).", name, Short(a.d - m.d), Short(m.d), Short(a.d)), "Low " .. name .. " damage")
        end
    end
    for name in pairs(CORE_BUFFS) do
        local b = group.bu[name]
        local have = mine.bu[name] or 0
        if b and have < b.p - 5 then
            Add(group.dps * (b.p - have) / 100, string.format("%s: active %.0f%% of the fight, top players %.0f%%.%s", name, have, b.p, note), "Low " .. name .. " uptime")
        end
    end
    local missing = TalentDiff(mine, group)
    local shown = 0
    for _, t in ipairs(missing or {}) do
        local known = group.ab[t.name] and not mine.ab[t.name] -- already listed as an unused ability
        if t.u >= 80 and shown < 3 and not known then
            shown = shown + 1
            Add(group.dps * 0.04 * t.u / 100, string.format("Talent %s: %d%% of these players take it, you don't.", t.name, t.u), "Talent " .. t.name .. " not taken")
        end
    end
    if mine.gear and #mine.gear > 0 then
        local share, bare, oiled, weapon = EnchantShare(group), {}, false, false
        for _, g in ipairs(mine.gear) do
            local slot = SlotOf(g.id)
            if slot == "Weapon" then weapon = true; oiled = oiled or g.o == 1 end
            if slot and g.e == 0 and (share[slot] or 0) >= 60 then bare[#bare + 1] = slot:lower() end
        end
        if #bare > 0 then Add(group.dps * 0.03, "Missing enchant: " .. table.concat(bare, ", ") .. ".", "Missing enchants") end
        if weapon and not oiled then Add(group.dps * 0.02, "No weapon oil on this kill.", "No weapon oil") end
    end
    local theirs, yours = 0, false
    for name, a in pairs(group.ab) do if IsDamagePotion(name) and a.c > 0 then theirs = theirs + a.u end end
    for name, a in pairs(mine.ab) do if IsDamagePotion(name) and a.c > 0 then yours = true end end
    if theirs >= 60 and not yours then Add(group.dps * 0.05, "You used no damage potion on this kill.", "No damage potion") end
    table.sort(tips, function(a, b) if a.score == b.score then return a.text < b.text end return a.score > b.score end)
    return tips
end

local function SortedNames(a, b, value)
    local names, seen = {}, {}
    for _, t in ipairs({ a, b }) do
        for name in pairs(t) do if not seen[name] then seen[name] = true; names[#names + 1] = name end end
    end
    table.sort(names, function(x, y)
        local vx, vy = value(x), value(y)
        if vx == vy then return x < y end
        return vx > vy
    end)
    return names
end

-- The hero tree's own group when enough top players use it, otherwise all top logs.
local function BestGroup(boss, mine)
    for i, g in ipairs(GROUPS) do
        local set = boss.groups[g.key]
        if g.key == mine.tree and set and set.n >= 3 then return i, set end
    end
    return 1, boss.groups.ALL
end

local function Delta(now, before, fmt, lowerIsBetter)
    local d = now - before
    if math.abs(d) < 0.05 then return "|cff999999same|r" end
    return string.format("|cff%s%s%s|r", (d > 0) ~= (lowerIsBetter or false) and "40ff40" or "ff5050", d > 0 and "+" or "-", fmt(math.abs(d)))
end

local function ProgressLines(Line, boss, mine)
    local before = boss.mine[state.kill + 1]
    if not before then
        Line("|cffffd100This is your oldest saved kill here, so there is nothing earlier to compare it with.|r")
        return
    end
    local function Num1(v) return string.format("%.1f", v) end
    local function Pct(v) return string.format("%.0f%%", v) end
    local function Count(v) return string.format("%d", v) end
    Line("|cffffd100Compared with your previous kill|r", "|cffffd100" .. mine.date .. "|r", "|cffffd100" .. before.date .. "|r", "|cffffd100Change|r")
    Line("DPS", Short(mine.dps), Short(before.dps), Delta(mine.dps, before.dps, Short))
    Line("Percentile", Count(mine.pct), Count(before.pct), Delta(math.floor(mine.pct), math.floor(before.pct), Count))
    if mine.deaths and before.deaths then
        Line("Deaths", Count(#mine.deaths), Count(#before.deaths), Delta(#mine.deaths, #before.deaths, Count, true))
    end
    Line("Casts per minute", Num1(mine.cpm), Num1(before.cpm), Delta(mine.cpm, before.cpm, Num1))
    for name in pairs(CORE_BUFFS) do
        local a, b = mine.bu[name] or 0, before.bu[name] or 0
        if a > 0 or b > 0 then Line(name .. " uptime", Pct(a), Pct(b), Delta(a, b, Pct)) end
    end
    Line("Fight length", Time(mine.dur), Time(before.dur), "")
    if mine.tree ~= before.tree then
        Line("|cffffa040You changed hero tree between these kills, so some spells can't be compared.|r")
    end
    Line("|cffffd100Damage by ability (DPS)|r")
    local function value(n) return math.max(mine.ab[n] and mine.ab[n].d or 0, before.ab[n] and before.ab[n].d or 0) end
    for _, name in ipairs(SortedNames(mine.ab, before.ab, value)) do
        if value(name) > mine.dps * 0.02 then
            local a, b = mine.ab[name] and mine.ab[name].d or 0, before.ab[name] and before.ab[name].d or 0
            Line(name, Short(a), Short(b), Delta(a, b, Short))
        end
    end
end

local function BuildPage(Line, boss, mine, group)
    if not mine.gear or #mine.gear == 0 then
        Line("|cffffd100Talents and gear are only saved for your 3 newest kills on each boss.|r")
        return
    end
    local best = boss.best and (boss.best[mine.tree] or boss.best.SCAR or boss.best.ANN)
    if best and next(mine.stats) then
        Line("|cffffd100Stats|r", "|cffffd100You|r", "|cffffd100" .. best.name .. "|r")
        for _, k in ipairs({ "Crit", "Haste", "Mastery", "Versatility" }) do
            Line(k, tostring(mine.stats[k] or 0), tostring(best.stats[k] or 0))
        end
    end
    local missing, rare = TalentDiff(mine, group)
    if missing then
        Line("|cffffd100Talents you don't have, but most of them take|r", nil, nil, nil)
        if #missing == 0 then Line("|cff40ff40None. You have all the common ones.|r") end
        for _, t in ipairs(missing) do Line(t.name, "|cffff5050no|r", string.format("%d%%", t.u)) end
        if #rare > 0 then Line("|cffffd100Talents you have, but few of them take|r") end
        for _, t in ipairs(rare) do Line(t.name, "yes", string.format("%d%%", t.u)) end
    end
    local bySlot = {}
    for id, item in pairs(group.it or {}) do
        local slot = SlotOf(id)
        if slot then
            bySlot[slot] = bySlot[slot] or {}
            table.insert(bySlot[slot], { id = id, n = item.n, u = item.u })
        end
    end
    Line("|cffffd100Your gear and what they use most|r", "|cffffd100Item level|r", "|cffffd100Same item|r", "|cffffd100Enchant|r")
    local share = EnchantShare(group)
    for _, g in ipairs(mine.gear) do
        local slot = SlotOf(g.id)
        if slot then
            local list, same, names = bySlot[slot] or {}, 0, {}
            table.sort(list, function(a, b) if a.u == b.u then return a.n < b.n end return a.u > b.u end)
            for i, item in ipairs(list) do
                if item.id == g.id then same = item.u end
                if i <= (slot == "Trinket" and 3 or 2) then names[#names + 1] = string.format("%s %d%%", item.n, item.u) end
            end
            local enchant = ""
            if (share[slot] or 0) >= 60 then enchant = g.e == 1 and "|cff40ff40yes|r" or "|cffff5050missing|r" end
            Line(slot .. ": " .. g.n .. "\n|cffb0b0b0" .. table.concat(names, ", ") .. "|r", tostring(g.l), string.format("%d%%", same), enchant)
        end
    end
end

local function OpenerPage(Line, boss, mine)
    local best = boss.best and (boss.best[mine.tree] or boss.best.SCAR or boss.best.ANN)
    if not mine.open or #mine.open == 0 or not best or #best.open == 0 then
        Line("|cffffd100Openers are only saved for your 3 newest kills on each boss.|r")
        return
    end
    Line("|cffffd100Your first 30 seconds|r", string.format("|cffffd100%s (%s DPS)|r", best.name, Short(best.dps)))
    if boss.best[mine.tree] == nil then Line("|cffffa040This player uses the other hero tree.|r") end
    for i = 1, math.max(#mine.open, #best.open) do
        local a, b = mine.open[i], best.open[i]
        Line(a and string.format("|cff999999%4.1f|r  %s", a.t, a.s) or " ", b and string.format("|cff999999%4.1f|r  %s", b.t, b.s) or " ")
    end
end

-- Leaves out movement, defensives, potions and everything else that adds no real damage.
local function DealsDamage(name, mine, group)
    local dealt = math.max(group.ab[name] and group.ab[name].d or 0, mine.ab[name] and mine.ab[name].d or 0)
    return dealt >= group.dps * 0.005 or HITS_AS_OTHER[name] or false
end

-- One Void Metamorphosis as text lines. Repeated casts are joined, like "Devour x3".
local function OrderLines(window, mine, group)
    local out, last = {}, nil
    for i = 1, #window.c, 2 do
        local t, name = window.c[i], window.c[i + 1]
        if DealsDamage(name, mine, group) then
            if last and last.name == name then
                last.n = last.n + 1
            else
                last = { t = t, name = name, n = 1 }
                out[#out + 1] = last
            end
        end
    end
    for i, x in ipairs(out) do
        out[i] = string.format("|cff999999%4.1f|r  %s%s", x.t, x.name, x.n > 1 and " |cffffd100x" .. x.n .. "|r" or "")
    end
    return out
end

local function OrderPart(Line, boss, mine, group, tree)
    local a, b = mine.order, boss.order and boss.order[tree and mine.tree or "ALL"]
    if not a or not b or not group then
        Line("|cffffd100Cast order|r")
        Line("Not saved for this kill yet. Run the updater, then click Load new logs.")
        return
    end
    local count = math.max(#a.seq, #b.seq)
    if count == 0 then return end
    local i = (state.meta - 1) % count + 1
    Line("|cffffd100Cast order: you|r", string.format("|cffffd100%s (%s DPS)|r", b.name, Short(b.dps)))
    Line(string.format("Metamorphosis %d of %d%s", i, count, count > 1 and "   |cffffd100click here for the next one|r" or ""))
    if count > 1 then
        Line.last.click = function() state.meta = i % count + 1; Refresh() end
    end
    local function Head(w) return w and string.format("|cff999999Started at %s, lasted %.0f s|r", Time(w.at), w.len) or "|cff999999Not entered this many times|r" end
    local mineW, topW = a.seq[i], b.seq[i]
    Line(Head(mineW), Head(topW))
    local x = mineW and OrderLines(mineW, mine, group) or {}
    local y = topW and OrderLines(topW, mine, group) or {}
    for k = 1, math.max(#x, #y) do Line(x[k] or " ", y[k] or " ") end
end

local function MetaPage(Line, boss, mine)
    local you = mine.meta
    local tree = boss.meta and boss.meta[mine.tree]
    local top = tree or boss.meta and boss.meta.ALL
    if state.diff == 3 then
        Line("|cffffd100This page works for raid kills, not for Mythic+.|r")
        return
    elseif not you or not top then
        Line("|cffffd100Nothing saved for this kill yet. This page works for your 3 newest raid kills on each boss.|r")
        Line("Run the updater. When it says Ready in the addon for this boss, click Load new logs.")
        return
    end
    local function Pct(v) return string.format("%.0f%%", v) end
    local function Num1(v) return string.format("%.1f", v) end
    local function Count(v) return (Num1(v):gsub("%.0$", "")) end
    local function Sec(v) return string.format("%.0f s", v) end
    local function Row(name, a, b, fmt) Line(name, string.format("|cff%s%s|r", Colored(a, b), fmt(a)), fmt(b)) end
    Line("|cffffd100In Void Metamorphosis|r", "|cffffd100You|r", "|cffffd100Top|r")
    Line(string.format("|cff999999Compared with the best %d players, %s|r", top.k, tree and TREES[mine.tree] or "both hero trees"))
    Row("Share of the fight", you.sh, top.sh, Pct)
    Line("Times entered", Count(you.n), Count(top.n)) -- depends on the fight length, so it has no color
    Row("Average length", you.len, top.len, Sec)
    Row("All casts per minute", you.cpm, top.cpm, Num1)
    local _, group = BestGroup(boss, mine)
    OrderPart(Line, boss, mine, group, tree)
    Line("|cffffd100Casts per minute inside it|r", "|cffffd100You|r", "|cffffd100Top|r", "|cffffd100Used by|r")
    local function value(n) return math.max(top.ab[n] and top.ab[n].c or 0, you.ab[n] and you.ab[n].c or 0) end
    for _, name in ipairs(SortedNames(top.ab, you.ab, value)) do
        if group and DealsDamage(name, mine, group) then
            local a, b = you.ab[name] and you.ab[name].c or 0, top.ab[name] or { c = 0, u = 0 }
            Line(name, string.format("|cff%s%s|r", Colored(a, b.c), Num1(a)), Num1(b.c), Pct(b.u))
        end
    end
end

local function OverviewLines(Line)
    local rows, count, kills = {}, {}, 0
    for _, boss in ipairs(Bosses()) do
        local mine = boss.mine[1]
        local _, group = nil, nil
        if mine then _, group = BestGroup(boss, mine) end
        if mine and group then
            kills = kills + 1
            local tips = BuildTips(mine, group)
            for _, t in ipairs(tips) do if t.key then count[t.key] = (count[t.key] or 0) + 1 end end
            rows[#rows + 1] = { "|cffffffff" .. boss.name .. "|r\n|cffb0b0b0" .. (tips[1] and tips[1].text or "No big problems") .. "|r",
                string.format("%.0f", mine.pct), mine.deaths and tostring(#mine.deaths) or "-", mine.date }
        else
            rows[#rows + 1] = { "|cff808080" .. boss.name .. "|r", "-", "-", "|cff808080no kill|r" }
        end
    end
    local repeated = {}
    for key, n in pairs(count) do if n >= 2 then repeated[#repeated + 1] = { key = key, n = n } end end
    table.sort(repeated, function(a, b) if a.n == b.n then return a.key < b.key end return a.n > b.n end)
    if #repeated > 0 then
        Line("|cffffd100You repeat these on your newest kills|r")
        for i = 1, math.min(5, #repeated) do Line(string.format("%s: %d of %d bosses", repeated[i].key, repeated[i].n, kills)) end
    end
    Line("|cffffd100Boss and biggest problem|r", "|cffffd100Percentile|r", "|cffffd100Deaths|r", "|cffffd100Newest kill|r")
    for _, r in ipairs(rows) do Line(r[1], r[2], r[3], r[4]) end
end

local function BuildLines(mine, group, boss)
    local L = {}
    local Line = setmetatable({}, { __call = function(self, a, b, c, d)
        self.last = { a, b, c, d }
        L[#L + 1] = self.last
    end })
    if state.tab == "meta" then MetaPage(Line, boss, mine) return L end
    if state.tab == "build" then BuildPage(Line, boss, mine, group) return L end
    if state.tab == "opener" then OpenerPage(Line, boss, mine) return L end
    if state.tab == "progress" then ProgressLines(Line, boss, mine) return L end
    if state.tab == "all" then OverviewLines(Line) return L end
    if state.tab == "tips" then
        local tips = BuildTips(mine, group)
        if #tips == 0 then Line("|cff40ff40No big differences. Nice.|r") end
        for i = 1, math.min(15, #tips) do Line(i .. ". " .. tips[i].text) end
    elseif state.tab == "buffs" then
        Line("|cffffd100Buff|r", "|cffffd100You|r", "|cffffd100Top|r", "|cffffd100Used by|r")
        for _, name in ipairs(SortedNames(group.bu, {}, function(n) return group.bu[n].p end)) do
            local g, m = group.bu[name], mine.bu[name] or 0
            Line(name, string.format("|cff%s%.0f%%|r", Colored(m, g.p), m), string.format("%.0f%%", g.p), string.format("%.0f%%", g.u))
        end
    else
        local field = state.tab == "casts" and "c" or "d"
        local function fmt(v) return field == "c" and string.format("%.1f", v) or Short(v) end
        Line("|cffffd100Ability|r", "|cffffd100You|r", "|cffffd100Top|r", "|cffffd100Used by|r")
        local function value(n) return math.max(group.ab[n] and group.ab[n][field] or 0, mine.ab[n] and mine.ab[n][field] or 0) end
        for _, name in ipairs(SortedNames(group.ab, mine.ab, value)) do
            if value(name) > 0 and DealsDamage(name, mine, group) then
                local g = group.ab[name] or { c = 0, d = 0, u = 0 }
                local m = mine.ab[name] or { c = 0, d = 0 }
                Line(name, string.format("|cff%s%s|r", Colored(m[field], g[field]), fmt(m[field])), fmt(g[field]), string.format("%.0f%%", g.u))
            end
        end
    end
    return L
end

local function GetRow(i)
    if rows[i] then return rows[i] end
    local r = CreateFrame("Frame", nil, frame.content)
    r:SetWidth(WIDTH)
    local x = { 6, 330, 440, 550 }
    for c = 1, 4 do
        local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        fs:SetPoint("TOPLEFT", x[c], -3)
        fs:SetJustifyH("LEFT")
        r[c] = fs
    end
    r.bg = r:CreateTexture(nil, "BACKGROUND")
    r.bg:SetAllPoints()
    rows[i] = r
    return r
end

local function ShowLines(lines)
    local y = 0
    for i, line in ipairs(lines) do
        local r = GetRow(i)
        -- Rows with a click action look like a button.
        if line.click then r.bg:SetColorTexture(0.36, 0.22, 0.58, 1) else r.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.05 or 0) end
        r:EnableMouse(line.click ~= nil)
        r:SetScript("OnMouseUp", line.click)
        r[1]:SetWidth(line[2] and 315 or WIDTH - 12)
        for c = 1, 4 do r[c]:SetText(line[c] or "") end
        local h = math.max(ROW, r[1]:GetStringHeight() + 8)
        r:SetHeight(h)
        r:ClearAllPoints()
        r:SetPoint("TOPLEFT", 0, -y)
        r:Show()
        y = y + h
    end
    for i = #lines + 1, #rows do rows[i]:Hide() end
    frame.content:SetHeight(math.max(y, 1))
    frame.scroll:SetVerticalScroll(0)
end

function Refresh()
    local data, boss, mine, group = Current()
    for _, menu in ipairs(frame.menus) do menu:GenerateMenu() end -- updates the shown choice
    for key, b in pairs(frame.tabs) do b:SetSelected(key == state.tab) end
    if not data then
        frame.summary:SetText("")
        ShowLines({ { "No " .. DIFFS[state.diff].label .. " data yet. Click Get new logs below." } })
        return
    end
    if state.tab == "all" then
        frame.summary:SetText(string.format("%s, your newest kill on every boss, compared with players of your hero tree.\n|cff999999Updated %s, last %d days|r",
            DIFFS[state.diff].label, data.generated, data.days))
        ShowLines(BuildLines())
        return
    end
    if not mine or not group then
        frame.summary:SetText("")
        ShowLines({ { not mine and "You have no logged kill or key here with this spec."
            or GROUPS[state.group].key == "SIM" and "This works for your 3 newest raid kills on each boss."
            or string.format("No top logs with this build in the last %d days. Try another group.", data.days) } })
        return
    end
    local old = data.stamp and time() - data.stamp > 3 * 86400 -- orange once older than 3 days
    frame.summary:SetText(string.format(
        "You: |cff%s%s DPS|r, %.0f percentile, %.1f casts/min, %s, %s\nTop: %s DPS, %.1f casts/min, %s average fight   |cff%sUpdated %s, last %d days|r",
        Colored(mine.dps, group.dps), Short(mine.dps), mine.pct, mine.cpm, Time(mine.dur), TREES[mine.tree] or mine.tree,
        Short(group.dps), group.cpm, Time(group.dur), old and "ffa040" or "999999", data.generated, data.days))
    if boss.key and mine.key and mine.key ~= boss.key then
        frame.summary:SetText(frame.summary:GetText() .. string.format("  |cffffa040Top logs are +%d keys|r", boss.key))
    end
    if GROUPS[state.group].key == "SIM" and group.il then
        frame.summary:SetText(frame.summary:GetText() .. string.format("\n|cff%s%s %d logs: item level %.0f (yours %.0f), average fight %s (yours %s)|r",
            mine.close == 1 and "999999" or "ffa040", mine.close == 1 and "Similar" or "Not very similar, but the closest",
            group.n, group.il, mine.ilvl or 0, Time(group.dur), Time(mine.dur)))
    end
    ShowLines(BuildLines(mine, group, boss))
end

-- Compare with your own hero tree when enough top players use it.
local function PickGroup()
    local _, boss, mine = Current()
    state.group, state.meta = 1, 1
    if boss then state.bossId = boss.id end
    if not mine then return end
    state.group = BestGroup(boss, mine)
end

local function Kills() local b = Bosses()[state.boss]; return b and b.mine or {} end

-- UI addons often restyle buttons as black on black, so these draw their own background.
local function MakeButton(text, width, onClick)
    local b = CreateFrame("Button", nil, frame)
    b:SetSize(width, 24)
    local edge = b:CreateTexture(nil, "BACKGROUND")
    edge:SetAllPoints()
    edge:SetColorTexture(0.45, 0.35, 0.65, 1)
    b.fill = b:CreateTexture(nil, "BORDER")
    b.fill:SetPoint("TOPLEFT", 1, -1)
    b.fill:SetPoint("BOTTOMRIGHT", -1, 1)
    b.label = b:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    b.label:SetPoint("CENTER")
    b.label:SetText(text)
    local hover = b:CreateTexture(nil, "HIGHLIGHT")
    hover:SetAllPoints()
    hover:SetColorTexture(1, 1, 1, 0.12)
    function b:SetSelected(on)
        if on then self.fill:SetColorTexture(0.36, 0.22, 0.58, 1) else self.fill:SetColorTexture(0.16, 0.13, 0.22, 1) end
    end
    b:SetSelected(false)
    b:SetScript("OnClick", onClick)
    return b
end

-- A labelled dropdown. items() returns the current list, label(item) its text.
local function Dropdown(title, x, width, field, empty, items, label, after)
    local cap = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    cap:SetPoint("TOPLEFT", x + 2, -32)
    cap:SetText(title)
    local d = CreateFrame("DropdownButton", nil, frame, "WowStyle1DropdownTemplate")
    d:SetWidth(width)
    d:SetPoint("TOPLEFT", x, -46)
    d:SetDefaultText(empty)
    d:SetupMenu(function(_, root)
        root:SetScrollMode(400)
        for i, item in ipairs(items()) do
            root:CreateRadio(label(item), function(n) return state[field] == n end, function(n)
                state[field] = n
                if after then after() end
                Refresh()
            end, i)
        end
    end)
    frame.menus[#frame.menus + 1] = d
end

-- Addons can't start programs, so this hands over the updater's path to paste into Windows' Run box.
local function BuildUpdatePanel()
    local p = CreateFrame("Frame", nil, frame)
    p:SetPoint("TOPLEFT", 12, -158)
    p:SetPoint("BOTTOMRIGHT", -12, 46)
    p:SetFrameLevel(frame:GetFrameLevel() + 50)
    p:EnableMouse(true)
    local bg = p:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.06, 0.05, 0.08, 1)
    p.text = p:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    p.text:SetPoint("TOPLEFT", 16, -20)
    p.text:SetWidth(650)
    p.text:SetJustifyH("LEFT")
    p.text:SetSpacing(6)
    local box = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
    box:SetSize(644, 24)
    box:SetPoint("TOPLEFT", 22, -110)
    box:SetAutoFocus(false)
    box:SetScript("OnEscapePressed", function() p:Hide() end)
    box:SetScript("OnTextChanged", function(self, user)
        if user then self:SetText(p.path or ""); self:HighlightText() end -- keep the path intact
    end)
    p.box = box
    p:SetScript("OnShow", function()
        local data = DevourerCompareData
        p.path = data and data.updater and ('"' .. data.updater .. '"')
        if p.path then
            p.text:SetText("1. Press Ctrl+C to copy the line below.\n2. Press Windows+R, then Ctrl+V and Enter. The updater opens."
                .. "\n3. When it says Ready or Done, click Load new logs here.")
            box:Show()
            box:SetText(p.path)
            box:SetFocus()
            box:HighlightText()
        else
            p.text:SetText("Run Update.bat once from this folder in your WoW installation:"
                .. "\n_retail_\\Interface\\AddOns\\DevourerCompare\\Updater\n\nAfter that, this page gives you a shortcut to copy.")
            box:Hide()
        end
    end)
    p:Hide()
    return p
end

local function Build()
    frame = CreateFrame("Frame", "DevourerCompareFrame", UIParent, "BasicFrameTemplateWithInset")
    frame:SetSize(720, 560)
    frame:SetPoint("CENTER")
    frame:SetFrameStrata("HIGH")
    frame:SetClampedToScreen(true)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
    tinsert(UISpecialFrames, "DevourerCompareFrame") -- Escape closes it
    local title = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    title:SetPoint("TOP", 0, -5)
    title:SetText("Devourer Compare")

    -- Solid backdrop, because some UI addons make window templates see-through.
    local bg = frame:CreateTexture(nil, "BACKGROUND", nil, 7)
    bg:SetPoint("TOPLEFT", 2, -2)
    bg:SetPoint("BOTTOMRIGHT", -2, 2)
    bg:SetColorTexture(0.06, 0.05, 0.08, 0.97)

    frame.menus = {}
    Dropdown("Boss", 16, 200, "boss", "No data", Bosses, function(b) return b.name end,
        function() state.kill = 1; PickGroup() end)
    Dropdown("Difficulty", 222, 110, "diff", "", function() return DIFFS end, function(d) return d.label end, function()
        -- Stay on the same boss when the other difficulty has it.
        local id = state.bossId
        state.boss, state.kill = 1, 1
        for i, b in ipairs(Bosses()) do if b.id == id then state.boss = i end end
        PickGroup()
    end)
    Dropdown("Your kill", 338, 180, "kill", "No kills", Kills,
        function(k) return string.format("%s  %s(%s)", k.date, k.key and "+" .. k.key .. " " or "", Short(k.dps)) end, PickGroup)
    Dropdown("Compare with", 524, 178, "group", "", function() return GROUPS end, function(g)
        local b = Bosses()[state.boss]
        local set = b and GetGroup(b, b.mine[state.kill], g.key)
        return string.format("%s  (%d)", g.label, set and set.n or 0)
    end)

    frame.summary = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    frame.summary:SetPoint("TOPLEFT", 18, -78)
    frame.summary:SetWidth(684)
    frame.summary:SetJustifyH("LEFT")
    frame.summary:SetSpacing(3)

    frame.tabs = {}
    local step = 692 / (#TABS + 1)
    for i, t in ipairs(TABS) do
        local b = MakeButton(t[2], step - 6, function() state.tab = t[1]; frame.update:Hide(); Refresh() end)
        b:SetPoint("TOPLEFT", 16 + (i - 1) * step, -128)
        frame.tabs[t[1]] = b
    end
    local more = CreateFrame("DropdownButton", nil, frame, "WowStyle1DropdownTemplate")
    more:SetWidth(step - 6)
    more:SetPoint("TOPLEFT", 16 + #TABS * step, -128)
    more:SetDefaultText("More pages") -- shown while one of the buttons is active
    more:SetupMenu(function(_, root)
        for _, t in ipairs(MORE) do
            root:CreateRadio(t[2], function(key) return state.tab == key end, function(key)
                state.tab = key
                frame.update:Hide()
                Refresh()
            end, t[1])
        end
    end)
    frame.menus[#frame.menus + 1] = more

    frame.scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
    frame.scroll:SetPoint("TOPLEFT", 16, -160)
    frame.scroll:SetPoint("BOTTOMRIGHT", -34, 46)
    frame.content = CreateFrame("Frame", nil, frame.scroll)
    frame.content:SetSize(WIDTH, 1)
    frame.scroll:SetScrollChild(frame.content)

    frame.update = BuildUpdatePanel()
    local get = MakeButton("Get new logs", 164, function() frame.update:SetShown(not frame.update:IsShown()) end)
    get:SetPoint("BOTTOMLEFT", 16, 14)
    MakeButton("Load new logs", 164, function() ReloadUI() end):SetPoint("LEFT", get, "RIGHT", 8, 0)
    frame:Hide()
end

function DevourerCompare_Toggle()
    if not frame then Build(); PickGroup() end
    if frame:IsShown() then frame:Hide() else frame:Show(); Refresh() end
end

SLASH_DEVOURERCOMPARE1 = "/dvc"
SLASH_DEVOURERCOMPARE2 = "/devourercompare"
SlashCmdList.DEVOURERCOMPARE = DevourerCompare_Toggle
