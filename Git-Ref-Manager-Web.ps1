# Git Ref Manager - 本機 Web 控制台
# 純 PowerShell（HttpListener／http.sys），不需要管理者權限。
# 只綁 127.0.0.1；不push、不刪 ref；Submodule 僅依請求從本機來源初始化。
# 用法： .\Git-Ref-Manager-Web.ps1 [-Port 8756] [-OpenBrowser] [-ParentPid <pid>] [-DataDir <路徑>] [-HubOrigin <url>]
#   -Port       指定 port；沒指定時從 8756 往上找（最多 +20），都不行就請系統配一個空的 port
#   -HubOrigin  Hub 的實際網址（例如 http://127.0.0.1:8700），允許它嵌入本頁
#   -ParentPid  父行程（例如 Dev-Toolbox Hub）結束時自動關閉
#   -DataDir    覆寫資料夾（預設 %LOCALAPPDATA%\DevToolbox\git-ref-manager）
# 啟動成功時 stdout 會印出一行：READY http://127.0.0.1:<port>（之前可能有其他訊息，Hub 只認 READY 開頭的行）
# 子行程模式（主程序自動派用，不啟監聽）：
#   -ValidateOnce -InFile <req.json> -OutFile <res.json>   跑一次 Repo 驗證
#   -SubInitOnce  -InFile <req.json> -OutFile <res.json>   跑一次 Submodule 從 A 初始化
#   -JobOnce      -InFile <req.json> -OutDir <資料夾>       跑一個背景工作（預覽／同步／Fetch／Worktree）

param(
    [int]$Port = 8756,
    [switch]$OpenBrowser,
    [int]$ParentPid = 0,
    [string]$DataDir,
    [string]$HubOrigin,
    [switch]$ValidateOnce,
    [switch]$SubInitOnce,
    [switch]$JobOnce,
    [string]$InFile,
    [string]$OutFile,
    [string]$OutDir
)
$script:PortExplicit = $PSBoundParameters.ContainsKey('Port')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'GitRefCore.ps1')
Assert-Git
# 背景執行沒有人能輸入帳密：git 一律不跳提示，Fetch 遇到要登入就直接失敗（舊版會等輸入，整個服務卡住）
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'never'
$script:PsExe = try { (Get-Process -Id $PID).Path } catch { $null }
if (-not $script:PsExe) { $script:PsExe = 'powershell.exe' }

# ---------------- 驗證／初始化結果（路由與子行程共用，僅依賴 GitRefCore） ----------------

function Get-ValidateResult([pscustomobject]$b, [scriptblock]$Fetcher) {
    # Fetcher 可注入摘要來源（主迴圈快取命中路徑）；預設即時掃描（子行程模式）
    if (-not $Fetcher) { $Fetcher = { param($p, $isDst) Get-RepoSummary ([string]$p) (-not $isDst) } }
    $s = & $Fetcher ([string]$b.src)
    $errs = @()
    if (-not $s.ok) { $errs += "A：$($s.error)" }
    # 目的 Repo：dstList（陣列，可多個）或 dst（單一個，相容舊前端）
    $dstArr = @()
    if ($b.PSObject.Properties.Name -contains 'dstList') { $dstArr = @($b.dstList | ForEach-Object { [string]$_ }) }
    elseif (-not [string]::IsNullOrWhiteSpace($b.dst)) { $dstArr = @([string]$b.dst) }
    $dstResults = @()
    foreach ($dd in $dstArr) {
        if ([string]::IsNullOrWhiteSpace($dd)) { continue }
        $d = & $Fetcher $dd $true
        if (-not $d.ok) { $errs += "B（$dd）：$($d.error)" }
        $same = $null; $match = $null
        if ($s.ok -and $d.ok) {
            try {
                # 摘要已帶 commonDir（快取路徑免再跑 git）；舊形狀退回即時查詢
                $ca = if ($s.PSObject.Properties['commonDir'] -and [string]$s.commonDir) { [string]$s.commonDir } else { [string](Get-CommonDir $s.path) }
                $cb = if ($d.PSObject.Properties['commonDir'] -and [string]$d.commonDir) { [string]$d.commonDir } else { [string](Get-CommonDir $d.path) }
                $same = ($ca -eq $cb)
            } catch { $errs += "CommonDir 檢查失敗（$dd）：$($_.Exception.Message)" }
            $match = (Test-SameGitUrl $s.origin $d.origin)   # https／ssh、結尾 .git、大小寫不同都算同一個
        }
        $dstResults += [pscustomobject]@{ summary = $d; sameCommonDir = $same; originMatch = $match }
    }
    $first = $null
    if ($dstResults.Count -gt 0) { $first = $dstResults[0] }
    return [pscustomobject]@{
        src = $s
        dsts = $dstResults
        dst = $(if ($first) { $first.summary } else { $null })
        sameCommonDir = $(if ($first) { $first.sameCommonDir } else { $null })
        originMatch = $(if ($first) { $first.originMatch } else { $null })
        errors = $errs
    }
}

function Resolve-SubmoduleEntry {
    # 在多層 .gitmodules 中找相對路徑（slash 分隔，自 Super 起算）的 submodule 註冊名稱。
    # 注意：path 本身可含斜線（如 Features/FeaturesPkg），故先以整段路徑比對，
    # 找不到才把已註冊的 path 當作外層 superproject 遞迴往下找（外層須已初始化）。
    param([string]$Super, [string]$RelN)
    $gm = Join-Path $Super '.gitmodules'
    if (-not (Test-Path -LiteralPath $gm)) { return $null }
    $cfg = Invoke-Git -Repo $Super -GitArgs @('config', '-f', '.gitmodules', '--get-regexp', '^submodule\..*\.path$') -AllowFail
    if ($cfg.Code -ne 0) { return $null }
    $entries = @()
    foreach ($line in @($cfg.Lines)) {
        $v = ([string]$line).Trim()
        if ($v -notmatch '^submodule\.(.+)\.path\s+(.*)$') { continue }
        $entries += [pscustomobject]@{ Name = $matches[1]; Path = ([string]$matches[2]).Trim().Replace('\', '/') }
    }
    foreach ($e in $entries) {
        if ($e.Path -ieq $RelN) { return [pscustomobject]@{ Name = $e.Name; Super = $Super } }
    }
    foreach ($e in $entries) {
        if (-not $RelN.StartsWith($e.Path + '/', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $sub = Join-Path $Super ($e.Path.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $sub -PathType Container)) { continue }   # 外層未初始化：無法再往下找
        $r = Resolve-SubmoduleEntry -Super $sub -RelN $RelN.Substring($e.Path.Length + 1)
        if ($r) { return $r }
    }
    return $null
}

function Get-SubInitResult([pscustomobject]$b) {
    # 於 B 以「-c 覆寫該 submodule URL 為 A 本地路徑」跑 update --init：本地複製、不需要網路。
    # 僅處理被點擊的這一顆（不含其巢狀層）；巢狀層初始化後重新驗證，清單會再列出可處理。
    try {
        $src = ([string]$b.src).Trim(); $dst = ([string]$b.dst).Trim(); $rel = ([string]$b.path).Trim()
        if (-not $src -or -not $dst -or -not $rel) { return [pscustomobject]@{ ok = $false; message = '缺少 src / dst / path' } }
        $relN = ($rel -replace '\\', '/').Trim('/')
        if ($relN -match '(^|/)\.\.(/|$)' -or $relN -match '[a-zA-Z]:') { return [pscustomobject]@{ ok = $false; message = "路徑不合法：$rel" } }
        $rootA = $null; $rootB = $null
        try { $rootA = Get-GitRoot $src } catch { return [pscustomobject]@{ ok = $false; message = "A：$($_.Exception.Message)" } }
        try { $rootB = Get-GitRoot $dst } catch { return [pscustomobject]@{ ok = $false; message = "B：$($_.Exception.Message)" } }
        $entry = Resolve-SubmoduleEntry -Super $rootB -RelN $relN
        if (-not $entry) {
            return [pscustomobject]@{ ok = $false; message = "B 的 Submodule 註冊中找不到 $rel（若為巢狀層，請先初始化外層再重新驗證）" }
        }
        if ($entry.Super -ine $rootB) {
            # 巢狀層：update/config/status 都必須在直接所屬 superproject 執行，
            # 在 root 層跑會靜默不做事造成假成功。請使用者逐層初始化。
            return [pscustomobject]@{ ok = $false; message = "$rel 是巢狀 Submodule，請先初始化外層（$((Split-Path $entry.Super -Leaf))）後重新驗證，再逐顆處理" }
        }
        # 確認 B 目前未初始化（畫面顯示到點擊之間狀態可能已變）
        $stB = Invoke-Git -Repo $rootB -GitArgs @('submodule', 'status', '--recursive') -AllowFail
        $flagB = $null
        foreach ($line in @($stB.Lines)) {
            $v = [string]$line
            if ($v -notmatch '^([ +\-U])[0-9a-fA-F]{40,64}\s+(.+)$') { continue }
            $fl = $matches[1]
            $p = (($matches[2] -replace '\s+\([^)]*\)$', '')).Replace('\', '/')
            if ($p -ieq $relN) { $flagB = $fl; break }
        }
        if ($null -eq $flagB) { return [pscustomobject]@{ ok = $false; message = "B 的 Submodule 狀態沒有 $rel，請重新驗證" } }
        if ($flagB -ne '-') { return [pscustomobject]@{ ok = $false; message = "B 側 $rel 已是初始化狀態，請重新驗證" } }
        # A 必須已初始化，才有內容可複製（@() 要包住整條管線，否則無相符時得到 $null）
        $inA = @(Get-InitializedSubmodulePaths $rootA | Where-Object { $_.Replace('\', '/') -ieq $relN })
        if ($inA.Count -eq 0) { return [pscustomobject]@{ ok = $false; message = "A 側 $rel 也未初始化，無法作為初始化來源" } }
        $urlSrc = ((Join-Path $rootA ($relN.Replace('/', '\'))) -replace '\\', '/') -replace '/+$', ''
        $r = Invoke-Git -Repo $rootB -GitArgs @(
            '-c', 'protocol.file.allow=always',
            '-c', "submodule.$($entry.Name).url=$urlSrc",
            'submodule', 'update', '--init', '--', $relN
        ) -AllowFail
        $tail = (@($r.Lines) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Last 6) -join ' | '
        if ($r.Code -ne 0) { return [pscustomobject]@{ ok = $false; message = "git submodule update --init 失敗（exit $($r.Code)）：$tail" } }
        # -c 覆寫的 URL 不會寫入 .git/config（init 只把 .gitmodules 的 URL 持久化），
        # 未持久化時 submodule status 仍顯示 '-'（未初始化）。手動寫入 A 的本機 URL 完成註冊，
        # 順帶讓 s1 的 origin 指向 A（與提示訊息一致，使用者可自行改回）。
        $r2 = Invoke-Git -Repo $rootB -GitArgs @('config', "submodule.$($entry.Name).url", $urlSrc) -AllowFail
        if ($r2.Code -ne 0) {
            return [pscustomobject]@{ ok = $false; message = "已複製內容，但註冊 URL 寫入失敗（exit $($r2.Code)），請手動執行 git submodule init" }
        }
        # 讓這顆 Submodule 跟 B 自己 Fetch 的結果一樣：origin 改回 .gitmodules 的 URL（A 那顆另設的話跟 A 一致），
        # origin/* 換成 A 那顆的 origin/*。舊版讓 origin 一直指著 A 的本機資料夾，之後每次同步都被當成「origin 不同」而略過。
        $subA = Join-Path $rootA $relN
        $subB = Join-Path $rootB $relN
        $note = ''
        [void](Invoke-Git -Repo $rootB -GitArgs @('submodule', 'sync', '--', $relN) -AllowFail)
        $urlA = Get-OriginUrl $subA
        if ($urlA -and -not (Test-SameGitUrl $urlA (Get-OriginUrl $subB))) {
            [void](Invoke-Git -Repo $subB -GitArgs @('remote', 'set-url', 'origin', $urlA) -AllowFail)
        }
        $fa = Invoke-Git -Repo $subB -GitArgs @('-c', 'protocol.file.allow=always', 'fetch', '--no-tags', '--no-recurse-submodules', $subA,
            '+refs/remotes/origin/*:refs/remotes/origin/*', '^refs/remotes/origin/HEAD') -AllowFail
        if ($fa.Code -eq 0) {
            # 剛才從 A 本地分支複製來、但 A 的 origin 沒有的 origin/xxx 是這次操作產生的假追蹤分支，清掉
            $aNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($x in @(Get-Refs $subA @('refs/remotes/origin'))) { [void]$aNames.Add($x.Name) }
            $bRefs = @(Get-Refs $subB @('refs/remotes/origin'))
            foreach ($x in $bRefs) {
                if (-not $x.Symbolic -and -not $aNames.Contains($x.Name)) { [void](Invoke-Git -Repo $subB -GitArgs @('update-ref', '-d', $x.Name) -AllowFail) }
            }
            foreach ($x in $bRefs) {
                if ($x.Symbolic -and -not $aNames.Contains([string]$x.Symbolic)) { [void](Invoke-Git -Repo $subB -GitArgs @('update-ref', '--no-deref', '-d', $x.Name) -AllowFail) }
            }
        } else {
            $note = '；origin/* 沒能從 A 複製，之後請對這顆 Fetch 一次'
        }
        # 最終確認：該 path 的狀態旗標不應再是 '-'
        $st2 = Invoke-Git -Repo $rootB -GitArgs @('submodule', 'status', '--', $relN) -AllowFail
        foreach ($line in @($st2.Lines)) {
            if ([string]$line -match '^-\s*[0-9a-fA-F]{40,64}') {
                return [pscustomobject]@{ ok = $false; message = "初始化後 $relN 仍偵測為未初始化，請重新驗證或手動檢查" }
            }
        }
        return [pscustomobject]@{ ok = $true; message = "已在 B 從 A 初始化 $relN（origin 維持原本的遠端$note）" }
    } catch {
        return [pscustomobject]@{ ok = $false; message = "初始化異常：$($_.Exception.Message)" }
    }
}

# ---------------- 背景工作子行程（預覽／同步／Fetch／Worktree） ----------------
# 舊版把每個步驟放在主迴圈裡同步執行：一步跑多久服務就停多久，Fetch 遇到要帳密時整個服務卡死。
# 現在每個工作開一個短命子行程：log 逐行附加到 log.txt、進度寫 progress.json、結果寫 result.json，
# 主迴圈只負責讀檔回報；要停就把子行程整棵結束。

function Write-JsonFile([string]$Path, $Obj, [int]$Depth = 12) {
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Obj -Depth $Depth -Compress), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function New-ChildIo([string]$Dir) {
    return [pscustomobject]@{ Dir = $Dir; LogFile = (Join-Path $Dir 'log.txt'); Done = 0; Total = 0; Phase = ''; Enc = (New-Object System.Text.UTF8Encoding($false)) }
}

function Write-ChildLog($io, [string]$Msg) {
    if ([string]::IsNullOrWhiteSpace($Msg)) { return }
    $t = (Get-Date).ToString('HH:mm:ss')
    $lines = @(([string]$Msg) -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { "[$t] $_" })
    if ($lines.Count -eq 0) { return }
    [System.IO.File]::AppendAllText($io.LogFile, (($lines -join "`n") + "`n"), $io.Enc)
}

function Write-ChildProgress($io, [string]$Phase) {
    if ($PSBoundParameters.ContainsKey('Phase')) { $io.Phase = $Phase }
    try { Write-JsonFile (Join-Path $io.Dir 'progress.json') ([ordered]@{ done = [int]$io.Done; total = [int]$io.Total; phase = [string]$io.Phase }) } catch { }
}

function Get-UpdateChanges($Entry, [int]$Max = 100) {
    # 給畫面的明細：每個 Repo 最多 $Max 筆（完整清單留在 plan.json）
    $list = @($Entry.UpdateList)
    $out = @($list | Select-Object -First $Max | ForEach-Object {
        [ordered]@{ to = [string]$_.To; action = [string]$_.Action; old = [string]$_.OldId; new = [string]$_.ObjectId; note = [string]$_.Note }
    })
    return [ordered]@{ items = $out; more = [Math]::Max(0, $list.Count - $Max) }
}

function Invoke-PreviewChild($b, $io) {
    $src = [string]$b.src
    $dstArr = @($b.dstList | ForEach-Object { [string]$_ })
    $includeOrigin = [bool]$b.includeOrigin
    $includeHeads = [bool]$b.includeHeads
    $headsPrefix = [string]$b.headsPrefix
    $recurse = [bool]$b.recurse
    $overwrite = [bool]$b.overwrite
    $hasSubFilter = [bool]$b.hasSubFilter
    $subSet = @{}
    foreach ($q in @($b.submodules)) { if (-not [string]::IsNullOrWhiteSpace([string]$q)) { $subSet[([string]$q).ToLowerInvariant()] = $true } }
    $hp = if ($headsPrefix) { $headsPrefix } else { 'refs/sync/source-heads' }
    Write-ChildLog $io ("預覽：{0} → {1} 個目的 Repo（origin={2}、本地分支備份={3}{4}、Submodule={5}{6}{7}）" -f $src, $dstArr.Count, $includeOrigin, $includeHeads,
        $(if ($includeHeads) { "→$hp" } else { '' }), $recurse, $(if ($hasSubFilter) { "，勾選 $($subSet.Count) 個" } else { '' }), $(if ($overwrite) { '，B 較新／分岔也以 A 為準' } else { '' }))
    $timer = New-PhaseTimer
    $startMs = 0
    if ($b.issuedAt) { $startMs = [Math]::Max(0, [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - [long]$b.issuedAt) }
    # 剛驗證過的 Submodule 清單（主程序給的）直接沿用，不再掃一次
    $knownSubs = @{}
    foreach ($s in @($b.subLists)) { if ($s) { $knownSubs[[string]$s.path] = @($s.list) } }
    $shared = @{ Timer = $timer; Directions = (Read-DirectionCache ([string]$b.directionCache)); SrcRefs = @{} }
    $nCached = $shared.Directions.Count
    Write-ChildProgress $io '讀取 Repo'
    $rootA = try { Get-GitRoot $src } catch { throw "A：$($_.Exception.Message)" }
    $namespaces = @()
    if ($includeOrigin) { $namespaces += 'refs/remotes/origin' }
    if ($includeHeads) { $namespaces += 'refs/heads' }
    if ($namespaces.Count -eq 0) { throw '沒有選擇要同步的 Ref 類型（origin 分支或本地分支備份至少選一個）。' }
    $urlA = Get-OriginUrl $rootA
    $commonA = Get-CommonDir $rootA
    Add-PhaseTime $timer '讀 Repo 基本資訊'
    $subsA = @()
    $setA = @{}      # A 的 Submodule 設定（多個目的 Repo 共用）
    $scanned = 0
    if ($recurse) {
        Write-ChildProgress $io '讀取 Submodule'
        if (-not $knownSubs.ContainsKey($src)) { $scanned++ }
        $subsA = @(Get-InitializedSubmodulePaths $rootA $knownSubs[$src])
        Add-PhaseTime $timer '讀 Submodule 清單'
        Write-ChildLog $io "A 已初始化 Submodule：$($subsA.Count) 個"
    }
    # 先列出全部要比對的 Repo 配對，才知道總步數
    $perDst = @()
    $pairs = @()
    for ($di = 0; $di -lt $dstArr.Count; $di++) {
        $dRaw = $dstArr[$di]
        $pd = [ordered]@{ Dst = $dRaw; RootB = $null; Fatal = $null; OriginMismatch = $false; OriginA = $urlA; OriginB = $null; Entries = @(); Skipped = @() }
        $perDst += $pd
        $tag = "[B$($di + 1)]"
        $rootB = $null
        try { $rootB = Get-GitRoot $dRaw } catch { $pd.Fatal = $_.Exception.Message; Write-ChildLog $io "$tag 無法讀取目的 Repo：$($pd.Fatal)"; continue }
        if ($commonA -eq (Get-CommonDir $rootB)) { $pd.Fatal = 'A 與 B 共用同一個 Git Repository（Worktree），不需同步 Ref。'; Write-ChildLog $io "$tag $($pd.Fatal)"; continue }
        $urlB = Get-OriginUrl $rootB
        $pd.RootB = $rootB; $pd.OriginB = $urlB
        $pd.OriginMismatch = ($includeOrigin -and -not (Test-SameGitUrl $urlA $urlB))
        if ($pd.OriginMismatch) { Write-ChildLog $io "$tag 兩邊 origin 不同（A：$urlA ／ B：$urlB），預設不執行" }
        $pairs += [pscustomobject]@{ Di = $di; Label = '主 Repo'; SubA = $rootA; SubB = $rootB }
        if (-not $recurse) { continue }
        Add-PhaseTime $timer '讀 Repo 基本資訊'
        if (-not $knownSubs.ContainsKey($dRaw)) { $scanned++ }
        $subsB = @(Get-InitializedSubmodulePaths $rootB $knownSubs[$dRaw])
        Add-PhaseTime $timer '讀 Submodule 清單'
        $bMap = @{}
        foreach ($q in $subsB) { $bMap[$q.ToLowerInvariant()] = $q }
        $aSet = @{}
        foreach ($q in $subsA) { $aSet[$q.ToLowerInvariant()] = $true }
        foreach ($p in $subsA) {
            if ($p -like '*/.git/modules/*') { continue }
            $key = $p.ToLowerInvariant()
            if ($hasSubFilter -and -not $subSet.ContainsKey($key)) { $pd.Skipped += [ordered]@{ Path = $p; Reason = '沒有勾選' }; continue }
            if (-not $bMap.ContainsKey($key)) { $pd.Skipped += [ordered]@{ Path = $p; Reason = 'B 還沒初始化這個 Submodule' }; continue }
            $sa = Join-Path $rootA $p
            $sb = Join-Path $rootB $bMap[$key]
            if (-not $setA.ContainsKey($key)) { $setA[$key] = @{ Origin = (Get-OriginUrl $sa); Common = (Get-CommonDir $sa) } }
            $ua = $setA[$key].Origin
            $ub = Get-OriginUrl $sb
            if (-not (Test-SameGitUrl $ua $ub)) { $pd.Skipped += [ordered]@{ Path = $p; Reason = "兩邊 origin 不同（$ua ／ $ub），避免誤覆蓋" }; continue }
            if ($setA[$key].Common -eq (Get-CommonDir $sb)) { $pd.Skipped += [ordered]@{ Path = $p; Reason = '兩邊共用同一個 Submodule Repository，不需同步' }; continue }
            $pairs += [pscustomobject]@{ Di = $di; Label = "Submodule: $p"; SubA = $sa; SubB = $sb }
        }
        foreach ($q in $subsB) {
            if ($q -like '*/.git/modules/*') { continue }
            if ($hasSubFilter -and -not $subSet.ContainsKey($q.ToLowerInvariant())) { continue }
            if (-not $aSet.ContainsKey($q.ToLowerInvariant())) { $pd.Skipped += [ordered]@{ Path = $q; Reason = 'A 沒有這個 Submodule（只供參考）' } }
        }
    }
    Add-PhaseTime $timer '比對 Submodule 設定'
    $io.Total = $pairs.Count
    Write-ChildProgress $io '計算差異'
    $pairTimes = @()
    foreach ($pr in $pairs) {
        $t0 = $timer.Watch.Elapsed.TotalMilliseconds
        $m = Get-RefPairUpdates $pr.SubA $pr.SubB $namespaces $headsPrefix $overwrite $shared
        $pairTimes += [pscustomobject]@{ Di = $pr.Di; No = $pairTimes.Count; Main = ($pr.Label -eq '主 Repo'); Ms = $timer.Watch.Elapsed.TotalMilliseconds - $t0 }
        $perDst[$pr.Di].Entries += [ordered]@{ Label = $pr.Label; Src = $pr.SubA; Dst = $pr.SubB; UpdateList = @($m.UpdateList); Add = $m.Add; Update = $m.Update; Rewind = $m.Rewind; Conflicts = @($m.Conflicts) }
        $nc = @($m.Conflicts).Count
        Write-ChildLog $io ("[B{0}] {1}：新增 {2}、更新 {3}{4}{5}" -f ($pr.Di + 1), $pr.Label, $m.Add, $m.Update,
            $(if ($m.Rewind) { "（含以 A 為準覆蓋 $($m.Rewind)）" } else { '' }), $(if ($nc) { "、略過 $nc" } else { '' }))
        $io.Done++
        Write-ChildProgress $io
        Add-PhaseTime $timer '寫 log 與進度'
    }
    if ($shared.Directions.Count -ne $nCached) { Save-DirectionCache ([string]$b.directionCache) $shared.Directions }
    # 完整 plan（含每筆 ref）給套用用；畫面只拿摘要
    Write-JsonFile (Join-Path $io.Dir 'plan.json') ([ordered]@{ Src = $rootA; Namespaces = $namespaces; HeadsPrefix = $hp; PerDst = $perDst }) 14
    $gAdd = 0; $gUpd = 0; $gConf = 0; $gNewer = 0; $gDiv = 0; $gRew = 0
    $perJson = @()
    foreach ($pd in $perDst) {
        $tAdd = 0; $tUpd = 0; $tConf = 0; $tNewer = 0; $tDiv = 0; $tRew = 0
        $ents = @()
        foreach ($e in @($pd.Entries)) {
            $cs = @($e.Conflicts)
            $nNew = @($cs | Where-Object { $_.Kind -eq 'newer' }).Count
            $nDiv = @($cs | Where-Object { $_.Kind -eq 'diverged' }).Count
            $tAdd += $e.Add; $tUpd += $e.Update; $tConf += $cs.Count; $tNewer += $nNew; $tDiv += $nDiv; $tRew += [int]$e.Rewind
            $ents += [ordered]@{
                label = $e.Label; add = [int]$e.Add; update = [int]$e.Update; rewind = [int]$e.Rewind
                skipped = $cs.Count; newer = $nNew; diverged = $nDiv
                conflicts = @($cs | Select-Object -First 50 | ForEach-Object { [ordered]@{ to = [string]$_.To; reason = [string]$_.Reason; kind = [string]$_.Kind } })
                changes = (Get-UpdateChanges $e 100)
            }
        }
        if (-not $pd.Fatal -and -not $pd.OriginMismatch) { $gAdd += $tAdd; $gUpd += $tUpd; $gConf += $tConf; $gNewer += $tNewer; $gDiv += $tDiv; $gRew += $tRew }
        $perJson += [ordered]@{
            dst = $pd.Dst; root = $pd.RootB; fatal = $pd.Fatal
            originMismatch = [bool]$pd.OriginMismatch; originA = $pd.OriginA; originB = $pd.OriginB
            totalAdd = $tAdd; totalUpdate = $tUpd; totalConflict = $tConf; totalNewer = $tNewer; totalDiverged = $tDiv; totalRewind = $tRew
            entries = $ents
            skipped = @($pd.Skipped | ForEach-Object { "$($_.Path)：$($_.Reason)" })
        }
    }
    Write-ChildLog $io ("預覽完成：{0} 個目的 Repo，新增 {1}、更新 {2}、略過 {3}（origin 不同的目的 Repo 不算在內）" -f $dstArr.Count, $gAdd, $gUpd, $gConf)
    Add-PhaseTime $timer '整理結果'
    # 分段計時：只寫時間與次數，不寫路徑或 Repo 名稱，方便直接貼給別人看
    $gitN = [int]$script:GitStat.Count - $timer.StartGit
    $timing = @("預覽 $(Format-Seconds ($startMs + $timer.Last))：git $gitN 次、共 $(Format-Seconds ($script:GitStat.Ms - $timer.StartGitMs))；比對 $($pairs.Count) 組 Repo")
    $timing += "  啟動背景工作：$(Format-Seconds $startMs)"
    foreach ($k in $timer.Items.Keys) {
        $it = $timer.Items[$k]
        $extra = if ($k -eq '讀 Submodule 清單') { $(if ($scanned) { "，重新掃描 $scanned 個 Repo" } else { '，沿用驗證結果' }) } else { '' }
        $timing += "  ${k}：$(Format-Seconds $it.Ms)（git $($it.Git) 次$extra）"
    }
    foreach ($p in @($pairTimes | Sort-Object Ms -Descending | Select-Object -First 3)) {
        $timing += "  最慢的比對：B$($p.Di + 1) $(if ($p.Main) { '主 Repo' } else { "第 $($p.No + 1) 組（Submodule）" }) $(Format-Seconds $p.Ms)"
    }
    foreach ($line in $timing) { Write-ChildLog $io "計時 $line" }
    return [ordered]@{
        timing = $timing
        perDst = $perJson
        totalAdd = $gAdd; totalUpdate = $gUpd; totalConflict = $gConf; totalNewer = $gNewer; totalDiverged = $gDiv; totalRewind = $gRew
        mismatchCount = @($perDst | Where-Object { $_.OriginMismatch -and -not $_.Fatal }).Count
    }
}

function Invoke-ApplyChild($b, $io) {
    $plan = [System.IO.File]::ReadAllText([string]$b.planFile) | ConvertFrom-Json
    $force = [bool]$b.forceOrigin
    $run = @(); $skippedDst = @()
    foreach ($pd in @($plan.PerDst)) {
        if ($pd.Fatal) { continue }
        if ($pd.OriginMismatch -and -not $force) { $skippedDst += [string]$pd.Dst; Write-ChildLog $io "略過 $($pd.Dst)：origin 與 A 不同（沒有打開「origin 不同也執行」）"; continue }
        $run += $pd
    }
    # 1) 預覽之後兩邊有沒有變：A 動了會套到跟預覽不一樣的內容；B 動了可能被倒退。有變就停，請重新預覽。
    Write-ChildProgress $io '確認預覽仍有效'
    $stale = @()
    $cache = @{}
    $nsB = @('refs/remotes/origin', [string]$plan.HeadsPrefix)
    foreach ($pd in $run) {
        foreach ($e in @($pd.Entries)) {
            if (@($e.UpdateList).Count -eq 0) { continue }
            $ka = 'A|' + $e.Src
            if (-not $cache.ContainsKey($ka)) {
                $d = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
                foreach ($r in @(Get-Refs $e.Src @($plan.Namespaces))) { $d[$r.Name] = $r.ObjectId }
                $cache[$ka] = $d
            }
            $kb = 'B|' + $e.Dst
            if (-not $cache.ContainsKey($kb)) {
                $d = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
                foreach ($r in @(Get-Refs $e.Dst $nsB)) { $d[$r.Name] = $r.ObjectId }
                $cache[$kb] = $d
            }
            $da = $cache[$ka]; $db = $cache[$kb]
            foreach ($u in @($e.UpdateList)) {
                $nowA = $null; [void]$da.TryGetValue([string]$u.From, [ref]$nowA)
                if ($nowA -ne [string]$u.ObjectId) { $stale += "A $($e.Label)：$($u.From)"; continue }
                $nowB = $null; [void]$db.TryGetValue([string]$u.To, [ref]$nowB)
                if ([string]$nowB -ne [string]$u.OldId) { $stale += "B $($e.Label)：$($u.To)" }
            }
        }
    }
    if ($stale.Count -gt 0) {
        Write-ChildLog $io "預覽之後 Repo 有變動（$($stale.Count) 個 ref），這次不套用，請重新預覽："
        foreach ($x in ($stale | Select-Object -First 20)) { Write-ChildLog $io "  $x" }
        return [ordered]@{ stale = $true; staleCount = $stale.Count; applied = 0; failed = @(); skippedDsts = $skippedDst }
    }
    # 2) 套用
    $todo = @()
    foreach ($pd in $run) { foreach ($e in @($pd.Entries)) { if (@($e.UpdateList).Count -gt 0) { $todo += [pscustomobject]@{ Dst = $pd.Dst; Entry = $e } } } }
    $io.Total = $todo.Count
    Write-ChildProgress $io '套用'
    Write-ChildLog $io "開始套用：$($todo.Count) 個 Repo（目的 Repo $($run.Count) 個）"
    $applied = 0; $failed = @()
    foreach ($t in $todo) {
        $e = $t.Entry
        $tag = "[$($t.Dst) / $($e.Label)]"
        $n = @($e.UpdateList).Count
        Write-ChildLog $io "━━ $tag 同步 $n 個 Ref"
        $res = Invoke-RefPairSync -Src $e.Src -Dst $e.Dst -Updates @($e.UpdateList) -OnLog { param($m) Write-ChildLog $io $m }
        $applied += $res.Applied
        foreach ($f in @($res.Failed)) { $failed += "$tag $f" }
        Write-ChildLog $io "$tag 完成 $($res.Applied) 筆$(if (@($res.Failed).Count) { "，失敗 $(@($res.Failed).Count) 筆" })"
        $io.Done++
        Write-ChildProgress $io
    }
    $conf = @()
    foreach ($pd in $run) { foreach ($e in @($pd.Entries)) { foreach ($c in @($e.Conflicts)) { $conf += "[$($pd.Dst)] $($e.Label)：$($c.To)（$($c.Reason)）" } } }
    $skippedSubs = @()
    foreach ($pd in $run) { foreach ($s in @($pd.Skipped)) { $skippedSubs += "[$($pd.Dst)] $($s.Path)：$($s.Reason)" } }
    Write-ChildLog $io "全部完成：套用 $applied 筆，失敗 $($failed.Count) 筆，略過 $($conf.Count) 筆"
    return [ordered]@{ applied = $applied; failed = $failed; conflictSkipped = $conf.Count; conflicts = @($conf | Select-Object -First 200); skippedSubmodules = $skippedSubs; skippedDsts = $skippedDst }
}

function Invoke-FetchChild($b, $io) {
    $rootA = Get-GitRoot ([string]$b.repoA)
    $rootB = $null; $sameRepo = $false
    if (-not [string]::IsNullOrWhiteSpace([string]$b.repoB)) {
        $rootB = Get-GitRoot ([string]$b.repoB)
        if ((Get-CommonDir $rootA) -eq (Get-CommonDir $rootB)) {
            $sameRepo = $true
            Write-ChildLog $io "B 和 A 是同一個 Git Repository（Worktree），只 Fetch 一次"
            $rootB = $null
        }
    }
    $recurse = [bool]$b.recurse; $prune = [bool]$b.prune
    $targets = @(Get-FetchTargets $rootA $recurse | ForEach-Object { [pscustomobject]@{ Label = "A / $($_.Label)"; Path = $_.Path } })
    if ($rootB) { $targets += @(Get-FetchTargets $rootB $recurse | ForEach-Object { [pscustomobject]@{ Label = "B / $($_.Label)"; Path = $_.Path } }) }
    $io.Total = $targets.Count
    Write-ChildProgress $io 'Fetch'
    Write-ChildLog $io "Fetch 開始：共 $($targets.Count) 個 Repo（prune=$prune）"
    $failed = @()
    foreach ($t in $targets) {
        if (-not (Get-OriginUrl $t.Path)) { Write-ChildLog $io "[$($t.Label)] 沒有 origin，略過" }
        else {
            Write-ChildLog $io "[$($t.Label)] git fetch origin"
            $ga = @('fetch', '--no-recurse-submodules')
            if ($prune) { $ga += '--prune' }
            $ga += 'origin'
            $r = Invoke-Git -Repo $t.Path -GitArgs $ga -AllowFail
            foreach ($ln in @($r.Lines | Where-Object { $_ -and $_ -notmatch '^\s*$' } | Select-Object -Last 12)) { Write-ChildLog $io "  $ln" }
            if ($r.Code -ne 0) { $failed += "$($t.Label)（exit $($r.Code)）"; Write-ChildLog $io "[$($t.Label)] 失敗" }
            else { Write-ChildLog $io "[$($t.Label)] 完成" }
        }
        $io.Done++
        Write-ChildProgress $io
    }
    Write-ChildLog $io "Fetch 結束：$($targets.Count) 個 Repo，失敗 $($failed.Count) 個"
    return [ordered]@{ targets = $targets.Count; failed = $failed; sameRepo = $sameRepo }
}

function Invoke-WorktreeChild($b, $io) {
    $io.Total = 1
    Write-ChildProgress $io '建立 Worktree'
    Write-ChildLog $io "git worktree add -b $($b.branch) $($b.target) $($b.startingPoint)"
    $r = Invoke-Git -Repo ([string]$b.source) -GitArgs @('worktree', 'add', '-b', [string]$b.branch, [string]$b.target, [string]$b.startingPoint) -AllowFail
    foreach ($ln in @($r.Lines | Where-Object { $_ } | Select-Object -Last 10)) { Write-ChildLog $io "  $ln" }
    if ($r.Code -ne 0) { throw "建立 Worktree 失敗（exit $($r.Code)）" }
    $io.Done = 1
    Write-ChildLog $io "完成：$($b.target)"
    return [ordered]@{ target = [string]$b.target; branch = [string]$b.branch }
}

function Invoke-JobChild([string]$InFile, [string]$Dir) {
    $io = New-ChildIo $Dir
    $res = [ordered]@{ state = 'Done'; error = $null; result = $null }
    try {
        $b = [System.IO.File]::ReadAllText($InFile) | ConvertFrom-Json
        $res.result = switch ([string]$b.kind) {
            'sync-preview' { Invoke-PreviewChild $b $io }
            'sync-apply'   { Invoke-ApplyChild $b $io }
            'fetch'        { Invoke-FetchChild $b $io }
            'worktree'     { Invoke-WorktreeChild $b $io }
            default        { throw "未知的工作類型：$($b.kind)" }
        }
        if ($res.result -and $res.result.Contains('stale') -and $res.result.stale) { $res.state = 'Failed'; $res.error = 'planStale' }
        elseif ($res.result -and $res.result.Contains('failed') -and @($res.result.failed).Count -gt 0) {
            $res.state = 'Failed'; $res.error = "有 $(@($res.result.failed).Count) 筆失敗"
        }
    } catch {
        $res.state = 'Failed'
        $res.error = $_.Exception.Message
        Write-ChildLog $io "錯誤：$($_.Exception.Message)"
        foreach ($st in (($_.ScriptStackTrace -split "`n") | Select-Object -First 4)) { Write-ChildLog $io "  at $st" }
    }
    Write-ChildProgress $io
    Write-JsonFile (Join-Path $Dir 'result.json') $res 12
}

# ---- 子行程模式：跑一次、結果寫檔後結束（驗證、初始化、背景工作都是短命行程，不占主迴圈） ----
if ($JobOnce) {
    try { Invoke-JobChild $InFile $OutDir } catch { exit 1 }
    exit 0
}
if ($ValidateOnce -or $SubInitOnce) {
    $result = $null
    try {
        $in = if ($InFile -and (Test-Path -LiteralPath $InFile)) { [System.IO.File]::ReadAllText($InFile) } else { '{}' }
        $body = ConvertFrom-Json $in
        $result = if ($ValidateOnce) { Get-ValidateResult $body } else { Get-SubInitResult $body }
    } catch {
        $result = [pscustomobject]@{ ok = $false; message = "子行程錯誤：$($_.Exception.Message)" }
    }
    try {
        [System.IO.File]::WriteAllText($OutFile, (ConvertTo-Json $result -Depth 10 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    } catch { exit 1 }
    exit 0
}

# ---------------- 工具資訊與資料夾（Dev-Toolbox 規格 specVersion 1） ----------------
$script:ToolInfo = $null
try {
    $script:ToolInfo = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'tool.json')) | ConvertFrom-Json
} catch {
    $script:ToolInfo = [pscustomobject]@{ id = 'git-ref-manager'; name = 'Git Ref Manager'; version = '0.0.0' }
}
$script:StartedAt = Get-Date
# Hub（Dev-Toolbox）的位址：允許它嵌入本頁、也允許它送出的 Origin。
$script:HubPort = 8700
if ($env:DEVTOOLBOX_HUB_PORT -match '^\d{2,5}$') { $script:HubPort = [int]$env:DEVTOOLBOX_HUB_PORT }
if ($HubOrigin -match '^http://(127\.0\.0\.1|localhost):(\d{1,5})$') { $script:HubPort = [int]$matches[2] }
$script:HubOrigins = @("http://127.0.0.1:$($script:HubPort)", "http://localhost:$($script:HubPort)")
$script:MaxBodyChars = 1MB

function Resolve-DataDir([string]$Override) {
    # 優先順序：-DataDir > $env:DEVTOOLBOX_DATA\<id> > %LOCALAPPDATA%\DevToolbox\<id>
    $id = [string]$script:ToolInfo.id
    if (-not [string]::IsNullOrWhiteSpace($Override)) { return [System.IO.Path]::GetFullPath($Override) }
    if (-not [string]::IsNullOrWhiteSpace($env:DEVTOOLBOX_DATA)) { return (Join-Path $env:DEVTOOLBOX_DATA $id) }
    $base = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [Environment]::GetFolderPath('LocalApplicationData') }
    return (Join-Path (Join-Path $base 'DevToolbox') $id)
}

function Copy-LegacyData([string]$Target) {
    # 舊版把 profiles\ 與 job-history.jsonl 放在工具資料夾。第一次啟動時複製到新位置（不刪舊檔）。
    $oldProfiles = Join-Path $PSScriptRoot 'profiles'
    $newProfiles = Join-Path $Target 'profiles'
    if ((Test-Path -LiteralPath $oldProfiles -PathType Container) -and -not (Test-Path -LiteralPath $newProfiles)) {
        Copy-Item -LiteralPath $oldProfiles -Destination $newProfiles -Recurse
        Write-Host "已把舊的設定檔複製到 $newProfiles（原檔保留，確認無誤後可自行刪除）" -ForegroundColor Gray
    }
    $oldHistory = Join-Path $PSScriptRoot 'job-history.jsonl'
    $newHistory = Join-Path $Target 'history.jsonl'
    if ((Test-Path -LiteralPath $oldHistory -PathType Leaf) -and -not (Test-Path -LiteralPath $newHistory)) {
        Copy-Item -LiteralPath $oldHistory -Destination $newHistory
        Write-Host "已把舊的工作紀錄複製到 $newHistory（原檔保留）" -ForegroundColor Gray
    }
}

$script:DataDir = Resolve-DataDir $DataDir
if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }
try { Copy-LegacyData $script:DataDir } catch { Write-Warning "舊資料複製失敗：$($_.Exception.Message)" }

$script:Jobs = @{}
$script:NextJobId = 1
$script:Previews = @{}
$script:PreviewKeep = 5     # 只留最近幾份預覽（完整 plan 在磁碟上），舊的連檔案一起刪
$script:JobKeep = 100       # 記憶體裡最多留幾筆工作（與歷史紀錄上限一致）
$script:Job = $null
$script:JobRoot = Join-Path (Join-Path $(if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }) 'git-ref-mgr') 'jobs'
$script:NextJobPump = Get-Date

# Job 歷史落盤：每筆工作結束時附加寫入 jsonl，重啟服務後仍可追溯
$script:HistoryFile = Join-Path $script:DataDir 'history.jsonl'
$script:HistoryMax = 100
$script:History = New-Object 'System.Collections.Generic.List[object]'

function New-ManagerJob([string]$Kind) {
    $j = [pscustomobject]@{
        Id = $script:NextJobId
        Kind = $Kind
        State = 'Running'
        Lines = New-Object 'System.Collections.Generic.List[string]'
        Done = 0
        Total = 0
        Phase = ''
        Result = $null
        Error = $null
        StartedAt = (Get-Date).ToString('HH:mm:ss')
        StartedAtFull = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Meta = $null
        Saved = $false
        Proc = $null
        Dir = $null
        LogPos = [long]0
        PreviewKeys = $null
    }
    $script:NextJobId++
    $script:Jobs[[int]$j.Id] = $j
    $script:Job = $j
    return $j
}

function Job-Log($j, [string]$Msg) {
    if ([string]::IsNullOrWhiteSpace($Msg)) { return }
    $t = (Get-Date).ToString('HH:mm:ss')
    $j.Lines.Add("[$t] $Msg")
}

function Get-ActiveJob {
    if ($script:Job -and $script:Job.State -eq 'Running') { return $script:Job }
    return $null
}

function Start-ChildPs([string]$ArgLine) {
    # 子行程用跟自己同一個 PowerShell（powershell.exe 或 pwsh）；Windows 上不開視窗
    $exe = $script:PsExe
    $p = @{ FilePath = $exe; ArgumentList = $ArgLine; PassThru = $true }
    if ($env:OS -eq 'Windows_NT') { $p.WindowStyle = 'Hidden' }
    return Start-Process @p
}

function Start-JobChild($j, $Req) {
    $dir = Join-Path $script:JobRoot ([string]$j.Id)
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $j.Dir = $dir
    $Req.kind = $j.Kind
    $inFile = Join-Path $dir 'req.json'
    [System.IO.File]::WriteAllText($inFile, (ConvertTo-Json -InputObject $Req -Depth 10 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $argLine = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$PSCommandPath`" -JobOnce -InFile `"$inFile`" -OutDir `"$dir`""
    try { $j.Proc = Start-ChildPs $argLine }
    catch {
        $j.State = 'Failed'; $j.Error = "無法啟動背景工作：$($_.Exception.Message)"
        Job-Log $j $j.Error
        Complete-ManagerJob $j
    }
}

function Read-JobLogFile($j) {
    # 只讀到最後一個換行為止（半行留到下次），UTF-8 多位元組字不會被切開
    $f = Join-Path $j.Dir 'log.txt'
    if (-not (Test-Path -LiteralPath $f)) { return }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($f, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        if ($fs.Length -le $j.LogPos) { return }
        [void]$fs.Seek($j.LogPos, [System.IO.SeekOrigin]::Begin)
        $len = [int][Math]::Min($fs.Length - $j.LogPos, 4MB)
        $buf = New-Object byte[] $len
        $n = $fs.Read($buf, 0, $len)
        $last = [Array]::LastIndexOf($buf, [byte]10, $n - 1)
        if ($last -lt 0) { return }
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $last)
        $j.LogPos += ($last + 1)
        foreach ($ln in ($text -split "`n")) { if ($ln) { $j.Lines.Add($ln.TrimEnd("`r")) } }
        if ($j.Lines.Count -gt 8000) { $j.Lines.RemoveRange(0, ($j.Lines.Count - 6000)) }
    } catch { } finally { if ($fs) { $fs.Dispose() } }
}

function Read-JsonFileSafe([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json) } catch { return $null }
}

function Stop-ProcessTree($Proc) {
    if (-not $Proc) { return }
    try { if ($Proc.HasExited) { return } } catch { return }
    if ($env:OS -eq 'Windows_NT') {
        # powershell 5.1 的 Kill() 不會連帶結束 git 子行程
        try { & taskkill.exe /PID $Proc.Id /T /F 2>&1 | Out-Null } catch { }
    }
    try { if (-not $Proc.HasExited) { $Proc.Kill($true) } } catch { try { $Proc.Kill() } catch { } }
    try { [void]$Proc.WaitForExit(5000) } catch { }
}

function Complete-ManagerJob($j) {
    # 預覽是畫面自動跑的（改路徑、勾選就重算），不寫進歷史，以免把同步／Fetch 紀錄擠掉
    if (-not $j.Saved -and $j.Kind -ne 'sync-preview') { $j.Saved = $true; Save-JobHistory $j }
    # 預覽成功：登記 plan 給「執行同步」用；其他工作的暫存資料夾直接刪
    $keepDir = $false
    if ($j.Kind -eq 'sync-preview' -and $j.State -eq 'Done' -and $j.PreviewKeys) {
        $plan = Join-Path $j.Dir 'plan.json'
        if (Test-Path -LiteralPath $plan) {
            $mis = @()
            foreach ($d in @($j.Result.perDst)) { if ($d.originMismatch -and -not $d.fatal) { $mis += [string]$d.dst } }
            $script:Previews[[int]$j.Id] = [pscustomobject]@{ PlanFile = $plan; Dir = $j.Dir; Keys = $j.PreviewKeys; Mismatch = $mis; Src = [string]$j.Meta.src }
            $keepDir = $true
            $old = @($script:Previews.Keys | Sort-Object -Descending | Select-Object -Skip $script:PreviewKeep)
            foreach ($k in $old) {
                try { Remove-Item -LiteralPath $script:Previews[$k].Dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                $script:Previews.Remove($k)
            }
        }
    }
    if (-not $keepDir -and $j.Dir) { try { Remove-Item -LiteralPath $j.Dir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    $j.Proc = $null
    # 記憶體只留最近 N 筆工作（舊版 log 與預覽永遠不放）
    $ids = @($script:Jobs.Keys | Sort-Object -Descending)
    foreach ($k in ($ids | Select-Object -Skip $script:JobKeep)) { if ($script:Jobs[$k].State -ne 'Running') { $script:Jobs.Remove($k) } }
}

function Update-ActiveJob {
    $j = Get-ActiveJob
    if (-not $j -or -not $j.Proc) { return }
    Read-JobLogFile $j
    $pg = Read-JsonFileSafe (Join-Path $j.Dir 'progress.json')
    if ($pg) { $j.Done = [int]$pg.done; $j.Total = [int]$pg.total; $j.Phase = [string]$pg.phase }
    $exited = $true
    try { $exited = $j.Proc.HasExited } catch { $exited = $true }
    if (-not $exited) { return }
    Read-JobLogFile $j
    $res = Read-JsonFileSafe (Join-Path $j.Dir 'result.json')
    if ($res) {
        $j.State = [string]$res.state
        $j.Error = $res.error
        $j.Result = $res.result
    } else {
        $code = $null; try { $code = $j.Proc.ExitCode } catch { }
        $j.State = 'Failed'; $j.Error = "背景工作異常結束（exit $code）"
        Job-Log $j $j.Error
    }
    Complete-ManagerJob $j
}

function Stop-ManagerJob($j, [string]$Why = '已取消') {
    Stop-ProcessTree $j.Proc
    Read-JobLogFile $j
    $j.State = 'Cancelled'
    $j.Error = $Why
    Job-Log $j $Why
    Complete-ManagerJob $j
}

# ---- Job 歷史：落盤、載入 ----

function Save-JobHistory($j) {
    try {
        $logArr = @($j.Lines)
        if ($logArr.Count -gt 4000) { $logArr = $logArr[($logArr.Count - 4000)..($logArr.Count - 1)] }
        $rec = [ordered]@{
            id        = [int]$j.Id
            kind      = [string]$j.Kind
            state     = [string]$j.State
            startedAt = [string]$j.StartedAtFull
            endedAt   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            meta      = $j.Meta
            result    = $j.Result
            error     = $j.Error
            log       = $logArr
        }
        $json = ConvertTo-Json -InputObject $rec -Depth 8 -Compress
        [System.IO.File]::AppendAllText($script:HistoryFile, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $script:History.Add($rec) | Out-Null
        if ($script:History.Count -gt $script:HistoryMax) {
            # 超過上限：整檔重寫（暫存檔 + 原子改名），只留最近 N 筆
            $script:History.RemoveRange(0, $script:History.Count - $script:HistoryMax)
            $tmp = "$script:HistoryFile.tmp"
            $all = foreach ($h in $script:History) { ConvertTo-Json -InputObject $h -Depth 8 -Compress }
            [System.IO.File]::WriteAllLines($tmp, [string[]]$all, (New-Object System.Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $tmp -Destination $script:HistoryFile -Force
        }
    } catch {
        Write-Warning "Job 歷史寫入失敗：$($_.Exception.Message)"
    }
}

function Read-JobHistory {
    if (-not (Test-Path -LiteralPath $script:HistoryFile)) { return }
    $lines = $null
    try { $lines = [System.IO.File]::ReadAllLines($script:HistoryFile) }
    catch { Write-Warning "Job 歷史載入失敗：$($_.Exception.Message)"; return }
    $bad = 0
    foreach ($ln in $lines) {
        if ([string]::IsNullOrWhiteSpace($ln)) { continue }
        # 單行損毀（壞 JSON、壞 id）只跳過該行，不影響其餘紀錄
        try {
            $o = ConvertFrom-Json -InputObject $ln
            if (-not $o) { continue }
            $id = 0
            if (-not [int]::TryParse([string]$o.id, [ref]$id)) { continue }
            $script:History.Add($o) | Out-Null
            # 重建唯讀 Job 物件，讓 /api/jobs/{id} 對歷史 id 也可用
            $j = [pscustomobject]@{
                Id = $id
                Kind = [string]$o.kind
                State = [string]$o.state
                Lines = New-Object 'System.Collections.Generic.List[string]'
                Done = 0
                Total = 0
                Phase = ''
                Result = $o.result
                Error = [string]$o.error
                Proc = $null
                Dir = $null
                LogPos = [long]0
                PreviewKeys = $null
                StartedAt = [string]$o.startedAt
                StartedAtFull = [string]$o.startedAt
                Meta = $o.meta
                Saved = $true
            }
            if ($o.log) { foreach ($l in @($o.log)) { if ($l) { $j.Lines.Add([string]$l) | Out-Null } } }
            $script:Jobs[$id] = $j
            if ($id -ge $script:NextJobId) { $script:NextJobId = $id + 1 }
        } catch { $bad++; continue }
    }
    if ($bad -gt 0) { Write-Warning "Job 歷史有 $bad 行格式異常已略過。" }
}

function Get-HistorySummary($rec) {
    $res = $rec.result
    $failedCount = 0
    if ($null -ne $res.failed) { $failedCount = @($res.failed).Count }
    $skippedCount = 0
    if ($null -ne $res.skippedSubmodules) { $skippedCount = @($res.skippedSubmodules).Count }
    $createdCount = 0
    if ($null -ne $res.created) { $createdCount = @($res.created).Count }
    [ordered]@{
        id             = $rec.id
        kind           = [string]$rec.kind
        state          = [string]$rec.state
        startedAt      = [string]$rec.startedAt
        endedAt        = [string]$rec.endedAt
        error          = [string]$rec.error
        meta           = $rec.meta
        applied        = $res.applied
        failedCount    = $failedCount
        conflictSkipped = $res.conflictSkipped
        skippedCount   = $skippedCount
        targets        = $res.targets
        created        = $createdCount
        target         = $res.target
        branch         = $res.branch
        totalAdd       = $res.totalAdd
        totalUpdate    = $res.totalUpdate
        totalConflict  = $res.totalConflict
    }
}

function Get-PlanKeys($b, [string[]]$Dsts, [string]$HeadsPrefix) {
    # 預覽與套用要比對的條件：任何一項不同，套用就要求重新預覽
    $hasSub = ($b.PSObject.Properties.Name -contains 'submodules')
    $subs = '*'
    if ($hasSub) { $subs = (@(@($b.submodules) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).ToLowerInvariant() }) | Sort-Object) -join "`n" }
    return @{
        Dsts = (@(@($Dsts) | Where-Object { $_ } | ForEach-Object { Get-NormalizedRepoKey $_ } | Select-Object -Unique) | Sort-Object) -join "`n"
        Subs = $subs
        HeadsPrefix = [string]$HeadsPrefix
        Origin = [string][bool]$b.includeOrigin
        Heads = [string][bool]$b.includeHeads
        Recurse = [string][bool]$b.recurse
        Overwrite = [string][bool]$b.overwrite
    }
}

# ---------------- HTTP 基礎 ----------------

function Read-ClientRequest($hctx) {
    # HttpListener（Windows 內建 http.sys）已處理好連線；這裡只轉成路由使用的格式。
    # 不自己開 socket：有些電腦的端點防護會切斷 powershell.exe 自己開的連線（ERR_CONNECTION_RESET）。
    $r = $hctx.Request
    $headers = @{}
    foreach ($k in @($r.Headers.AllKeys)) { if ($k) { $headers[$k.ToLowerInvariant()] = [string]$r.Headers[$k] } }
    $body = ''
    if ($r.HasEntityBody) {
        $sr = New-Object System.IO.StreamReader($r.InputStream, [System.Text.Encoding]::UTF8)
        $buf = New-Object char[] 65536
        $sb = New-Object System.Text.StringBuilder
        while ($true) {
            $n = $sr.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            [void]$sb.Append($buf, 0, $n)
            if ($sb.Length -gt $script:MaxBodyChars) { break }   # 超過上限：Test-RequestAllowed 會回 413
        }
        $sr.Dispose()
        $body = $sb.ToString()
    }
    [pscustomobject]@{ Method = [string]$r.HttpMethod; RawUrl = [string]$r.RawUrl; Headers = $headers; Body = $body }
}

function Send-Response($hctx, [int]$code, [string]$contentType, [byte[]]$bodyBytes) {
    if (-not $bodyBytes) { $bodyBytes = [byte[]]@() }
    # 安全標頭（TOOL-SPEC 第 5 節）：禁止 MIME 猜測、只允許自己與 Hub 嵌入、不送 Referer
    $csp = "frame-ancestors 'self' $($script:HubOrigins -join ' ')"
    $resp = $hctx.Response
    try {
        $resp.StatusCode = $code
        $resp.ContentType = $contentType
        $resp.KeepAlive = $false
        $resp.Headers.Add('Cache-Control', 'no-store')
        $resp.Headers.Add('X-Content-Type-Options', 'nosniff')
        $resp.Headers.Add('Content-Security-Policy', $csp)
        $resp.Headers.Add('Referrer-Policy', 'no-referrer')
        # 請瀏覽器給這個 origin 獨立的執行緒：工具之間、工具和 Hub 不會互相拖慢
        $resp.Headers.Add('Origin-Agent-Cluster', '?1')
        $resp.ContentLength64 = $bodyBytes.Length
        if ($bodyBytes.Length -gt 0) { $resp.OutputStream.Write($bodyBytes, 0, $bodyBytes.Length) }
    } finally {
        try { $resp.OutputStream.Close() } catch { }
        try { $resp.Close() } catch { }
    }
}

function Send-Text($ctx, [int]$code, [string]$text) {
    $ctx.Code = $code
    $ctx.Type = 'text/plain; charset=utf-8'
    $ctx.Bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
}

function Send-JsonRaw($ctx, $obj, [int]$code = 200) {
    $ctx.Code = $code
    $ctx.Type = 'application/json; charset=utf-8'
    $ctx.Bytes = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $obj -Depth 10 -Compress))
}

function Read-JsonBody($req) {
    if ([string]::IsNullOrWhiteSpace($req.Body)) { return [pscustomobject]@{} }
    try { return ConvertFrom-Json $req.Body } catch { throw "JSON 格式錯誤：$($_.Exception.Message)" }
}

# ---------------- 背景待辦請求（validate／subinit：子行程＋延遲回覆） ----------------
# 主程序只負責接收與派工：長 git 操作交給短命子行程，連線保持開啟；
# 主迴圈每輪 Poll 子行程，結束後才把結果寫回對應連線，其間照常接新請求。
$script:PendingOps = New-Object 'System.Collections.Generic.List[object]'
$script:OpTmpDir = Join-Path $(if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }) 'git-ref-mgr'
$script:ValMaxParallel = 3        # 驗證子行程併行上限（超出的排隊）
$script:ValTimeoutSec = 120
$script:InitTimeoutSec = 1200     # Submodule 初始化從本機複製，大顆也綽綽有餘
$script:SummaryCache = New-SummaryCache 8   # 驗證摘要短效快取：重整瞬間的重複驗證直接回覆（UI Enter 繞過）
$script:SubLists = @{}      # 最近驗證到的 Submodule 清單，預覽直接沿用（按「重新預覽」會重掃）
$script:SubListTtlSec = 120
$script:RepoMutation = [datetime]::MinValue  # 最近一次 Repo 狀態變更（subinit 結案）：之前派出的驗證不回灌快取

function Set-SubList($Summary) {
    if ($null -eq $Summary -or -not $Summary.ok -or -not $Summary.submodulesOk) { return }
    $script:SubLists[(Get-NormalizedRepoKey ([string]$Summary.path))] = [pscustomobject]@{ List = @($Summary.submodulePaths); At = (Get-Date) }
}

function Get-SubLists([string[]]$Paths) {
    # 給預覽子行程的清單；沒有或太舊的不給，子行程會自己掃
    $out = @()
    foreach ($p in $Paths) {
        $e = $script:SubLists[(Get-NormalizedRepoKey $p)]
        if ($e -and ((Get-Date) - $e.At).TotalSeconds -le $script:SubListTtlSec) { $out += [ordered]@{ path = $p; list = @($e.List) } }
    }
    return ,$out
}

function Seed-ValidateCache($op, [string]$Json) {
    # 子行程跑完的摘要餵回主迴圈快取：同波次其他輸入框／數秒內的同路徑驗證
    # 不再重複開子行程；失敗摘要（ok=false）不進快取。
    # 掃描派工早於最後一次 Repo 變更（subinit）→ 資料已過期，晚到也不准覆寫。
    if ($null -ne $op -and $op.Issued -lt $script:RepoMutation) { return }
    try { $r = $Json | ConvertFrom-Json } catch { return }
    if ($null -eq $r) { return }
    Set-CachedSummary $script:SummaryCache $r.src
    Set-SubList $r.src
    foreach ($d in @($r.dsts)) { if ($null -ne $d -and $null -ne $d.summary) { Set-CachedSummary $script:SummaryCache $d.summary; Set-SubList $d.summary } }
}

function Test-PendingSubInit {
    foreach ($op in $script:PendingOps) { if ($op.Kind -eq 'subinit') { return $true } }
    return $false
}

function Get-PendingValidateCount {
    $n = 0
    foreach ($op in $script:PendingOps) { if ($op.Kind -eq 'validate') { $n++ } }
    return $n
}

function Start-PendingOp([string]$Kind, $ctx, [string]$payload) {
    if (-not (Test-Path -LiteralPath $script:OpTmpDir)) { New-Item -ItemType Directory -Path $script:OpTmpDir | Out-Null }
    $gid = [guid]::NewGuid().ToString('N')
    $op = [pscustomobject]@{
        Kind     = $Kind
        Ctx      = $ctx
        ReqFile  = (Join-Path $script:OpTmpDir "$gid.in.json")
        OutFile  = (Join-Path $script:OpTmpDir "$gid.out.json")
        Proc     = $null
        Deadline = $null
        Issued   = (Get-Date)   # 派工時間：與 RepoMutation 比對，淘汰跨越狀態變更的過期 seed
    }
    [System.IO.File]::WriteAllText($op.ReqFile, $payload, (New-Object System.Text.UTF8Encoding($false)))
    [void]$script:PendingOps.Add($op)
    $ctx.Deferred = $true   # 註冊成功後才標記：Handle-Client 不回覆、不關閉
}

function Start-PendingProc($op) {
    $mode = if ($op.Kind -eq 'validate') { '-ValidateOnce' } else { '-SubInitOnce' }
    $timeoutSec = if ($op.Kind -eq 'validate') { $script:ValTimeoutSec } else { $script:InitTimeoutSec }
    $argLine = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$PSCommandPath`" $mode -InFile `"$($op.ReqFile)`" -OutFile `"$($op.OutFile)`""
    $op.Proc = Start-ChildPs $argLine
    $op.Deadline = (Get-Date).AddSeconds($timeoutSec)
}

function Complete-PendingOp($op, [int]$code, [string]$json) {
    if ($op.Kind -eq 'subinit') {
        # subinit 會動到 B 的 Submodule 初始化態（失敗/逾時也可能已部分寫盤）：
        # 標記 Repo 變更並淘汰 B 的快取摘要，不依賴前端 force 重驗補破洞。
        $script:RepoMutation = Get-Date
        try {
            $rq = [System.IO.File]::ReadAllText($op.ReqFile) | ConvertFrom-Json
            if ($null -ne $rq -and -not [string]::IsNullOrWhiteSpace([string]$rq.dst)) {
                Remove-CachedSummary $script:SummaryCache ([string]$rq.dst)
                $script:SubLists.Remove((Get-NormalizedRepoKey ([string]$rq.dst)))
            }
        } catch { }   # 請求檔讀不到就只記 mutation，不影響結案
    }
    [void]$script:PendingOps.Remove($op)
    try {
        $bytes = if ($json) { [System.Text.Encoding]::UTF8.GetBytes($json) } else { [byte[]]@() }
        Send-Response $op.Ctx.Http $code 'application/json; charset=utf-8' $bytes
    } catch { }   # 客戶端可能已離線（Send-Response 會自己關閉回應）
    foreach ($f in @($op.ReqFile, $op.OutFile)) {
        try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Invoke-PendingOps {
    if ($script:PendingOps.Count -eq 0) { return }
    # 1) 有缺口的排隊項啟動（subinit 同時只會有一筆，由路由把關）
    $running = 0
    foreach ($op in $script:PendingOps) { if ($op.Kind -eq 'validate' -and $op.Proc) { $running++ } }
    foreach ($op in $script:PendingOps.ToArray()) {   # PS 5.1：@() 包 List 會拋 Argument types do not match，必須 ToArray()
        if ($op.Proc) { continue }
        try {
            if ($op.Kind -eq 'validate' -and $running -ge $script:ValMaxParallel) { continue }
            Start-PendingProc $op
            if ($op.Kind -eq 'validate') { $running++ }
        } catch {
            Complete-PendingOp $op 500 (ConvertTo-Json ([pscustomobject]@{ error = "無法啟動子行程：$($_.Exception.Message)" }) -Depth 5 -Compress)
        }
    }
    # 2) 已結束（或逾時）者寫回回覆
    foreach ($op in $script:PendingOps.ToArray()) {   # PS 5.1：@() 包 List 會拋 Argument types do not match，必須 ToArray()
        if (-not $op.Proc) { continue }   # 仍在排隊，或已於步驟 1 失敗結案
        $exited = $true
        try { $exited = $op.Proc.HasExited } catch { $exited = $true }
        if (-not $exited) {
            if ((Get-Date) -gt $op.Deadline) {
                try { $op.Proc.Kill(); [void]$op.Proc.WaitForExit(5000) } catch { }
                Complete-PendingOp $op 504 (ConvertTo-Json ([pscustomobject]@{ error = '操作逾時，已終止子行程' }) -Depth 5 -Compress)
            }
            continue
        }
        $json = $null
        try { if (Test-Path -LiteralPath $op.OutFile) { $json = [System.IO.File]::ReadAllText($op.OutFile) } } catch { $json = $null }
        if ($json) {
            if ($op.Kind -eq 'validate') { try { Seed-ValidateCache $op $json } catch { } }   # 餵主迴圈快取（失敗/解析不了靜略過，絕不拖垮主迴圈）
            Complete-PendingOp $op 200 $json
        }
        else { Complete-PendingOp $op 500 (ConvertTo-Json ([pscustomobject]@{ error = '操作未產生結果（子行程異常結束）' }) -Depth 5 -Compress) }
    }
}

# ---------------- 設定檔（profiles\<名稱>.json；_last.json＝上次設定） ----------------
$script:ProfileDir = Join-Path $script:DataDir 'profiles'
$script:ProfileLast = '_last'

function Test-ProfileName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name.Length -gt 60) { return $false }
    if ($Name -match '[\\/:*?"<>|]' -or $Name.Contains('..')) { return $false }
    if ($Name.StartsWith('.') -or $Name.StartsWith('_')) { return $false }   # 底線與點開頭保留（_last 等）
    if ($Name -match '^(con|prn|aux|nul|com[1-9]|lpt[1-9])$') { return $false }   # Windows 保留裝置名
    return $true
}

function Get-ProfilePath([string]$Name) {
    if ($Name -eq $script:ProfileLast) { return Join-Path $script:ProfileDir '_last.json' }
    Join-Path $script:ProfileDir "$Name.json"
}

function Read-ProfileFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $txt = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($txt)) { return $null }
    try { return ConvertFrom-Json $txt } catch { return $null }
}

function Write-ProfileFile([string]$Path, $Obj) {
    if (-not (Test-Path -LiteralPath $script:ProfileDir)) { New-Item -ItemType Directory -Path $script:ProfileDir | Out-Null }
    $json = ConvertTo-Json $Obj -Depth 12
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-UiFile([string]$path) {
    $map = @{
        '/'          = 'index.html'
        '/index.html' = 'index.html'
        '/app.js'   = 'app.js'
        '/tb-standalone-update.js' = 'tb-standalone-update.js'
        '/style.css' = 'style.css'
        '/ui-kit.css' = 'ui-kit.css'
        '/tb-theme.js' = 'tb-theme.js'
        '/tb-icons.js' = 'tb-icons.js'
        '/tb-dirpicker.js' = 'tb-dirpicker.js'
        '/tb-kit.js' = 'tb-kit.js'
    }
    if (-not $map.ContainsKey($path)) { return $null }
    $file = Join-Path (Join-Path $PSScriptRoot 'ui') $map[$path]
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    $type = switch ($map[$path]) {
        'index.html' { 'text/html; charset=utf-8' }
        'app.js'    { 'application/javascript; charset=utf-8' }
        'tb-standalone-update.js' { 'application/javascript; charset=utf-8' }
        'style.css' { 'text/css; charset=utf-8' }
        'ui-kit.css' { 'text/css; charset=utf-8' }
        'tb-theme.js' { 'application/javascript; charset=utf-8' }
        'tb-icons.js' { 'application/javascript; charset=utf-8' }
        'tb-dirpicker.js' { 'application/javascript; charset=utf-8' }
        'tb-kit.js' { 'application/javascript; charset=utf-8' }
    }
    [pscustomobject]@{ Type = $type; Bytes = [System.IO.File]::ReadAllBytes($file) }
}

# ---------------- API 路由 ----------------

function Route-Request($req, $ctx) {
    $u = $req.RawUrl -split '\?'
    $path = $u[0]
    $query = @{}
    if ($u.Count -gt 1) {
        foreach ($kv in ($u[1] -split '&')) {
            $p = $kv -split '=', 2
            if ($p[0]) { $query[$p[0]] = [System.Uri]::UnescapeDataString($p[1]) }
        }
    }

    if ($req.Method -eq 'GET' -and $path -notlike '/api/*') {
        $f = Get-UiFile $path
        if ($f) { $ctx.Code = 200; $ctx.Type = $f.Type; $ctx.Bytes = $f.Bytes; return }
        Send-Text $ctx 404 'Not Found'
        return
    }

    switch ($path) {
        '/api/standalone-update' {
            if ($req.Method -ne 'POST') { Send-Text $ctx 405 'Method Not Allowed'; return }
            $body = Read-JsonBody $req
            if ($ParentPid -gt 0) {
                # 由 Hub 啟動：檢查時回報「由 Hub 管理、沒有獨立更新」，不回 403 以免瀏覽器記錄錯誤；開啟更新仍拒絕
                if ($body.action -eq 'check') { Send-JsonRaw $ctx @{ ok = $true; update = $null; managed = $true }; return }
                Send-Text $ctx 403 '請從 Hub 更新工具。'; return
            }
            $updater = Join-Path $PSScriptRoot 'Standalone-Update.ps1'
            if ($body.action -eq 'check') {
                $result = & $updater -Action Check | ConvertFrom-Json
                Send-JsonRaw $ctx $result
                return
            }
            if ($body.action -ne 'open' -or [string]$body.version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
                Send-Text $ctx 400 '更新請求格式不正確。'
                return
            }
            & $updater -Action Open -Version $body.version
            Send-JsonRaw $ctx @{ ok = $true }
            return
        }
        '/api/health' {
            Send-JsonRaw $ctx ([pscustomobject]@{
                ok = $true
                id = [string]$script:ToolInfo.id
                version = [string]$script:ToolInfo.version
                pid = $PID
                port = $Port
                uptimeSec = [int]((Get-Date) - $script:StartedAt).TotalSeconds
            })
            return
        }

        '/api/info' {
            Send-JsonRaw $ctx ([pscustomobject]@{ ok = $true; tool = $script:ToolInfo; dataDir = $script:DataDir })
            return
        }
        '/api/shutdown' {
            # Hub 停止工具時先請工具自己結束（回應送出後主迴圈結束並關閉監聽），沒有這條 Hub 會等 5 秒後強制結束
            if ($req.Method -ne 'POST') { Send-Text $ctx 405 'Method Not Allowed'; return }
            $script:ShutdownRequested = $true
            Send-JsonRaw $ctx ([pscustomobject]@{ ok = $true; result = [pscustomobject]@{ closing = $true } })
            return
        }

        '/api/state' {
            $act = Get-ActiveJob
            Send-JsonRaw $ctx ([pscustomobject]@{
                server = 'Git-Ref-Manager'
                version = [string]$script:ToolInfo.version
                port = $Port
                busy = [bool]$act
                activeJobId = $(if ($act) { $act.Id } else { $null })
                activeJob = $(if ($act) { [pscustomobject]@{ id = $act.Id; kind = $act.Kind; done = [int]$act.Done; total = [int]$act.Total; phase = [string]$act.Phase; startedAt = $act.StartedAtFull } } else { $null })
                activeValidations = Get-PendingValidateCount
                subInitBusy = Test-PendingSubInit
            })
            return
        }

        '/api/validate' {
            # 長驗證交子行程：註冊延遲回覆後立刻返回，主迴圈照常接 browse／其他驗證
            $body = Read-JsonBody $req   # 先檢查 JSON 格式（格式錯誤仍同步報錯）
            $payload = if ([string]::IsNullOrWhiteSpace($req.Body)) { '{}' } else { $req.Body }
            if (-not [bool]$body.force) {
                # 突發去重：src 與所有 dst 數秒內才掃過就同步回覆（重整瞬間多框
                # 同路徑不再重複開子行程）；任一缺摘要或 body.force 仍走子行程實扫。
                # 檢查與重建共用同一批取到的摘要（$map），不會因兩次查詢剛好跨過 TTL 而拿到空摘要。
                $map = @{}
                $srcSum = Get-CachedSummary $script:SummaryCache ([string]$body.src)
                $allHit = ($null -ne $srcSum)
                if ($allHit) { $map[(Get-NormalizedRepoKey ([string]$body.src))] = $srcSum }
                $pathsCheck = @()
                if ($body.PSObject.Properties.Name -contains 'dstList') { $pathsCheck = @($body.dstList | ForEach-Object { [string]$_ }) }
                elseif (-not [string]::IsNullOrWhiteSpace($body.dst)) { $pathsCheck = @([string]$body.dst) }
                foreach ($p in $pathsCheck) {
                    if ([string]::IsNullOrWhiteSpace($p)) { continue }   # 空 dst 驗證端本來就跳過
                    $sum = Get-CachedSummary $script:SummaryCache $p
                    if ($null -eq $sum) { $allHit = $false; break }
                    $map[(Get-NormalizedRepoKey $p)] = $sum
                }
                if ($allHit) {
                    $cached = Get-ValidateResult $body { param($p) $k = Get-NormalizedRepoKey ([string]$p); if ($map.ContainsKey($k)) { $map[$k] } else { $null } }
                    Send-JsonRaw $ctx $cached
                    return
                }
            }
            Start-PendingOp 'validate' $ctx $payload
            return
        }

        '/api/subs/status' {
            # 送出預覽／一鍵同步前的輕量比對：每個 Repo 只跑一次 git submodule status
            # （不掃分支、不算工作目錄狀態），單趟百毫秒級，直接在主迴圈同步回覆。
            # 上限 8 個路徑，避免極端情境卡住接單。
            $b = Read-JsonBody $req
            $paths = @($b.paths) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -First 8
            if (-not $paths.Count) { Send-Text $ctx 400 '缺少 paths'; return }
            $items = @()
            foreach ($p in $paths) {
                try {
                    $root = Get-GitRoot ([string]$p)
                    $subs = Get-SubmoduleStatusList $root   # 失敗回 $null：對前端維持空清單（與舊行為一致）
                    if ($null -eq $subs) { $subs = @() }
                    $items += [pscustomobject]@{ path = [string]$p; ok = $true; subs = @($subs) }
                } catch {
                    $items += [pscustomobject]@{ path = [string]$p; ok = $false; error = $_.Exception.Message }
                }
            }
            Send-JsonRaw $ctx ([pscustomobject]@{ items = $items })
            return
        }

        '/api/submodule/init-from-a' {
            # 把 A 已初始化的 Submodule 以本地複製方式初始化到 B（離線；只處理點擊的這一顆）
            $b = Read-JsonBody $req
            $rel = ([string]$b.path).Trim()
            if ([string]::IsNullOrWhiteSpace([string]$b.src) -or [string]::IsNullOrWhiteSpace([string]$b.dst) -or -not $rel) {
                Send-Text $ctx 400 '缺少 src / dst / path'; return
            }
            if ($rel -match '(^|[/\\])\.\.([/\\]|$)' -or $rel -match '[a-zA-Z]:') { Send-Text $ctx 400 '路徑不合法'; return }
            if (Get-ActiveJob) { Send-Text $ctx 409 '有工作在進行中，請等它結束再初始化'; return }
            if (Test-PendingSubInit) { Send-Text $ctx 409 '已有 Submodule 初始化進行中，請稍候'; return }
            $payload = if ([string]::IsNullOrWhiteSpace($req.Body)) { '{}' } else { $req.Body }
            Start-PendingOp 'subinit' $ctx $payload
            return
        }

        '/api/profiles' {
            # 設定檔清單（不含 _last），依名稱排序
            $items = @()
            if (Test-Path -LiteralPath $script:ProfileDir) {
                foreach ($f in @(Get-ChildItem -LiteralPath $script:ProfileDir -Filter '*.json' | Sort-Object Name)) {
                    if ($f.Name -eq '_last.json' -or $f.Name -like '*.tmp') { continue }
                    $items += [pscustomobject]@{
                        name  = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
                        mtime = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                    }
                }
            }
            Send-JsonRaw $ctx ([pscustomobject]@{
                items   = $items
                hasLast = Test-Path -LiteralPath (Get-ProfilePath $script:ProfileLast) -PathType Leaf
            })
            return
        }

        '/api/profiles/get' {
            if (-not $query.ContainsKey('name')) { Send-Text $ctx 400 '缺少 name'; return }
            $n = [string]$query['name']
            if (-not ($n -eq $script:ProfileLast) -and -not (Test-ProfileName $n)) { Send-Text $ctx 400 '設定檔名稱不合法'; return }
            $o = Read-ProfileFile (Get-ProfilePath $n)
            if (-not $o) { Send-Text $ctx 404 '找不到此設定檔'; return }
            Send-JsonRaw $ctx ([pscustomobject]@{ name = $n; savedAt = [string]$o.savedAt; data = $o.data })
            return
        }

        '/api/profiles/save' {
            $b = Read-JsonBody $req
            $n = [string]$b.name
            if (-not (Test-ProfileName $n)) {
                Send-JsonRaw $ctx ([pscustomobject]@{ error = '設定檔名稱不合法：不可為空白或包含 \ / : * ? " < > |，不可用底線或句點開頭' }) 400; return
            }
            if ($null -eq $b.data) { Send-Text $ctx 400 '缺少 data'; return }
            if ($req.Body.Length -gt 200000) { Send-Text $ctx 400 '設定資料過大'; return }
            $path = Get-ProfilePath $n
            $existed = Test-Path -LiteralPath $path -PathType Leaf
            Write-ProfileFile $path ([ordered]@{ savedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); name = $n; data = $b.data })
            Send-JsonRaw $ctx ([pscustomobject]@{ ok = $true; existed = $existed })
            return
        }

        '/api/profiles/last' {
            # GET 讀取上次設定；POST 由前端自動記錄（debounce）
            if ($req.Method -eq 'GET') {
                $o = Read-ProfileFile (Get-ProfilePath $script:ProfileLast)
                Send-JsonRaw $ctx ([pscustomobject]@{ data = $(if ($o) { $o.data } else { $null }) })
                return
            }
            $b = Read-JsonBody $req
            if ($null -eq $b.data) { Send-Text $ctx 400 '缺少 data'; return }
            if ($req.Body.Length -gt 200000) { Send-Text $ctx 400 '設定資料過大'; return }
            Write-ProfileFile (Get-ProfilePath $script:ProfileLast) ([ordered]@{ savedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); data = $b.data })
            Send-JsonRaw $ctx ([pscustomobject]@{ ok = $true })
            return
        }

        '/api/profiles/delete' {
            $b = Read-JsonBody $req
            $n = [string]$b.name
            if (-not (Test-ProfileName $n)) { Send-Text $ctx 400 '設定檔名稱不合法'; return }
            $path = Get-ProfilePath $n
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Send-Text $ctx 404 '找不到此設定檔'; return }
            Remove-Item -LiteralPath $path -Force
            Send-JsonRaw $ctx ([pscustomobject]@{ ok = $true })
            return
        }

        '/api/browse' {
            $b = Read-JsonBody $req
            if ($b.scan) {
                # 缺欄位時補預設（[int]$null 會轉成 0，會把掃描打成空清單）
                $dep = if ($b.depth) { [int]$b.depth } else { 2 }
                $lim = if ($b.limit) { [int]$b.limit } else { 50 }
                $r = Browse-Filesystem -Path ([string]$b.path) -Scan -Depth $dep -Limit $lim
                Send-JsonRaw $ctx ([pscustomobject]@{ repos = @($r.repos) })
                return
            }
            $r = Browse-Filesystem -Path ([string]$b.path)
            Send-JsonRaw $ctx $r
            return
        }

        '/api/sync/preview' {
            if (Get-ActiveJob) { Send-Text $ctx 409 'SERVER_BUSY'; return }
            if (Test-PendingSubInit) { Send-Text $ctx 409 'SUBINIT_BUSY'; return }
            $b = Read-JsonBody $req
            $src = ([string]$b.src).Trim()
            if (-not $src) { Send-Text $ctx 400 '沒有來源 Repo'; return }
            # 目的 Repo：dstList（陣列，可多個）或 dst（單一個，相容舊前端）。去重時斜線方向、大小寫、結尾斜線都視為同一個
            $dstArr = @()
            if ($b.PSObject.Properties.Name -contains 'dstList') { $dstArr = @($b.dstList | ForEach-Object { ([string]$_).Trim() }) }
            elseif (-not [string]::IsNullOrWhiteSpace($b.dst)) { $dstArr = @(([string]$b.dst).Trim()) }
            $seenDst = @{}; $dstClean = @()
            foreach ($dd in $dstArr) {
                if ([string]::IsNullOrWhiteSpace($dd)) { continue }
                # 能解析成 Git 根目錄就用根目錄比（同一個 Repo 的子資料夾也算重複）；解析不了交給背景工作回報錯誤
                $k = try { Get-NormalizedRepoKey (Get-GitRoot $dd) } catch { Get-NormalizedRepoKey $dd }
                if ($seenDst.ContainsKey($k)) { continue }
                $seenDst[$k] = $true; $dstClean += $dd
            }
            $dstArr = @($dstClean)
            if ($dstArr.Count -eq 0) { Send-Text $ctx 400 '未指定任何目的 Repo'; return }
            $headsPrefix = ''
            if ($b.PSObject.Properties.Name -contains 'headsPrefix') {
                try { $headsPrefix = Test-RefPrefixFormat ([string]$b.headsPrefix) }
                catch { Send-Text $ctx 400 $_.Exception.Message; return }
            }
            $hasSubFilter = ($b.PSObject.Properties.Name -contains 'submodules')
            $subs = @()
            if ($hasSubFilter) { $subs = @($b.submodules | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ }) }
            $keys = Get-PlanKeys $b $dstArr $headsPrefix
            $j = New-ManagerJob 'sync-preview'
            $j.Meta = [ordered]@{ src = $src; dsts = @($dstArr) }
            $j.PreviewKeys = $keys
            Start-JobChild $j ([ordered]@{
                src = $src; dstList = @($dstArr); includeOrigin = [bool]$b.includeOrigin; includeHeads = [bool]$b.includeHeads
                headsPrefix = $headsPrefix; recurse = [bool]$b.recurse; overwrite = [bool]$b.overwrite
                hasSubFilter = $hasSubFilter; submodules = $subs
                subLists = (Get-SubLists (@($src) + $dstArr))
                directionCache = (Join-Path $script:DataDir 'direction-cache.txt')
                issuedAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            })
            Send-JsonRaw $ctx ([pscustomobject]@{ jobId = $j.Id })
            return
        }

        '/api/sync/apply' {
            if (Get-ActiveJob) { Send-Text $ctx 409 'SERVER_BUSY'; return }
            if (Test-PendingSubInit) { Send-Text $ctx 409 'SUBINIT_BUSY'; return }
            $b = Read-JsonBody $req
            $pid2 = [int]$b.jobId
            if (-not $script:Previews.ContainsKey($pid2)) { Send-JsonRaw $ctx ([pscustomobject]@{ error = 'planStale'; reason = 'missing' }) 400; return }
            $p = $script:Previews[$pid2]
            # 畫面上的選項與預覽時不同（目的 Repo、Submodule 勾選、origin／本地分支、命名空間、覆蓋規則）→ 請重新預覽
            $hp = ''
            try { $hp = Test-RefPrefixFormat ([string]$b.headsPrefix) } catch { Send-Text $ctx 400 $_.Exception.Message; return }
            $dstNow = @(@($b.dstList | ForEach-Object { ([string]$_).Trim() }) | Where-Object { $_ })
            $now = Get-PlanKeys $b $dstNow $hp
            foreach ($k in @('Dsts', 'Subs', 'HeadsPrefix', 'Origin', 'Heads', 'Recurse', 'Overwrite')) {
                if ([string]$now[$k] -cne [string]$p.Keys[$k]) { Send-JsonRaw $ctx ([pscustomobject]@{ error = 'planStale'; reason = $k }) 400; return }
            }
            $j = New-ManagerJob 'sync-apply'
            $j.Meta = [ordered]@{ src = $p.Src; dsts = @($dstNow); forceOrigin = [bool]$b.forceOrigin; previewId = $pid2 }
            Start-JobChild $j ([ordered]@{ planFile = $p.PlanFile; forceOrigin = [bool]$b.forceOrigin })
            Send-JsonRaw $ctx ([pscustomobject]@{ jobId = $j.Id })
            return
        }

        '/api/fetch/start' {
            if (Get-ActiveJob) { Send-Text $ctx 409 'SERVER_BUSY'; return }
            if (Test-PendingSubInit) { Send-Text $ctx 409 'SUBINIT_BUSY'; return }
            $b = Read-JsonBody $req
            if (-not [bool]$b.confirm) { Send-Text $ctx 400 '缺少 confirm=true（這是第二次確認）'; return }
            $repoA = ([string]$b.repoA).Trim()
            $repoB = ([string]$b.repoB).Trim()
            try { [void](Get-GitRoot $repoA) } catch { Send-Text $ctx 400 "A：$($_.Exception.Message)"; return }
            if ($repoB) { try { [void](Get-GitRoot $repoB) } catch { Send-Text $ctx 400 "B：$($_.Exception.Message)"; return } }
            $j = New-ManagerJob 'fetch'
            $j.Meta = [ordered]@{ repoA = $repoA; repoB = $repoB; prune = [bool]$b.prune; recurse = [bool]$b.recurse }
            Start-JobChild $j ([ordered]@{ repoA = $repoA; repoB = $repoB; prune = [bool]$b.prune; recurse = [bool]$b.recurse })
            Send-JsonRaw $ctx ([pscustomobject]@{ jobId = $j.Id })
            return
        }

        '/api/worktree/check' {
            $b = Read-JsonBody $req
            $r = Test-WorktreeRequest -Source ([string]$b.source) -Parent ([string]$b.parent) -FolderName ([string]$b.folderName) -Branch ([string]$b.branch) -StartingPoint ([string]$b.startingPoint)
            Send-JsonRaw $ctx ([pscustomobject]@{ items = @($r.Items); target = $r.Target; allOk = [bool]$r.AllOk; warnings = @($r.Warnings) })
            return
        }

        '/api/worktree/create' {
            if (Get-ActiveJob) { Send-Text $ctx 409 'SERVER_BUSY'; return }
            if (Test-PendingSubInit) { Send-Text $ctx 409 'SUBINIT_BUSY'; return }
            $b = Read-JsonBody $req
            $source = [string]$b.source
            $parent = [string]$b.parent
            $folderName = [string]$b.folderName
            $branch = ([string]$b.branch).Trim()
            $startingPoint = ([string]$b.startingPoint).Trim()
            if ([string]::IsNullOrWhiteSpace($startingPoint)) { $startingPoint = 'HEAD' }
            $chk = Test-WorktreeRequest -Source $source -Parent $parent -FolderName $folderName -Branch $branch -StartingPoint $startingPoint
            if (-not $chk.AllOk) {
                $bad = @($chk.Items | Where-Object { -not $_.Ok } | ForEach-Object { "$($_.Check)：$($_.Msg)" })
                Send-JsonRaw $ctx ([pscustomobject]@{ error = '檢查未通過'; items = $bad }) 400
                return
            }
            $j = New-ManagerJob 'worktree'
            $j.Meta = [ordered]@{ source = $source; parent = $parent; folder = $folderName; branch = $branch; startingPoint = $startingPoint; target = $chk.Target }
            Start-JobChild $j ([ordered]@{ source = $chk.Source; target = $chk.Target; branch = $branch; startingPoint = $startingPoint })
            Send-JsonRaw $ctx ([pscustomobject]@{ jobId = $j.Id })
            return
        }

        '/api/jobs/cancel' {
            if ($req.Method -ne 'POST') { Send-Text $ctx 405 'Method Not Allowed'; return }
            $b = Read-JsonBody $req
            $j = Get-ActiveJob
            if (-not $j -or ($b.id -and [int]$b.id -ne [int]$j.Id)) { Send-Text $ctx 409 '這個工作已經結束'; return }
            Stop-ManagerJob $j '已手動停止'
            Send-JsonRaw $ctx ([pscustomobject]@{ ok = $true; id = $j.Id })
            return
        }

        '/api/jobs/history' {
            # 歷史清單（不含 log），新的在前
            $out = @()
            foreach ($rec in $script:History) { $out += Get-HistorySummary $rec }
            [array]::Reverse($out)
            Send-JsonRaw $ctx ([pscustomobject]@{ items = $out })
            return
        }

        '/api/jobs/history/log' {
            if (-not $query.ContainsKey('id')) { Send-Text $ctx 400 '缺少 id'; return }
            $id = 0
            if (-not [int]::TryParse($query['id'], [ref]$id)) { Send-Text $ctx 400 'id 格式錯誤'; return }
            $found = $null
            foreach ($rec in $script:History) {
                $rid = 0
                if ([int]::TryParse([string]$rec.id, [ref]$rid) -and $rid -eq $id) { $found = $rec; break }
            }
            if (-not $found) { Send-Text $ctx 404 '找不到此歷史紀錄'; return }
            $logArr = @()
            if ($found.log) { foreach ($l in @($found.log)) { if ($l) { $logArr += [string]$l } } }
            Send-JsonRaw $ctx ([pscustomobject]@{
                id        = [int]$found.id
                kind      = [string]$found.kind
                state     = [string]$found.state
                startedAt = [string]$found.startedAt
                endedAt   = [string]$found.endedAt
                meta      = $found.meta
                error     = [string]$found.error
                log       = $logArr
            })
            return
        }

        '/api/jobs' {
            if (-not $query.ContainsKey('id')) { Send-Text $ctx 400 '缺少 id'; return }
            $id = [int]$query['id']
            if (-not $script:Jobs.ContainsKey($id)) { Send-Text $ctx 404 '找不到此 job'; return }
            $j = $script:Jobs[$id]
            $cursor = 0
            if ($query.ContainsKey('cursor')) { $cursor = [int]$query['cursor'] }
            if ($cursor -lt 0) { $cursor = 0 }
            if ($cursor -gt $j.Lines.Count) { $cursor = $j.Lines.Count }
            $newLines = @()
            for ($i = $cursor; $i -lt $j.Lines.Count; $i++) { $newLines += [pscustomobject]@{ i = $i; m = $j.Lines[$i] } }
            Send-JsonRaw $ctx ([pscustomobject]@{
                id = $j.Id
                kind = $j.Kind
                state = $j.State
                done = [int]$j.Done
                total = [int]$j.Total
                phase = [string]$j.Phase
                startedAt = [string]$j.StartedAtFull
                meta = $j.Meta
                log = $newLines
                next = $j.Lines.Count
                result = $j.Result
                error = $j.Error
            })
            return
        }

        default {
            Send-Text $ctx 404 'Not Found'
        }
    }
}

function Test-RequestAllowed($req) {
    # TOOL-SPEC 第 5 節安全規則。回傳 $null 表示放行，否則回傳 @{ Status; Code; Message }。
    $selfHosts = @("127.0.0.1:$Port", "localhost:$Port")
    $hostHdr = [string]$req.Headers['host']
    if (-not ($selfHosts -contains $hostHdr.ToLowerInvariant())) {
        return @{ Status = 403; Code = 'FORBIDDEN_HOST'; Message = "不允許的 Host：$hostHdr" }
    }
    $method = ([string]$req.Method).ToUpperInvariant()
    if ($method -eq 'GET' -or $method -eq 'HEAD') { return $null }
    if ($method -ne 'POST') {
        return @{ Status = 405; Code = 'METHOD_NOT_ALLOWED'; Message = "不支援的方法：$method" }
    }
    if ([string]$req.Headers['x-toolbox-request'] -ne '1') {
        return @{ Status = 403; Code = 'MISSING_TOOLBOX_HEADER'; Message = '缺少 X-Toolbox-Request 標頭' }
    }
    $origin = [string]$req.Headers['origin']
    if ($origin) {
        $allowed = @("http://127.0.0.1:$Port", "http://localhost:$Port") + $script:HubOrigins
        if (-not ($allowed -contains $origin.ToLowerInvariant())) {
            return @{ Status = 403; Code = 'FORBIDDEN_ORIGIN'; Message = "不允許的來源：$origin" }
        }
    }
    $ct = [string]$req.Headers['content-type']
    if (-not $ct.ToLowerInvariant().StartsWith('application/json')) {
        return @{ Status = 415; Code = 'UNSUPPORTED_MEDIA_TYPE'; Message = 'Content-Type 必須是 application/json' }
    }
    if ($req.Body -and $req.Body.Length -gt $script:MaxBodyChars) {
        return @{ Status = 413; Code = 'PAYLOAD_TOO_LARGE'; Message = '請求內容超過 1 MB' }
    }
    return $null
}


function Handle-Client($hctx) {
    $ctx = $null
    try {
        $req = Read-ClientRequest $hctx
        $ctx = @{ Code = 200; Type = 'text/plain; charset=utf-8'; Bytes = $null; Http = $hctx }
        $deny = Test-RequestAllowed $req
        try {
            if ($deny) {
                Send-JsonRaw $ctx ([pscustomobject]@{ ok = $false; error = [pscustomobject]@{ code = $deny.Code; message = $deny.Message; detail = $null } }) ([int]$deny.Status)
            } else {
                Route-Request $req $ctx
            }
        } catch {
            Send-Text $ctx 500 "500 $($_.Exception.Message)"
        }
        if ($ctx.Deferred) { return }   # 回覆與關線由主迴圈在子行程結束後接手
        Send-Response $hctx ([int]$ctx.Code) ([string]$ctx.Type) ([byte[]]$ctx.Bytes)
    } catch {
        # 客戶端中斷之類，忽略
        if (-not $ctx -or -not $ctx.Deferred) { try { $hctx.Response.Abort() } catch { } }
    }
}

# ---------------- 主迴圈 ----------------


$listener = $null
$lastErr = $null
$portDenied = 0; $portInUse = 0
# 明確指定 -Port 時只試那一個；否則從預設 port 往上找（最多 +20），都不行就請系統配一個空的 port。
# 0 代表「向系統要一個」：HttpListener 不能直接綁 0，先用 TcpListener 問到 port 再交給 HttpListener。
$tryPorts = if ($script:PortExplicit) { @($Port) } else { @($Port..($Port + 20)) + @(0, 0, 0) }
foreach ($p in $tryPorts) {
    if ($p -eq 0) {
        try {
            $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
            $probe.Start(); $p = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port; $probe.Stop()
        } catch { $lastErr = $_.Exception.Message; continue }
    }
    $h = New-Object System.Net.HttpListener
    $h.Prefixes.Add("http://127.0.0.1:$p/")
    $h.Prefixes.Add("http://localhost:$p/")
    try {
        $h.Start(); $listener = $h; $Port = $p
        break
    } catch {
        $lastErr = $_.Exception.Message
        $ex = $_.Exception
        while ($ex -and -not ($ex -is [System.Net.HttpListenerException])) { $ex = $ex.InnerException }
        if ($ex) { switch ([int]$ex.ErrorCode) { 5 { $portDenied++ } 32 { $portInUse++ } 183 { $portInUse++ } } }
        try { $h.Close() } catch { }
    }
}
if (-not $listener) {
    $why = if ($portDenied -gt 0 -and $portInUse -eq 0) { '存取被拒（port 被 Windows 保留，或缺少權限）。可用 netsh interface ipv4 show excludedportrange protocol=tcp 查看' } elseif ($portInUse -gt 0 -and $portDenied -eq 0) { 'port 已被其他程式佔用' } else { $lastErr }
    Write-Host "無法監聽 127.0.0.1:$($tryPorts[0])：$why" -ForegroundColor Red
    if ($script:PortExplicit) { Write-Host '不指定 -Port 時會自動找可用的 port。' -ForegroundColor Gray }
    exit 5
}
# Hub 讀到以 READY 開頭的這一行才算啟動成功（TOOL-SPEC 第 5 節）
[Console]::Out.WriteLine("READY http://127.0.0.1:$Port")
[Console]::Out.Flush()

# 父行程監看：-ParentPid 指定的行程結束時自動關閉
$script:ParentProc = $null
if ($ParentPid -gt 0) {
    try { $script:ParentProc = Get-Process -Id $ParentPid -ErrorAction Stop }
    catch { Write-Host "父行程 $ParentPid 不存在，結束。" -ForegroundColor Red; $listener.Stop(); exit 1 }
}
$script:NextParentCheck = Get-Date
$script:ShutdownRequested = $false

# 上次留下的背景工作暫存（預覽 plan 只在本次執行有效）
try { if (Test-Path -LiteralPath $script:JobRoot) { Remove-Item -LiteralPath $script:JobRoot -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
Read-JobHistory
if ($script:History.Count -gt 0) {
    Write-Host "已載入 Job 歷史紀錄 $($script:History.Count) 筆（$($script:HistoryFile)）" -ForegroundColor Gray
}

$url = "http://127.0.0.1:$Port"
Write-Host '===============================================' -ForegroundColor Cyan
Write-Host " Git Ref Manager Web 控制台已啟動： $url" -ForegroundColor Green
Write-Host ' 只綁定本機 127.0.0.1；停止請按 Ctrl+C 或關閉此視窗' -ForegroundColor Gray
Write-Host '===============================================' -ForegroundColor Cyan
if ($OpenBrowser) { Start-Process $url }


try {
    while ($true) {
        if ($script:ParentProc -and (Get-Date) -ge $script:NextParentCheck) {
            $script:NextParentCheck = (Get-Date).AddSeconds(2)
            $gone = $true
            try { $script:ParentProc.Refresh(); $gone = $script:ParentProc.HasExited } catch { $gone = $true }
            if ($gone) { Write-Host '父行程已結束，自動關閉。' -ForegroundColor Gray; break }
        }
        Invoke-PendingOps   # 先結算已結束的子行程，避免空轉 Sleep 延後回覆
        if ((Get-Date) -ge $script:NextJobPump) {
            # 背景工作在子行程裡跑：這裡只讀它的 log／進度／結果，主迴圈不會被卡住
            $script:NextJobPump = (Get-Date).AddMilliseconds(150)
            try { Update-ActiveJob } catch { }
        }
        if (-not $script:PendingCtx) { $script:PendingCtx = $listener.BeginGetContext($null, $null) }
        if ($script:PendingCtx.IsCompleted) {
            $hctx = $null
            try { $hctx = $listener.EndGetContext($script:PendingCtx) } catch { }
            $script:PendingCtx = $null
            if ($hctx) { Handle-Client $hctx }
            if ($script:ShutdownRequested) { Write-Host '收到關閉要求，結束。' -ForegroundColor Gray; break }
        }
        else {
            [void]$script:PendingCtx.AsyncWaitHandle.WaitOne(60)
        }
    }
}
finally {
    $act = Get-ActiveJob
    if ($act) { try { Stop-ManagerJob $act '服務關閉，工作中斷' } catch { } }
    try { $listener.Stop(); $listener.Close() } catch { }
    Write-Host '已停止監聽。'
}
