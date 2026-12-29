# Devourer Compare updater. Works with the PowerShell built into Windows.
# Downloads public log data from the official Warcraft Logs API and writes the DevourerCompare_Data addon
param([string]$BaseUrl = 'https://www.warcraftlogs.com', [string]$StateDir = '', [int]$MaxPages = 20, [switch]$Auto)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Inv = [Globalization.CultureInfo]::InvariantCulture
$Utf8 = New-Object Text.UTF8Encoding($false)
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

if (-not $StateDir) { $StateDir = Join-Path $env:LOCALAPPDATA 'DevourerCompare' }
$CacheDir = Join-Path $StateDir 'cache'
[void][IO.Directory]::CreateDirectory($CacheDir)
# Logs and settings live outside the addon folder, so addon updates never delete them.
$DataDir = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'DevourerCompare_Data'
$ConfigFile = Join-Path $StateDir 'config.json'
$script:Token = $null

# Two updaters at once would only use up the hourly limit twice as fast.
$Mutex = New-Object Threading.Mutex($false, 'DevourerCompareUpdater')
try { $free = $Mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $free = $true }
if (-not $free) { Write-Host 'The updater is already running.' -ForegroundColor Yellow; exit 0 }
if ($Auto) { try { [void](Start-Transcript -Path (Join-Path $StateDir 'auto.log') -Force) } catch { } }

function ConvertFrom-BigJson([string]$Text) {
    # The normal converter in Windows PowerShell 5 refuses replies over 2 MB.
    if ($PSVersionTable.PSVersion.Major -le 5) {
        Add-Type -AssemblyName System.Web.Extensions
        $s = New-Object Web.Script.Serialization.JavaScriptSerializer
        $s.MaxJsonLength = [int]::MaxValue
        $s.RecursionLimit = 200
        return $s.DeserializeObject($Text)
    }
    return ConvertFrom-Json $Text -AsHashtable
}

function Get-StatusCode($Err) {
    if ($Err.Exception.Response) { return [int]$Err.Exception.Response.StatusCode }
    return 0
}

function Get-Credentials {
    $file = Join-Path $StateDir 'client.txt'
    if (Test-Path $file) {
        $lines = [IO.File]::ReadAllLines($file)
        return New-Object Management.Automation.PSCredential($lines[0], (ConvertTo-SecureString $lines[1]))
    }
    if ($Auto) { throw 'Run Update.bat once by hand to enter your Client ID and Secret.' }
    Write-Host ''
    Write-Host 'First-time setup: enter the client from https://www.warcraftlogs.com/api/clients' -ForegroundColor Cyan
    $id = (Read-Host 'Client ID').Trim()
    $secret = Read-Host 'Client Secret (stays hidden)' -AsSecureString
    # Encrypted by Windows, readable only by this Windows user.
    [IO.File]::WriteAllLines($file, [string[]]@($id, (ConvertFrom-SecureString $secret)))
    return New-Object Management.Automation.PSCredential($id, $secret)
}

function Connect-Wcl {
    $n = (Get-Credentials).GetNetworkCredential()
    $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($n.UserName + ':' + $n.Password))
    try {
        $r = Invoke-RestMethod -Method Post -Uri "$BaseUrl/oauth/token" -Headers @{ Authorization = "Basic $basic" } -Body @{ grant_type = 'client_credentials' }
    } catch {
        $code = Get-StatusCode $_
        if ($code -eq 400 -or $code -eq 401) {
            Remove-Item (Join-Path $StateDir 'client.txt') -ErrorAction SilentlyContinue
            throw 'Warcraft Logs did not accept the Client ID and Secret. Run the updater again and re-enter them.'
        }
        throw
    }
    $script:Token = $r.access_token
}

function Wait-Quota([int]$Seconds) {
    $Seconds = [Math]::Max(30, $Seconds + 10)
    Write-Host ("  Hourly Warcraft Logs limit reached. Trying again at {0:HH:mm}. You can close this; progress is saved." -f (Get-Date).AddSeconds($Seconds)) -ForegroundColor Yellow
    Start-Sleep -Seconds $Seconds
}

function Invoke-Wcl([string]$Query) {
    $body = $Utf8.GetBytes((ConvertTo-Json @{ query = "{ rateLimitData { limitPerHour pointsSpentThisHour pointsResetIn } $Query }" } -Compress))
    for ($try = 1; ; $try++) {
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$BaseUrl/api/v2/client" -ContentType 'application/json' -Headers @{ Authorization = "Bearer $($script:Token)" } -Body $body -TimeoutSec 120
        } catch {
            $code = Get-StatusCode $_
            if ($code -eq 429 -and $try -le 8) { Wait-Quota 600; continue }
            if ($try -ge 3 -or $code -eq 400 -or $code -eq 401 -or $code -eq 403) { throw }
            Start-Sleep -Seconds (3 * $try)
            continue
        }
        $json = ConvertFrom-BigJson ($Utf8.GetString($resp.RawContentStream.ToArray()))
        if (-not $json.data) {
            $msg = 'no data returned'
            if ($json.errors) { $msg = @($json.errors)[0].message }
            throw "Warcraft Logs answered: $msg"
        }
        $q = $json.data.rateLimitData
        if ($q -and ([double]$q.limitPerHour - [double]$q.pointsSpentThisHour) -lt 60) { Wait-Quota ([int]$q.pointsResetIn) }
        return $json.data
    }
}

function Get-CachePath($Log) {
    $hex = [BitConverter]::ToString($Utf8.GetBytes([string]$Log.name)).Replace('-', '')
    if ($hex.Length -gt 80) { $hex = $hex.Substring(0, 80) }
    return Join-Path $CacheDir ("{0}_{1}_{2}.json" -f $Log.code, $Log.fight, $hex)
}

function Get-Tree($Damage) {
    if ($Damage.ContainsKey('Voidfall Meteor')) { return 'ANN' }
    if ($Damage.ContainsKey('Voidsurge') -or $Damage.ContainsKey('Burning Blades')) { return 'SCAR' }
    return 'OTHER'
}

function Resolve-Actors($Logs) {
    $q = ''
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $q += " r$($i): reportData { report(code: `"$($Logs[$i].code)`") { masterData { actors(type: `"Player`") { id name server subType } } fights(fightIDs: [$($Logs[$i].fight)]) { startTime endTime friendlyPlayers } } }"
    }
    $d = Invoke-Wcl $q
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $rep = $d."r$i".report
        if (-not $rep -or -not $rep.fights) { continue }
        $f = @($rep.fights)[0]
        $class = $script:Cfg.ClassName
        $hits = @($rep.masterData.actors | Where-Object { $_.name -eq $Logs[$i].name -and $_.subType -eq $class -and @($f.friendlyPlayers) -contains $_.id })
        if ($hits.Count -eq 0) { continue }
        $Logs[$i].sid = [int]$hits[0].id
        $Logs[$i].dur = ([double]$f.endTime - [double]$f.startTime) / 1000
    }
}

function Read-Tables($Logs) {
    $q = ''
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $a = "fightIDs: [$($l.fight)], sourceID: $($l.sid)"
        $q += " r$($i): reportData { report(code: `"$($l.code)`") { dmg: table(dataType: DamageDone, $a) cast: table(dataType: Casts, $a) buff: table(dataType: Buffs, $a) } }"
    }
    $d = Invoke-Wcl $q
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $rep = $d."r$i".report
        if (-not $rep -or -not $rep.dmg -or -not $rep.cast -or $l.dur -le 0) { continue }
        $dmg = @{}; $cast = @{}; $buff = @{}
        foreach ($e in @($rep.dmg.data.entries))  { if ($e -and $e.name) { $dmg[$e.name]  = [double]$dmg[$e.name] + [double]$e.total } }
        foreach ($e in @($rep.cast.data.entries)) { if ($e -and $e.name) { $cast[$e.name] = [double]$cast[$e.name] + [double]$e.total } }
        foreach ($e in @($rep.buff.data.auras)) {
            if ($e -and $e.name) {
                $pct = [Math]::Min(100, [double]$e.totalUptime / 10 / $l.dur)
                if ($pct -gt [double]$buff[$e.name]) { $buff[$e.name] = $pct }
            }
        }
        if ($dmg.Count -eq 0) { continue }
        $out = @{ dur = $l.dur; tree = (Get-Tree $dmg); dmg = $dmg; cast = $cast; buff = $buff }
        [IO.File]::WriteAllText((Get-CachePath $l), (ConvertTo-Json $out -Depth 5 -Compress), $Utf8)
    }
}

function Get-DeathPath($Log) { return (Get-CachePath $Log).Replace('.json', '_deaths.json') }

# Only for the user's own kills, to save the hourly limit.
function Read-Deaths($Logs) {
    $q = ''
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $q += " r$($i): reportData { report(code: `"$($l.code)`") { fights(fightIDs: [$($l.fight)]) { startTime } deaths: table(dataType: Deaths, fightIDs: [$($l.fight)]) } }"
    }
    $d = Invoke-Wcl $q
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $rep = $d."r$i".report
        if (-not $rep -or -not $rep.deaths -or -not $rep.fights) { continue }
        $t0 = [double]@($rep.fights)[0].startTime
        $list = @(foreach ($e in @($rep.deaths.data.entries)) {
            if ($e -and $e.name -eq $l.name) {
                $by = if ($e.killingBlow -and $e.killingBlow.name) { $e.killingBlow.name } else { 'unknown' }
                @{ t = ([double]$e.timestamp - $t0) / 1000; by = $by }
            }
        })
        [IO.File]::WriteAllText((Get-DeathPath $l), (ConvertTo-Json @{ deaths = $list } -Depth 5 -Compress), $Utf8)
    }
}

function Add-Deaths($Logs) {
    Invoke-Batched @($Logs | Where-Object { -not (Test-Path (Get-DeathPath $_)) }) 5 'Read-Deaths'
    foreach ($l in $Logs) {
        $p = Get-DeathPath $l
        if (Test-Path $p) { $l.deaths = @((ConvertFrom-BigJson ([IO.File]::ReadAllText($p, $Utf8))).deaths | Where-Object { $_ } | Sort-Object { [double]$_.t }) }
    }
}

function Invoke-Batched($Logs, [int]$Size, [string]$Step) {
    for ($i = 0; $i -lt $Logs.Count; $i += $Size) {
        $part = @($Logs[$i..([Math]::Min($i + $Size, $Logs.Count) - 1)])
        try { & $Step $part }
        catch {
            $code = Get-StatusCode $_
            if ($code -eq 401 -or $code -eq 403) { throw }
            foreach ($one in $part) { try { & $Step @($one) } catch { Write-Host "  Skipped log $($one.code): $($_.Exception.Message)" -ForegroundColor DarkYellow } }
        }
        Write-Host ("`r  {0}: {1}/{2}   " -f $Step, [Math]::Min($i + $Size, $Logs.Count), $Logs.Count) -NoNewline
    }
    if ($Logs.Count) { Write-Host '' }
}

function Get-LogData($Logs) {
    $todo = @($Logs | Where-Object { -not (Test-Path (Get-CachePath $_)) })
    Invoke-Batched $todo 10 'Resolve-Actors'
    Invoke-Batched @($todo | Where-Object { $_.sid }) 4 'Read-Tables'
    foreach ($l in $Logs) {
        $p = Get-CachePath $l
        if (Test-Path $p) { $l.stats = ConvertFrom-BigJson ([IO.File]::ReadAllText($p, $Utf8)); $l }
    }
}

function Num($v) { return ([double]$v).ToString('0.##', $Inv) }
function Str($v) { return '"' + ([string]$v).Replace('\', '\\').Replace('"', '\"').Replace("`r", '').Replace("`n", ' ') + '"' }
function KillDate($ms) { return ([DateTime]'1970-01-01').AddMilliseconds([double]$ms).ToLocalTime().ToString('yyyy-MM-dd', $Inv) }
function SumOf($Table) { $t = 0.0; foreach ($v in $Table.Values) { $t += [double]$v }; return $t }

function Get-GroupLua($Logs) {
    $n = $Logs.Count
    $dps = 0.0; $cpm = 0.0; $dur = 0.0
    $c = @{}; $d = @{}; $u = @{}; $b = @{}; $bu = @{}
    foreach ($l in $Logs) {
        $s = $l.stats; $min = [double]$s.dur / 60
        $dps += $l.dps; $dur += [double]$s.dur; $cpm += (SumOf $s.cast) / $min
        $seen = @{}
        foreach ($k in $s.cast.Keys) { $c[$k] = [double]$c[$k] + [double]$s.cast.$k / $min; $seen[$k] = 1 }
        foreach ($k in $s.dmg.Keys)  { $d[$k] = [double]$d[$k] + [double]$s.dmg.$k / [double]$s.dur; $seen[$k] = 1 }
        foreach ($k in $seen.Keys)   { $u[$k] = [double]$u[$k] + 1 }
        foreach ($k in $s.buff.Keys) { $b[$k] = [double]$b[$k] + [double]$s.buff.$k; $bu[$k] = [double]$bu[$k] + 1 }
    }
    $o = "{n=$n,dps=$(Num ($dps/$n)),cpm=$(Num ($cpm/$n)),dur=$(Num ($dur/$n)),ab={"
    foreach ($k in ($u.Keys | Sort-Object)) {
        if ($u[$k] / $n -ge 0.1) { $o += "[$(Str $k)]={c=$(Num ([double]$c[$k]/$n)),d=$(Num ([double]$d[$k]/$n)),u=$(Num (100*$u[$k]/$n))}," }
    }
    $o += '},bu={'
    foreach ($k in ($bu.Keys | Sort-Object)) {
        if ($bu[$k] / $n -ge 0.5) { $o += "[$(Str $k)]={p=$(Num ($b[$k]/$n)),u=$(Num (100*$bu[$k]/$n))}," }
    }
    return $o + '}}'
}

function Get-MineLua($l) {
    $s = $l.stats; $min = [double]$s.dur / 60
    $o = "{date=$(Str (KillDate $l.start)),dps=$(Num $l.dps),pct=$(Num $l.pct),dur=$(Num $s.dur),tree=$(Str $s.tree),cpm=$(Num ((SumOf $s.cast)/$min)),ab={"
    $keys = @{}
    foreach ($k in $s.cast.Keys) { $keys[$k] = 1 }
    foreach ($k in $s.dmg.Keys) { $keys[$k] = 1 }
    foreach ($k in ($keys.Keys | Sort-Object)) { $o += "[$(Str $k)]={c=$(Num ([double]$s.cast.$k/$min)),d=$(Num ([double]$s.dmg.$k/[double]$s.dur))}," }
    $o += '},deaths={'
    foreach ($x in @($l.deaths)) { if ($x) { $o += "{t=$(Num $x.t),by=$(Str $x.by)}," } }
    $o += '},bu={'
    foreach ($k in ($s.buff.Keys | Sort-Object)) { $o += "[$(Str $k)]=$(Num $s.buff.$k)," }
    return $o + '}}'
}

function Get-BossFile($Id, [string]$Level) {
    if ($Level -eq 'Heroic') { return Join-Path $StateDir "boss_${Id}_heroic.lua" }
    return Join-Path $StateDir "boss_$Id.lua"
}

# Every finished boss is kept in its own file, so an interrupted run never loses the others.
function Save-Data {
    $lists = @{}
    foreach ($level in 'Mythic', 'Heroic') {
        $lists[$level] = @(foreach ($id in $script:BossIds) {
            $f = Get-BossFile $id $level
            if (Test-Path $f) { [IO.File]::ReadAllText($f, $Utf8) }
        }) -join ",`n"
    }
    if (-not ($lists.Mythic + $lists.Heroic)) { return }
    [void][IO.Directory]::CreateDirectory($DataDir)
    $toc = [IO.File]::ReadAllLines((Join-Path (Split-Path $PSScriptRoot -Parent) 'DevourerCompare.toc'))[0]
    [IO.File]::WriteAllText((Join-Path $DataDir 'DevourerCompare_Data.toc'), "$toc`n## Title: Devourer Compare (log data)`n## Notes: Written by the Devourer Compare updater.`n`nData.lua`n", $Utf8)
    $t = "-- Generated by Updater\Update.bat. Do not edit.`nDevourerCompareData={generated=$(Str (Get-Date).ToString('yyyy-MM-dd HH:mm', $Inv)),days=$($script:Cfg.Days),top=$($script:Cfg.TopCount),spec=$(Str $script:Cfg.SpecName),char=$(Str $script:Char),updater=$(Str (Join-Path $PSScriptRoot 'Update.bat')),stamp=$([long]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds),bosses={`n"
    $t += $lists.Mythic + "`n},heroic={`n" + $lists.Heroic + "`n}}`n"
    [IO.File]::WriteAllText((Join-Path $DataDir 'Data.lua'), $t, $Utf8)
}

try {
    if (-not (Test-Path $ConfigFile)) { Copy-Item (Join-Path $PSScriptRoot 'config.json') $ConfigFile }
    $script:Cfg = ConvertFrom-BigJson ([IO.File]::ReadAllText($ConfigFile, $Utf8))
    $Cfg = $script:Cfg
    Connect-Wcl
    $cutoff = ([DateTime]::UtcNow.AddDays(-[int]$Cfg.Days) - [DateTime]'1970-01-01').TotalMilliseconds
    $base = Invoke-Wcl "worldData { zone(id: $($Cfg.ZoneId)) { name encounters { id name } } } characterData { character(id: $($Cfg.CharacterId)) { name } }"
    if (-not $base.worldData.zone) { throw "Raid zone $($Cfg.ZoneId) was not found." }
    if (-not $base.characterData.character) { throw "Character $($Cfg.CharacterId) was not found." }
    $char = $base.characterData.character.name
    $script:Char = $char
    $script:BossIds = @($base.worldData.zone.encounters | ForEach-Object { $_.id })
    Write-Host "Comparing $char with the top $($Cfg.TopCount) $($Cfg.SpecName) logs of the last $($Cfg.Days) days" -ForegroundColor Cyan
    $only = @($Cfg.OnlyBosses | Where-Object { $_ })
    $levels = @($Cfg.Difficulties | Where-Object { $_ -eq 'Mythic' -or $_ -eq 'Heroic' })
    if (-not $levels.Count) { $levels = @('Mythic', 'Heroic') } # settings saved by older versions
    foreach ($level in $levels) {
        $diff = if ($level -eq 'Heroic') { 4 } else { 5 }
        foreach ($enc in @($base.worldData.zone.encounters)) {
            if ($only.Count -and $only -notcontains $enc.name) { continue }
            Write-Host "`n$($enc.name) ($level)" -ForegroundColor White

            $top = @()
            for ($page = 1; $page -le $MaxPages -and $top.Count -lt $Cfg.TopCount; $page++) {
                $r = (Invoke-Wcl "worldData { encounter(id: $($enc.id)) { characterRankings(className: `"$($Cfg.ClassName)`", specName: `"$($Cfg.SpecName)`", difficulty: $diff, metric: dps, page: $page) } }").worldData.encounter.characterRankings
                if ($r.error) { throw "Rankings: $($r.error)" }
                foreach ($x in @($r.rankings)) {
                    if ($top.Count -ge $Cfg.TopCount) { break }
                    if ($x -and $x.report -and $x.report.code -and [double]$x.startTime -ge $cutoff) {
                        $top += @{ name = $x.name; code = $x.report.code; fight = [int]$x.report.fightID; start = [double]$x.startTime; dps = [double]$x.amount }
                    }
                }
                if (-not $r.hasMorePages) { break }
            }
            Write-Host "  Found $($top.Count) recent top logs"

            $er = (Invoke-Wcl "characterData { character(id: $($Cfg.CharacterId)) { encounterRankings(encounterID: $($enc.id), difficulty: $diff, specName: `"$($Cfg.SpecName)`", metric: dps) } }").characterData.character.encounterRankings
            $mine = @()
            foreach ($x in @($er.ranks)) {
                if ($x -and $x.report -and $x.report.code -and (-not $x.spec -or $x.spec -eq $Cfg.SpecName)) {
                    $mine += @{ name = $char; code = $x.report.code; fight = [int]$x.report.fightID; start = [double]$x.startTime; dps = [double]$x.amount; pct = [double]$x.rankPercent }
                }
            }
            $mine = @($mine | Sort-Object { -$_.start } | Select-Object -First $Cfg.MyKills)
            Write-Host "  Found $($mine.Count) of your $($Cfg.SpecName) kills"

            $top = @(Get-LogData $top)
            $mine = @(Get-LogData $mine)
            Add-Deaths $mine
            $groups = [ordered]@{
                ALL  = $top
                T10  = @($top | Select-Object -First 10)
                ANN  = @($top | Where-Object { $_.stats.tree -eq 'ANN' })
                SCAR = @($top | Where-Object { $_.stats.tree -eq 'SCAR' })
            }
            $g = ''
            foreach ($k in $groups.Keys) { $set = @($groups[$k]); if ($set.Count) { $g += "$k=$(Get-GroupLua $set)," } }
            $m = @($mine | ForEach-Object { Get-MineLua $_ }) -join ','
            $lua = "{id=$($enc.id),name=$(Str $enc.name),groups={$g},mine={$m}}"
            [IO.File]::WriteAllText((Get-BossFile $enc.id $level), $lua, $Utf8)
            Save-Data
            Write-Host '  Ready in the addon' -ForegroundColor Green
        }
    }
    Write-Host "`nDone. Click Load new logs in the addon, or type /reload`nFirst time with this version? Restart WoW once instead." -ForegroundColor Green
} catch {
    Write-Host "`nStopped: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Finished bosses are saved. Running the updater again continues from there.'
    exit 1
}
