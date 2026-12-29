-- Devourer Compare: shows log statistics saved by the updater.
-- It reads no live combat data, so Midnight's combat addon limits don't apply.
local GROUPS = {
    { key = "ALL", label = "Top logs" }, { key = "T10", label = "Top 10" },
    { key = "ANN", label = "Annihilator" }, { key = "SCAR", label = "Void-Scarred" },
}
local DIFFS = { { key = "bosses", label = "Mythic" }, { key = "heroic", label = "Heroic" } }
local TREES = { ANN = "Annihilator", SCAR = "Void-Scarred", OTHER = "Unknown build" }
local CORE_BUFFS = { ["Void Metamorphosis"] = true, ["Feast of Souls"] = true }
local ROW, WIDTH = 20, 660
local state = { diff = 1, boss = 1, kill = 1, group = 1, tab = "tips" }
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

local function Current()
    local data, boss = DevourerCompareData, Bosses()[state.boss]
    if not boss then return end
    return data, boss, boss.mine[state.kill], boss.groups[GROUPS[state.group].key]
end

-- Biggest differences first, scored by the damage or uptime behind them.
local function BuildTips(mine, group)
    local tips = {}
    local function Add(score, text) tips[#tips + 1] = { score = score, text = text } end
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
            early and "Fix this first." or "It was close to the end, so it cost little damage."))
    end
    if mine.cpm < group.cpm * 0.9 then
        Add(1e9, string.format("Cast more: %.1f casts per minute, top players do %.1f.%s", mine.cpm, group.cpm, note))
    end
    for name, a in pairs(group.ab) do
        local m = mine.ab[name]
        if IsDamagePotion(name) then
            -- handled below, because players use different potions
        elseif not m and a.u >= 60 and a.d > group.dps * 0.02 then
            Add(a.d * 2, string.format("%s: %d%% of these players use it (%s DPS). You did no damage with it. Check your talents.", name, a.u, Short(a.d)))
        elseif m and a.u >= 60 and a.c >= 0.5 and m.c < a.c * 0.8 and a.d > group.dps * 0.02 then
            Add(math.max(a.d - m.d, 1), string.format("%s: %.1f casts per minute, top players do %.1f.%s", name, m.c, a.c, note))
        elseif m and a.u >= 60 and a.d - m.d > group.dps * 0.03 then
            Add(a.d - m.d, string.format("%s: %s less DPS than top players (%s, they do %s).", name, Short(a.d - m.d), Short(m.d), Short(a.d)))
        end
    end
    for name in pairs(CORE_BUFFS) do
        local b = group.bu[name]
        local have = mine.bu[name] or 0
        if b and have < b.p - 5 then
            Add(group.dps * (b.p - have) / 100, string.format("%s: active %.0f%% of the fight, top players %.0f%%.%s", name, have, b.p, note))
        end
    end
    local theirs, yours = 0, false
    for name, a in pairs(group.ab) do if IsDamagePotion(name) and a.c > 0 then theirs = theirs + a.u end end
    for name, a in pairs(mine.ab) do if IsDamagePotion(name) and a.c > 0 then yours = true end end
    if theirs >= 60 and not yours then Add(group.dps * 0.05, "You used no damage potion on this kill.") end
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

local function BuildLines(mine, group)
    local L = {}
    local function Line(a, b, c, d) L[#L + 1] = { a, b, c, d } end
    if state.tab == "tips" then
        local tips = BuildTips(mine, group)
        if #tips == 0 then Line("|cff40ff40No big differences. Nice.|r") end
        for i = 1, math.min(12, #tips) do Line(i .. ". " .. tips[i].text) end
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
            if value(name) > 0 then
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
    r.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.05 or 0)
    rows[i] = r
    return r
end

local function ShowLines(lines)
    local y = 0
    for i, line in ipairs(lines) do
        local r = GetRow(i)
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
    local data, _, mine, group = Current()
    for _, menu in ipairs(frame.menus) do menu:GenerateMenu() end -- updates the shown choice
    for key, b in pairs(frame.tabs) do b:SetSelected(key == state.tab) end
    if not data then
        frame.summary:SetText("")
        ShowLines({ { "No " .. DIFFS[state.diff].label .. " data yet. Click Get new logs below." } })
        return
    end
    if not mine or not group then
        frame.summary:SetText("")
        ShowLines({ { not mine and "You have no logged kill on this boss with this spec."
            or string.format("No top logs with this build in the last %d days. Try another group.", data.days) } })
        return
    end
    local old = data.stamp and time() - data.stamp > 3 * 86400 -- orange once older than 3 days
    frame.summary:SetText(string.format(
        "You: |cff%s%s DPS|r, %.0f percentile, %.1f casts/min, %s, %s\nTop: %s DPS, %.1f casts/min, %s average fight   |cff%sUpdated %s, last %d days|r",
        Colored(mine.dps, group.dps), Short(mine.dps), mine.pct, mine.cpm, Time(mine.dur), TREES[mine.tree] or mine.tree,
        Short(group.dps), group.cpm, Time(group.dur), old and "ffa040" or "999999", data.generated, data.days))
    ShowLines(BuildLines(mine, group))
end

-- Compare with your own hero tree when enough top players use it.
local function PickGroup()
    local _, boss, mine = Current()
    state.group = 1
    if boss then state.bossId = boss.id end
    if not mine then return end
    for i, g in ipairs(GROUPS) do
        if g.key == mine.tree and boss.groups[g.key] and boss.groups[g.key].n >= 3 then state.group = i end
    end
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
    p:SetPoint("TOPLEFT", 12, -150)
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
        function(k) return string.format("%s  (%s)", k.date, Short(k.dps)) end, PickGroup)
    Dropdown("Compare with", 524, 178, "group", "", function() return GROUPS end, function(g)
        local b = Bosses()[state.boss]
        local set = b and b.groups[g.key]
        return string.format("%s  (%d)", g.label, set and set.n or 0)
    end)

    frame.summary = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    frame.summary:SetPoint("TOPLEFT", 18, -82)
    frame.summary:SetWidth(684)
    frame.summary:SetJustifyH("LEFT")
    frame.summary:SetSpacing(3)

    frame.tabs = {}
    for i, t in ipairs({ { "tips", "What to fix" }, { "damage", "Damage (DPS)" }, { "casts", "Casts per min" }, { "buffs", "Buff uptime" } }) do
        local b = MakeButton(t[2], 164, function() state.tab = t[1]; frame.update:Hide(); Refresh() end)
        b:SetPoint("TOPLEFT", 16 + (i - 1) * 172, -120)
        frame.tabs[t[1]] = b
    end

    frame.scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
    frame.scroll:SetPoint("TOPLEFT", 16, -152)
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
