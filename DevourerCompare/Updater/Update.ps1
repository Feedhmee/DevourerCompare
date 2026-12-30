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
# Outside the form, a second effect with the same name counts the souls needed to enter it.
$MetaCounter = 1225789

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
            if ($e -and $e.name -and $e.guid -ne $MetaCounter) {
                $pct = [Math]::Min(100, [double]$e.totalUptime / 10 / $l.dur)
                if ($pct -gt [double]$buff[$e.name]) { $buff[$e.name] = $pct }
            }
        }
        if ($dmg.Count -eq 0) { continue }
        $out = @{ v = 2; dur = $l.dur; tree = (Get-Tree $dmg); dmg = $dmg; cast = $cast; buff = $buff }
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

function Get-ExtraPath($Log) { return (Get-CachePath $Log).Replace('.json', '_extra.json') }

# Talents, gear, stats and first casts. Only for a few logs per boss, to save the hourly limit.
function Read-Extra($Logs) {
    $q = ''
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $a = "fightIDs: [$($l.fight)], sourceID: $($l.sid)"
        $q += " r$($i): reportData { report(code: `"$($l.code)`") { fights(fightIDs: [$($l.fight)]) { startTime } sum: table(dataType: Summary, $a) cast: table(dataType: Casts, $a) events(dataType: Casts, $a, limit: 300) { data } } }"
    }
    $d = Invoke-Wcl $q
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $rep = $d."r$i".report
        if (-not $rep -or -not $rep.sum -or -not $rep.fights) { continue }
        $info = $rep.sum.data.combatantInfo
        $t0 = [double]@($rep.fights)[0].startTime
        # The cast table names the real casts; the event list also holds automatic effects.
        $names = @{}
        foreach ($e in @($rep.cast.data.entries)) { if ($e -and $e.guid) { $names["$($e.guid)"] = $e.name } }
        $open = @(foreach ($e in @($rep.events.data)) {
            if ($e -and $e.type -eq 'cast' -and $names.ContainsKey("$($e.abilityGameID)")) {
                $t = ([double]$e.timestamp - $t0) / 1000
                if ($t -le 30) { @{ t = $t; s = $names["$($e.abilityGameID)"] } }
            }
        })
        $gear = @(foreach ($g in @($info.gear)) {
            if ($g -and $g.id -and [int]$g.itemLevel -ge 100) {
                @{ id = [int]$g.id; n = $g.name; l = [int]$g.itemLevel; e = [bool]$g.permanentEnchant; o = [bool]$g.temporaryEnchant }
            }
        })
        $stats = @{}
        foreach ($k in 'Crit', 'Haste', 'Mastery', 'Versatility') { if ($info.stats.$k) { $stats[$k] = [double]$info.stats.$k.min } }
        $out = @{ tal = @(@($info.talentTree) | Where-Object { $_ } | ForEach-Object { [int]$_.id }); gear = $gear; stats = $stats; open = $open }
        [IO.File]::WriteAllText((Get-ExtraPath $l), (ConvertTo-Json $out -Depth 5 -Compress), $Utf8)
    }
}

function Add-Extra($Logs) {
    $todo = @($Logs | Where-Object { -not (Test-Path (Get-ExtraPath $_)) })
    Invoke-Batched @($todo | Where-Object { -not $_.sid }) 10 'Resolve-Actors'
    Invoke-Batched @($todo | Where-Object { $_.sid }) 3 'Read-Extra'
    foreach ($l in $Logs) {
        $p = Get-ExtraPath $l
        if (Test-Path $p) { $l.extra = ConvertFrom-BigJson ([IO.File]::ReadAllText($p, $Utf8)) }
    }
}

function Get-MetaPath($Log) { return (Get-CachePath $Log).Replace('.json', '_meta2.json') }

# What was cast during Void Metamorphosis. Needs every cast of the fight, so only for a few logs per boss.
function Read-Meta($Logs) {
    $q = ''
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $a = "fightIDs: [$($l.fight)], sourceID: $($l.sid)"
        $q += " r$($i): reportData { report(code: `"$($l.code)`") { fights(fightIDs: [$($l.fight)]) { startTime endTime } buff: table(dataType: Buffs, $a) cast: table(dataType: Casts, $a) events(dataType: Casts, $a, limit: 10000) { data nextPageTimestamp } } }"
    }
    $d = Invoke-Wcl $q
    for ($i = 0; $i -lt $Logs.Count; $i++) {
        $l = $Logs[$i]
        $rep = $d."r$i".report
        if (-not $rep -or -not $rep.fights -or -not $rep.buff -or -not $rep.cast -or -not $rep.events -or $rep.events.nextPageTimestamp) { continue }
        $t0 = [double]@($rep.fights)[0].startTime
        $t1 = [double]@($rep.fights)[0].endTime
        if ($t1 -le $t0) { continue }
        $aura = @($rep.buff.data.auras) | Where-Object { $_ -and $_.name -eq 'Void Metamorphosis' -and $_.guid -ne $MetaCounter } | Sort-Object { -[double]$_.totalUptime } | Select-Object -First 1
        if ($aura -and -not $aura.bands) { continue }
        $times = @(); $ms = 0.0
        if ($aura) {
            foreach ($w in @($aura.bands)) {
                $from = [Math]::Max($t0, [double]$w.startTime)
                $to = [Math]::Min($t1, [double]$w.endTime)
                if ($to -gt $from) { $times += @{ from = $from; to = $to; c = New-Object Collections.ArrayList }; $ms += $to - $from }
            }
        }
        $names = @{}
        foreach ($e in @($rep.cast.data.entries)) { if ($e -and $e.guid) { $names["$($e.guid)"] = $e.name } }
        $cast = @{}
        foreach ($e in @($rep.events.data)) {
            if (-not $e -or $e.type -ne 'cast' -or -not $names.ContainsKey("$($e.abilityGameID)")) { continue }
            $t = [double]$e.timestamp
            foreach ($w in $times) {
                if ($t -ge $w.from -and $t -le $w.to) {
                    $k = $names["$($e.abilityGameID)"]
                    $cast[$k] = [double]$cast[$k] + 1
                    [void]$w.c.Add([Math]::Round(($t - $w.from) / 1000, 1)); [void]$w.c.Add($k)
                    break
                }
            }
        }
        # The order of casts in each Metamorphosis: seconds since it started, then the spell, and so on.
        $seq = @(foreach ($w in $times) { @{ at = ($w.from - $t0) / 1000; len = ($w.to - $w.from) / 1000; c = @($w.c) } })
        $out = @{ dur = ($t1 - $t0) / 1000; n = $times.Count; sec = $ms / 1000; cast = $cast; seq = $seq }
        [IO.File]::WriteAllText((Get-MetaPath $l), (ConvertTo-Json $out -Depth 5 -Compress), $Utf8)
    }
}

# Logs saved before 1.8.0 have no order of casts. Only those in $WithOrder are read again for it.
function Add-Meta($Logs, $WithOrder) {
    foreach ($l in $Logs) { Read-SavedMeta $l }
    $todo = @($Logs | Where-Object { -not $_.meta }) + @($WithOrder | Where-Object { $_.meta -and $null -eq $_.meta.seq })
    Invoke-Batched @($todo | Where-Object { -not $_.sid }) 10 'Resolve-Actors'
    Invoke-Batched @($todo | Where-Object { $_.sid }) 3 'Read-Meta'
    foreach ($l in $todo) { Read-SavedMeta $l }
}

function Read-SavedMeta($Log) {
    $p = Get-MetaPath $Log
    if (Test-Path $p) { $Log.meta = ConvertFrom-BigJson ([IO.File]::ReadAllText($p, $Utf8)) }
}

function Get-OrderLua($Meta) {
    $o = 'seq={'
    foreach ($w in @($Meta.seq)) {
        if (-not $w) { continue }
        $c = @($w.c)
        $o += "{at=$(Num $w.at),len=$(Num $w.len),c={"
        for ($i = 0; $i + 1 -lt $c.Count; $i += 2) { $o += "$(Num $c[$i]),$(Str $c[$i + 1])," }
        $o += '}},'
    }
    return $o + '}'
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
        $label = @{ 'Resolve-Actors' = 'Finding players'; 'Read-Tables' = 'Reading logs'; 'Read-Deaths' = 'Reading your deaths'; 'Read-Extra' = 'Reading talents, gear and openers'; 'Read-Meta' = 'Reading Void Metamorphosis casts' }[$Step]
        Write-Host ("`r  {0}: {1}/{2}   " -f $label, [Math]::Min($i + $Size, $Logs.Count), $Logs.Count) -NoNewline
    }
    if ($Logs.Count) { Write-Host '' }
}

# Logs saved before 1.7.1 hold the longer of the form and its soul counter. Devour is only cast in the form,
# so with fewer Devours than Consumes the saved uptime may be the counter's, and the log has to be read again.
function Test-OldUptime($Stats) {
    return -not $Stats.v -and $Stats.buff.'Void Metamorphosis' -and [double]$Stats.cast.Devour -lt 0.9 * [double]$Stats.cast.Consume
}

function Read-Saved($Log) {
    $p = Get-CachePath $Log
    if (Test-Path $p) { $Log.stats = ConvertFrom-BigJson ([IO.File]::ReadAllText($p, $Utf8)) }
}

function Get-LogData($Logs) {
    foreach ($l in $Logs) { Read-Saved $l }
    $todo = @($Logs | Where-Object { -not $_.stats -or (Test-OldUptime $_.stats) })
    Invoke-Batched $todo 10 'Resolve-Actors'
    Invoke-Batched @($todo | Where-Object { $_.sid }) 4 'Read-Tables'
    foreach ($l in $todo) { Read-Saved $l }
    foreach ($l in $Logs) { if ($l.stats) { $l } }
}

function Num($v) { return ([double]$v).ToString('0.##', $Inv) }
function Str($v) { return '"' + ([string]$v).Replace('\', '\\').Replace('"', '\"').Replace("`r", '').Replace("`n", ' ') + '"' }
function KillDate($ms) { return ([DateTime]'1970-01-01').AddMilliseconds([double]$ms).ToLocalTime().ToString('yyyy-MM-dd', $Inv) }
function SumOf($Table) { $t = 0.0; foreach ($v in $Table.Values) { $t += [double]$v }; return $t }

function Get-GroupLua($Logs) {
    $n = $Logs.Count
    $dps = 0.0; $cpm = 0.0; $dur = 0.0; $il = 0.0
    $c = @{}; $d = @{}; $u = @{}; $b = @{}; $bu = @{}; $ta = @{}; $it = @{}; $ie = @{}; $in = @{}
    foreach ($l in $Logs) {
        $s = $l.stats; $min = [double]$s.dur / 60
        $dps += $l.dps; $il += [double]$l.ilvl; $dur += [double]$s.dur; $cpm += (SumOf $s.cast) / $min
        foreach ($x in @($l.tal)) { if ($x) { $ta[$x] = [double]$ta[$x] + 1 } }
        foreach ($x in @($l.gear)) {
            if ($x) { $it[$x.id] = [double]$it[$x.id] + 1; $in[$x.id] = $x.n; if ($x.e) { $ie[$x.id] = [double]$ie[$x.id] + 1 } }
        }
        $seen = @{}
        foreach ($k in $s.cast.Keys) { $c[$k] = [double]$c[$k] + [double]$s.cast.$k / $min; $seen[$k] = 1 }
        foreach ($k in $s.dmg.Keys)  { $d[$k] = [double]$d[$k] + [double]$s.dmg.$k / [double]$s.dur; $seen[$k] = 1 }
        foreach ($k in $seen.Keys)   { $u[$k] = [double]$u[$k] + 1 }
        foreach ($k in $s.buff.Keys) { $b[$k] = [double]$b[$k] + [double]$s.buff.$k; $bu[$k] = [double]$bu[$k] + 1 }
    }
    $o = "{n=$n,dps=$(Num ($dps/$n)),cpm=$(Num ($cpm/$n)),dur=$(Num ($dur/$n)),il=$(Num ($il/$n)),ab={"
    foreach ($k in ($u.Keys | Sort-Object)) {
        if ($u[$k] / $n -ge 0.1) { $o += "[$(Str $k)]={c=$(Num ([double]$c[$k]/$n)),d=$(Num ([double]$d[$k]/$n)),u=$(Num (100*$u[$k]/$n))}," }
    }
    $o += '},bu={'
    foreach ($k in ($bu.Keys | Sort-Object)) {
        if ($bu[$k] / $n -ge 0.5) { $o += "[$(Str $k)]={p=$(Num ($b[$k]/$n)),u=$(Num (100*$bu[$k]/$n))}," }
    }
    $o += '},tal={'
    foreach ($k in ($ta.Keys | Sort-Object)) { if ($ta[$k] / $n -ge 0.05) { $o += "[$k]=$(Num ([Math]::Round(100*$ta[$k]/$n)))," } }
    $o += '},it={'
    foreach ($k in ($it.Keys | Sort-Object)) {
        if ($it[$k] / $n -ge 0.08) { $o += "[$k]={n=$(Str $in[$k]),u=$(Num ([Math]::Round(100*$it[$k]/$n))),e=$(Num ([Math]::Round(100*[double]$ie[$k]/$it[$k])))}," }
    }
    return $o + '}}'
}

function Get-ExtraLua($Extra) {
    $o = 'tal={'
    foreach ($x in @($Extra.tal)) { if ($x) { $o += "[$x]=1," } }
    $o += '},gear={'
    foreach ($g in @($Extra.gear)) { if ($g) { $o += "{id=$($g.id),n=$(Str $g.n),l=$($g.l),e=$(if ($g.e) { 1 } else { 0 }),o=$(if ($g.o) { 1 } else { 0 })}," } }
    $o += '},stats={'
    foreach ($k in 'Crit', 'Haste', 'Mastery', 'Versatility') { if ($null -ne $Extra.stats.$k) { $o += "$k=$(Num $Extra.stats.$k)," } }
    $o += '},open={'
    foreach ($x in @($Extra.open)) { if ($x) { $o += "{t=$(Num $x.t),s=$(Str $x.s)}," } }
    return $o + '}'
}

# Averages of one or more logs. Rates count only the time inside Void Metamorphosis.
function Get-MetaLua($Metas) {
    $n = $Metas.Count
    $share = 0.0; $times = 0.0; $len = 0.0; $cpm = 0.0; $c = @{}; $u = @{}
    foreach ($x in $Metas) {
        $share += 100 * [double]$x.sec / [double]$x.dur
        $times += [double]$x.n
        if ([double]$x.sec -le 0) { continue }
        $len += [double]$x.sec / [double]$x.n
        $min = [double]$x.sec / 60
        $cpm += (SumOf $x.cast) / $min
        foreach ($k in $x.cast.Keys) { $c[$k] = [double]$c[$k] + [double]$x.cast.$k / $min; $u[$k] = [double]$u[$k] + 1 }
    }
    $o = "{k=$n,sh=$(Num ($share/$n)),n=$(Num ($times/$n)),len=$(Num ($len/$n)),cpm=$(Num ($cpm/$n)),ab={"
    foreach ($k in ($c.Keys | Sort-Object)) { $o += "[$(Str $k)]={c=$(Num ($c[$k]/$n)),u=$(Num (100*$u[$k]/$n))}," }
    return $o + '}}'
}

# Recent top players with nearly the same item level and fight length.
function Get-Similar($l, $Top) {
    foreach ($w in @(1, 0.2), @(2, 0.3)) {
        $set = @($Top | Where-Object { [Math]::Abs($_.ilvl - $l.ilvl) -le $w[0] -and [Math]::Abs([double]$_.stats.dur / [double]$l.stats.dur - 1) -le $w[1] })
        if ($set.Count -ge 5) { $l.close = $true; return $set }
    }
    # Nobody is really close, so take the 10 nearest. The addon says how near they are.
    $l.close = $false
    return @($Top | Sort-Object { [Math]::Abs($_.ilvl - $l.ilvl) / 2 + [Math]::Abs([double]$_.stats.dur / [double]$l.stats.dur - 1) / 0.3 } | Select-Object -First 10)
}

function Get-MineLua($l) {
    $s = $l.stats; $min = [double]$s.dur / 60
    $o = "{date=$(Str (KillDate $l.start)),ilvl=$(Num $l.ilvl),dps=$(Num $l.dps),pct=$(Num $l.pct),dur=$(Num $s.dur),tree=$(Str $s.tree),cpm=$(Num ((SumOf $s.cast)/$min)),ab={"
    $keys = @{}
    foreach ($k in $s.cast.Keys) { $keys[$k] = 1 }
    foreach ($k in $s.dmg.Keys) { $keys[$k] = 1 }
    foreach ($k in ($keys.Keys | Sort-Object)) { $o += "[$(Str $k)]={c=$(Num ([double]$s.cast.$k/$min)),d=$(Num ([double]$s.dmg.$k/[double]$s.dur))}," }
    $o += '},deaths={'
    foreach ($x in @($l.deaths)) { if ($x) { $o += "{t=$(Num $x.t),by=$(Str $x.by)}," } }
    $o += '},bu={'
    foreach ($k in ($s.buff.Keys | Sort-Object)) { $o += "[$(Str $k)]=$(Num $s.buff.$k)," }
    $o += '}'
    if ($l.key) { $o += ",key=$($l.key)" }
    if ($l.extra) { $o += ',' + (Get-ExtraLua $l.extra) }
    if ($l.meta) {
        $o += ',meta=' + (Get-MetaLua @($l.meta))
        if ($null -ne $l.meta.seq) { $o += ',order={' + (Get-OrderLua $l.meta) + '}' }
    }
    if ($l.similar) { $o += ",close=$(if ($l.close) { 1 } else { 0 }),sim=" + (Get-GroupLua $l.similar) }
    return $o + '}'
}

function Get-BossFile($Id, [string]$Level) {
    if ($Level -ne 'Mythic') { return Join-Path $StateDir "boss_${Id}_$($Level.ToLower()).lua" }
    return Join-Path $StateDir "boss_$Id.lua"
}

# Every finished boss is kept in its own file, so an interrupted run never loses the others.
function Save-Data {
    $lists = @{}
    foreach ($level in 'Mythic', 'Heroic', 'Keys') {
        $ids = if ($level -eq 'Keys') { $script:KeyIds } else { $script:BossIds }
        $lists[$level] = @(foreach ($id in $ids) {
            $f = Get-BossFile $id $level
            if (Test-Path $f) { [IO.File]::ReadAllText($f, $Utf8) }
        }) -join ",`n"
    }
    if (-not ($lists.Mythic + $lists.Heroic + $lists.Keys)) { return }
    [void][IO.Directory]::CreateDirectory($DataDir)
    $toc = [IO.File]::ReadAllLines((Join-Path (Split-Path $PSScriptRoot -Parent) 'DevourerCompare.toc'))[0]
    [IO.File]::WriteAllText((Join-Path $DataDir 'DevourerCompare_Data.toc'), "$toc`n## Title: Devourer Compare (log data)`n## Notes: Written by the Devourer Compare updater.`n`nData.lua`n", $Utf8)
    $t = "-- Generated by Updater\Update.bat. Do not edit.`nDevourerCompareData={generated=$(Str (Get-Date).ToString('yyyy-MM-dd HH:mm', $Inv)),days=$($script:Cfg.Days),top=$($script:Cfg.TopCount),spec=$(Str $script:Cfg.SpecName),char=$(Str $script:Char),updater=$(Str (Join-Path $PSScriptRoot 'Update.bat')),stamp=$([long]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds),bosses={`n"
    $t += $lists.Mythic + "`n},heroic={`n" + $lists.Heroic + "`n},keys={`n" + $lists.Keys + "`n}}`n"
    [IO.File]::WriteAllText((Join-Path $DataDir 'Data.lua'), $t, $Utf8)
}

# Finds the user's own kills and the recent top logs for one boss.
function Read-Rankings($Job) {
    $enc = $Job.enc
    $er = (Invoke-Wcl "characterData { character(id: $($Cfg.CharacterId)) { encounterRankings(encounterID: $($enc.id), difficulty: $($Job.diff), specName: `"$($Cfg.SpecName)`", metric: dps) } }").characterData.character.encounterRankings
    if ($er -and $er.error) { throw $er.error }
    $mine = @(foreach ($x in @($er.ranks)) {
        if ($x -and $x.report -and $x.report.code -and (-not $x.spec -or $x.spec -eq $Cfg.SpecName)) {
            $k = @{ name = $script:Char; code = $x.report.code; fight = [int]$x.report.fightID; start = [double]$x.startTime; dps = [double]$x.amount; pct = [double]$x.rankPercent; ilvl = [double]$x.bracketData }
            if ($Job.level -eq 'Keys') { $k.key = [int]$x.bracketData; $k.ilvl = 0 }
            $k
        }
    })
    $Job.mine = @($mine | Sort-Object { -$_.start } | Select-Object -First $Cfg.MyKills)
    Write-Host "  Found $($Job.mine.Count) of your $($Cfg.SpecName) $(if ($Job.level -eq 'Keys') { 'runs' } else { 'kills' })"

    # Mythic+ is compared at the level of the user's highest key. Bracket 1 is a +2 key.
    $bracket = ''
    if ($Job.level -eq 'Keys') {
        if (-not $Job.mine.Count) { $Job.top = @(); return }
        $key = ($Job.mine | ForEach-Object { $_.key } | Measure-Object -Maximum).Maximum
        $Job.key = [int]$key
        if ($key -ge 2) { $bracket = ", bracket: $($key - 1)" }
    }
    $top = @()
    for ($page = 1; $page -le $MaxPages -and $top.Count -lt $Job.count; $page++) {
        $r = (Invoke-Wcl "worldData { encounter(id: $($enc.id)) { characterRankings(className: `"$($Cfg.ClassName)`", specName: `"$($Cfg.SpecName)`", difficulty: $($Job.diff), metric: dps, page: $page, includeCombatantInfo: true$bracket) } }").worldData.encounter.characterRankings
        if ($r.error) { throw $r.error }
        foreach ($x in @($r.rankings)) {
            if ($top.Count -ge $Job.count) { break }
            if ($x -and $x.report -and $x.report.code -and [double]$x.startTime -ge $cutoff) {
                $ids = @{}
                $gear = @(foreach ($g in @($x.gear)) {
                    if ($g -and $g.id -and [int]$g.itemLevel -ge 100 -and -not $ids["$($g.id)"]) { $ids["$($g.id)"] = 1; @{ id = [int]$g.id; n = $g.name; e = [bool]$g.permanentEnchant } }
                })
                $top += @{ name = $x.name; code = $x.report.code; fight = [int]$x.report.fightID; start = [double]$x.startTime; dps = [double]$x.amount; ilvl = [double]$x.bracketData; gear = $gear; tal = @(@($x.talents) | Where-Object { $_ } | ForEach-Object { [int]$_.talentID }) }
            }
        }
        if (-not $r.hasMorePages) { break }
    }
    $Job.top = $top
    Write-Host "  Found $($top.Count) recent top logs$(if ($Job.key) { " of +$($Job.key) keys" })"
}

function Update-Boss($Job, [int]$Round) {
    $enc = $Job.enc
    $all = @($Job.top)
    $use = $all
    if ($Round -eq 1) {
        # Logs that are already saved cost nothing, so they are always used.
        $use = @(for ($i = 0; $i -lt $all.Count; $i++) { if ($i -lt 25 -or (Test-Path (Get-CachePath $all[$i]))) { $all[$i] } })
        $Job.waiting = $use.Count -lt $all.Count
    }
    $top = @(Get-LogData $use)
    $mine = @(Get-LogData @($Job.mine))
    Add-Deaths $mine
    $ann = @($top | Where-Object { $_.stats.tree -eq 'ANN' })
    $scar = @($top | Where-Object { $_.stats.tree -eq 'SCAR' })
    $newest = @($mine | Select-Object -First 3)
    $best = @(@($ann | Select-Object -First 1) + @($scar | Select-Object -First 1) | Where-Object { $_ })
    Add-Extra @($newest + $best)
    $metaSets = [ordered]@{}
    if ($Job.level -ne 'Keys') {
        foreach ($l in $newest) { $l.similar = @(Get-Similar $l $top) }
        # The best 5 of each hero tree the user played, or of both trees when one has too few logs.
        foreach ($l in $newest) {
            $tree = $l.stats.tree
            $set = @($top | Where-Object { $_.stats.tree -eq $tree } | Select-Object -First 5)
            if ($tree -eq 'OTHER' -or $set.Count -lt 3) { $tree = 'ALL'; $set = @($top | Select-Object -First 5) }
            $metaSets[$tree] = $set
        }
        $need = @($newest) + @(foreach ($k in $metaSets.Keys) { $metaSets[$k] })
        Add-Meta $need (@($newest) + @(foreach ($k in $metaSets.Keys) { $metaSets[$k] | Select-Object -First 1 }))
    }

    $groups = [ordered]@{ ALL = $top; T10 = @($top | Select-Object -First 10); ANN = $ann; SCAR = $scar }
    $g = ''
    foreach ($k in $groups.Keys) { $set = @($groups[$k]); if ($set.Count) { $g += "$k=$(Get-GroupLua $set)," } }
    $m = @($mine | ForEach-Object { Get-MineLua $_ }) -join ','
    $b = ''
    foreach ($l in $best) { if ($l.extra) { $b += "$($l.stats.tree)={name=$(Str $l.name),dps=$(Num $l.dps),$(Get-ExtraLua $l.extra)}," } }
    $v = ''
    foreach ($k in $metaSets.Keys) {
        $set = @($metaSets[$k] | Where-Object { $_.meta -and [double]$_.meta.sec -gt 0 } | ForEach-Object { $_.meta })
        if ($set.Count) { $v += "$k=$(Get-MetaLua $set)," }
    }
    $w = ''
    foreach ($k in $metaSets.Keys) {
        $l = $metaSets[$k] | Select-Object -First 1
        if ($l -and $l.meta -and $null -ne $l.meta.seq) { $w += "$k={name=$(Str $l.name),dps=$(Num $l.dps),$(Get-OrderLua $l.meta)}," }
    }
    $lua = "{id=$($enc.id),name=$(Str $enc.name)$(if ($Job.key) { ",key=$($Job.key)" }),groups={$g},best={$b},meta={$v},order={$w},mine={$m}}"
    [IO.File]::WriteAllText((Get-BossFile $enc.id $Job.level), $lua, $Utf8)
    Save-Data
    Write-Host '  Ready in the addon' -ForegroundColor Green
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
    $version = ([IO.File]::ReadAllLines((Join-Path (Split-Path $PSScriptRoot -Parent) 'DevourerCompare.toc')) -match '^## Version:') -replace '^## Version: *'
    Write-Host "Devourer Compare $version" -ForegroundColor Cyan
    Write-Host "Comparing $char with the top $($Cfg.TopCount) $($Cfg.SpecName) logs of the last $($Cfg.Days) days" -ForegroundColor Cyan
    $only = @($Cfg.OnlyBosses | Where-Object { $_ })
    $want = @($Cfg.Difficulties | Where-Object { $_ })
    if (-not $want.Count -or $Cfg.SettingsVersion -lt 2) { $want = @('Mythic', 'Heroic', 'Mythic+') } # older settings
    $keysTop = if ($Cfg.KeysTopCount) { [int]$Cfg.KeysTopCount } else { 30 }

    # The running Mythic+ season is found by name, so a new season needs no update.
    $script:KeyIds = @()
    $keyBosses = @()
    if ($want -contains 'Mythic+') {
        try {
            $zones = (Invoke-Wcl 'worldData { expansions { id zones { id name frozen encounters { id name } } } }').worldData.expansions
            $season = @(foreach ($x in @($zones)) { foreach ($z in @($x.zones)) { if ($z.name -match '^Mythic\+ Season \d+$' -and -not $z.frozen) { $z } } }) | Sort-Object { -[int]$_.id } | Select-Object -First 1
            if ($season) { $keyBosses = @($season.encounters); $script:KeyIds = @($keyBosses | ForEach-Object { $_.id }) }
        } catch { Write-Host "  Mythic+ skipped: $($_.Exception.Message)" -ForegroundColor DarkYellow }
    }

    $jobs = @()
    if ($want -contains 'Mythic')  { foreach ($e in @($base.worldData.zone.encounters)) { $jobs += @{ enc = $e; level = 'Mythic'; diff = 5; count = [int]$Cfg.TopCount } } }
    if ($want -contains 'Mythic+') { foreach ($e in $keyBosses) { $jobs += @{ enc = $e; level = 'Keys'; diff = 10; count = $keysTop } } }
    if ($want -contains 'Heroic')  { foreach ($e in @($base.worldData.zone.encounters)) { $jobs += @{ enc = $e; level = 'Heroic'; diff = 4; count = [int]$Cfg.TopCount } } }
    if ($only.Count) { $jobs = @($jobs | Where-Object { $only -contains $_.enc.name }) }
    $title = @{ Mythic = 'Mythic'; Heroic = 'Heroic'; Keys = 'Mythic+' }

    # First a quick look at everything with 25 logs each, then the rest.
    foreach ($round in 1, 2) {
        foreach ($job in $jobs) {
            $enc = $job.enc
            if ($round -eq 2 -and ($job.failed -or -not $job.waiting)) { continue }
            Write-Host "`n$($enc.name) ($($title[$job.level]))$(if ($round -eq 2) { ', remaining logs' })" -ForegroundColor White
            try {
                if ($round -eq 1) { Read-Rankings $job }
                Update-Boss $job $round
            } catch {
                $code = Get-StatusCode $_
                if ($code -eq 401 -or $code -eq 403 -or $code -eq 429) { throw }
                $job.failed = $true
                Write-Host "  Skipped: $($_.Exception.Message)" -ForegroundColor DarkYellow
            }
        }
    }
    Write-Host "`nDone. Click Load new logs in the addon, or type /reload`nFirst time with this version? Restart WoW once instead." -ForegroundColor Green
} catch {
    Write-Host "`nStopped: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Finished bosses are saved. Running the updater again continues from there.'
    exit 1
}
