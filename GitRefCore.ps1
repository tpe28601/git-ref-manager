# GitRefCore.ps1 - Git Ref Manager 共用核心（CLI 選單版與 Web 面板共用）
# 無任何互動提示；長任務由呼叫端包裝。
# 安全底線：不 push、不刪除 ref、不自動初始化/切換 Submodule。

# git 呼叫次數與時間，給分段計時用
$script:GitStat = @{ Count = 0; Ms = [double]0 }

function Invoke-Git {
    param(
        [string]$Repo,
        [Parameter(Mandatory)][string[]]$GitArgs,
        [switch]$AllowFail
    )
    # git 正常訊息也走 stderr；必須用 Continue，避免 NativeCommandError 中斷。
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $out = if ($Repo) { & git -C $Repo @GitArgs 2>&1 } else { & git @GitArgs 2>&1 }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
        $script:GitStat.Count++
        $script:GitStat.Ms += $sw.Elapsed.TotalMilliseconds
    }
    $lines = @($out | ForEach-Object { [string]$_ })
    if ($code -ne 0 -and -not $AllowFail) {
        $joined = ($lines | Select-Object -Last 6) -join ' | '
        throw "git $($GitArgs -join ' ') 失敗（exit $code）：$joined"
    }
    [pscustomobject]@{ Code = $code; Lines = $lines; Text = ($lines -join "`n") }
}

function Invoke-GitRaw([string[]]$Repos, [string]$Arguments) {
    # 在每個 Repo 跑同一個指令（最多同時 8 個），依序回傳結束代碼與整段 UTF-8 輸出（給 -z 用）。
    # 輸出很大時比逐行快，也不受主控台編碼影響。
    $exe = [string](@(Get-Command git -CommandType Application)[0].Source)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Repos.Count; $i += 8) {
        $running = @(foreach ($repo in $Repos[$i..([Math]::Min($i + 7, $Repos.Count - 1))]) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $exe
            $psi.Arguments = $Arguments
            $psi.WorkingDirectory = $repo
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $proc = [System.Diagnostics.Process]::Start($psi)
            [pscustomobject]@{ Proc = $proc; Err = $proc.StandardError.ReadToEndAsync() }
        })
        foreach ($r in $running) {
            $text = $r.Proc.StandardOutput.ReadToEnd()
            [void]$r.Err.Result
            $r.Proc.WaitForExit()
            [pscustomobject]@{ Code = $r.Proc.ExitCode; Text = $text }
            $r.Proc.Dispose()
            $script:GitStat.Count++
        }
    }
    $script:GitStat.Ms += $sw.Elapsed.TotalMilliseconds
}

# ---------------- 分段計時 ----------------

function New-PhaseTimer {
    return [pscustomobject]@{
        Watch = [System.Diagnostics.Stopwatch]::StartNew(); Last = [double]0; LastGit = [int]$script:GitStat.Count
        StartGit = [int]$script:GitStat.Count; StartGitMs = [double]$script:GitStat.Ms
        Items = [ordered]@{}
    }
}

function Add-PhaseTime($Timer, [string]$Name) {
    # 把「上一次呼叫到現在」的時間記在 $Name；同名的累加
    if ($null -eq $Timer) { return }
    $now = $Timer.Watch.Elapsed.TotalMilliseconds
    if (-not $Timer.Items.Contains($Name)) { $Timer.Items[$Name] = [pscustomobject]@{ Ms = [double]0; Git = 0 } }
    $it = $Timer.Items[$Name]
    $it.Ms += $now - $Timer.Last
    $it.Git += [int]$script:GitStat.Count - $Timer.LastGit
    $Timer.Last = $now
    $Timer.LastGit = [int]$script:GitStat.Count
}

function Format-Seconds([double]$Ms) { return ('{0:0.00} 秒' -f ($Ms / 1000)) }

function Assert-Git {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw '找不到 git 指令。請先安裝 Git for Windows，並確認 git.exe 已加入 PATH。'
    }
    [void](Invoke-Git -GitArgs @('--version'))
}

function Get-GitRoot([string]$Folder) {
    if ([string]::IsNullOrWhiteSpace($Folder)) { throw '資料夾路徑為空。' }
    if (-not (Test-Path -LiteralPath $Folder)) {
        $resolved = Resolve-Path -LiteralPath $Folder -ErrorAction SilentlyContinue
        if (-not $resolved) { throw "資料夾不存在：$Folder" }
    }
    $r = Invoke-Git -Repo $Folder -GitArgs @('rev-parse','--show-toplevel') -AllowFail
    if ($r.Code -ne 0 -or $r.Lines.Count -eq 0 -or -not $r.Lines[0]) { throw "不是 Git 工作目錄：$Folder" }
    [System.IO.Path]::GetFullPath(($r.Lines | Select-Object -First 1))
}

function Get-CommonDir([string]$Repo) {
    $r = Invoke-Git -Repo $Repo -GitArgs @('rev-parse','--git-common-dir')
    $p = ($r.Lines | Select-Object -First 1)
    if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $Repo $p }
    [System.IO.Path]::GetFullPath($p).TrimEnd('\','/').ToLowerInvariant()
}

function Get-OriginUrl([string]$Repo) {
    $r = Invoke-Git -Repo $Repo -GitArgs @('remote','get-url','origin') -AllowFail
    if ($r.Code -ne 0) { return $null }
    $u = ($r.Lines | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($u)) { return $null }
    return ([string]$u).Trim()
}

function ConvertTo-GitUrlKey([string]$Url) {
    # 比對 origin 用：同一個遠端常有不同寫法（https／ssh／scp、結尾 .git、大小寫、帳號），
    # 轉成同一把 key（host＋路徑，全小寫）。本機路徑則統一斜線與大小寫。
    $u = ([string]$Url).Trim()
    if (-not $u) { return '' }
    $u = $u -replace '\\', '/'
    if ($u -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        if ($u -match '^file://(.*)$') {
            $u = $matches[1] -replace '^/([a-zA-Z]:)', '$1'
        } elseif ($u -match '^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^@/]*@)?([^/:]+)(?::\d+)?(/.*)?$') {
            $u = $matches[1] + '/' + ([string]$matches[2]).TrimStart('/')
        }
    } elseif ($u -match '^(?:[^@/]+@)?([^/:]{2,}):(?!/)(.+)$') {
        # scp 寫法 git@host:group/repo.git（host 至少 2 字元，避開 C:/ 這種磁碟機代號）
        $u = $matches[1] + '/' + $matches[2].TrimStart('/')
    }
    $u = $u.TrimEnd('/')
    if ($u.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) { $u = $u.Substring(0, $u.Length - 4) }
    return $u.TrimEnd('/').ToLowerInvariant()
}

function Test-SameGitUrl([string]$A, [string]$B) {
    return ((ConvertTo-GitUrlKey $A) -ceq (ConvertTo-GitUrlKey $B))
}

function Get-ExistingObjects([string]$Repo, [string[]]$Ids) {
    # 一次問 git 哪些物件存在（cat-file --batch-check），回傳 HashSet。
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $list = @($Ids | Where-Object { $_ } | Select-Object -Unique)
    if ($list.Count -eq 0) { return ,$set }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $out = $list | & git -C $Repo cat-file --batch-check 2>$null } finally {
        $ErrorActionPreference = $prev
        $script:GitStat.Count++
        $script:GitStat.Ms += $sw.Elapsed.TotalMilliseconds
    }
    foreach ($line in @($out)) {
        $f = ([string]$line) -split ' '
        if ($f.Count -ge 2 -and $f[1] -ne 'missing') { [void]$set.Add($f[0]) }
    }
    return ,$set
}

function Get-RefDirections([string]$Repo, $Pairs, $Cache) {
    # 判斷每組 OldId → ObjectId 的方向：forward（往前）／newer（舊值比較新）／diverged（分岔）。
    # 每組只要一次 merge-base，同時跑 8 個。同兩個 commit 的關係不會變，結果記在 $Cache（Dictionary）重複使用。
    $out = @{}
    $todo = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in @($Pairs)) {
        $k = "$($p.OldId) $($p.ObjectId)"
        if ($out.ContainsKey($k)) { continue }
        if ($null -ne $Cache -and $Cache.ContainsKey($k)) { $out[$k] = $Cache[$k]; continue }
        $out[$k] = 'diverged'
        $todo.Add($p) | Out-Null
    }
    if ($todo.Count -eq 0) { return $out }
    # 淺層 clone 看不到完整歷史，「不是祖先」之後可能會變，只記確定的結果
    $sh = Invoke-Git -Repo $Repo -GitArgs @('rev-parse', '--is-shallow-repository') -AllowFail
    $full = ($sh.Code -eq 0 -and (@($sh.Lines) -contains 'false'))
    $exe = [string](@(Get-Command git -CommandType Application)[0].Source)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $todo.Count; $i += 8) {
        $running = New-Object 'System.Collections.Generic.List[object]'
        for ($n = $i; $n -lt [Math]::Min($i + 8, $todo.Count); $n++) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $exe
            $psi.Arguments = "merge-base $($todo[$n].OldId) $($todo[$n].ObjectId)"
            $psi.WorkingDirectory = $Repo
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $running.Add([pscustomobject]@{ Pair = $todo[$n]; Proc = [System.Diagnostics.Process]::Start($psi) }) | Out-Null
        }
        foreach ($r in $running) {
            $base = $r.Proc.StandardOutput.ReadToEnd().Trim()
            [void]$r.Proc.StandardError.ReadToEnd()
            $r.Proc.WaitForExit()
            $code = $r.Proc.ExitCode
            $r.Proc.Dispose()
            $script:GitStat.Count++
            if ($code -ne 0 -and $code -ne 1) { continue }   # 讀不到物件：當作分岔（略過），不記
            $note = if ($base -eq [string]$r.Pair.OldId) { 'forward' } elseif ($base -eq [string]$r.Pair.ObjectId) { 'newer' } else { 'diverged' }
            $k = "$($r.Pair.OldId) $($r.Pair.ObjectId)"
            $out[$k] = $note
            if ($null -ne $Cache -and ($full -or $note -ne 'diverged')) { $Cache[$k] = $note }
        }
    }
    $script:GitStat.Ms += $sw.Elapsed.TotalMilliseconds
    return $out
}

function Read-DirectionCache([string]$Path) {
    # 每行「舊 commit 新 commit 結果」，只有 SHA
    $d = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
    try {
        if ($Path -and (Test-Path -LiteralPath $Path)) {
            foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
                if ($line -cmatch '^([0-9a-f]{40,64} [0-9a-f]{40,64}) (forward|newer|diverged)$') { $d[$matches[1]] = $matches[2] }
            }
        }
    } catch { }
    return ,$d
}

function Save-DirectionCache([string]$Path, $Cache, [int]$Max = 20000) {
    if (-not $Path) { return }
    try {
        $lines = New-Object 'System.Collections.Generic.List[string]'
        foreach ($k in $Cache.Keys) { $lines.Add("$k $($Cache[$k])") }
        if ($lines.Count -gt $Max) { $lines.RemoveRange(0, $lines.Count - $Max) }
        $tmp = "$Path.$PID.tmp"
        [System.IO.File]::WriteAllLines($tmp, $lines)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } catch { }   # 存不了只是下次要重算
}

function Get-Refs([string]$Repo, [string[]]$Namespaces) {
    # 用 for-each-ref 讀取（同時支援 packed-refs 與 reftable）。
    $fmt = '--format=%(refname)%09%(objectname)%09%(symref)'
    $args2 = @('for-each-ref', $fmt)
    if ($Namespaces -and @($Namespaces).Count -gt 0) { $args2 += [string[]]$Namespaces }
    $r = Invoke-Git -Repo $Repo -GitArgs $args2
    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($line in @($r.Lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $f = ([string]$line) -split "`t"
        if ($f.Count -lt 3) { continue }
        $list.Add([pscustomobject]@{ Name = $f[0]; ObjectId = $f[1]; Symbolic = $f[2] }) | Out-Null
    }
    return $list.ToArray()
}

function Test-SubmoduleReady([string]$Folder) {
    # 資料夾裡有沒有自己的 Git Repository（.git 資料夾，或指到存在位置的 .git 檔）。
    # 沒有的話 git -C 會跑到上層 Repo 去，所以每次使用前都要確認。
    $dot = Join-Path $Folder '.git'
    if (Test-Path -LiteralPath $dot -PathType Container) { return (Test-Path -LiteralPath (Join-Path $dot 'HEAD')) }
    if (-not (Test-Path -LiteralPath $dot -PathType Leaf)) { return $false }
    try { $line = [string]([System.IO.File]::ReadAllLines($dot) | Select-Object -First 1) } catch { return $false }
    if ($line -notmatch '^gitdir:\s*(.+?)\s*$') { return $false }
    $dir = $matches[1]
    if (-not [System.IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $Folder $dir }
    return (Test-Path -LiteralPath (Join-Path $dir 'HEAD'))
}

function Get-InitializedSubmodulePaths([string]$Repo, $Known) {
    # 遞迴列出「已初始化」的 Submodule 相對路徑；未初始化(-)與衝突(U)一律略過。
    # $Known：剛驗證過的清單（Get-SubmoduleStatusList 的結果），有給就不重掃。
    # 不能寫成 $list = if (...) { @() }：空陣列經過 if 會變成 $null。
    $list = @()
    if ($null -ne $Known) { $list = @($Known) } else { $list = @(Get-SubmoduleStatusList $Repo) }
    return @($list | Where-Object { $_.initialized -and (Test-SubmoduleReady (Join-Path $Repo $_.path)) } | ForEach-Object { [string]$_.path })
}

$script:ListIndexArgs = 'ls-files -s -z'

function Add-SubmoduleChildren([string]$Repo, [string]$Prefix, $List, $Index) {
    # 直接讀 index、.gitmodules 與設定，結果和 git submodule status --recursive 相同，
    # 但不必替每個 Submodule 跑 git describe（大 Repo 很慢）。讀不懂就回 $false，由呼叫端改用原本的指令。
    # 有沒有 Submodule 以 index 為準：.gitmodules 遺失或漏列時不能當成沒有。
    # $Index：上一層已經讀好的 index（同一層的 Submodule 一起讀比較快）。
    if ($null -eq $Index) { $Index = Invoke-GitRaw $Repo $script:ListIndexArgs }
    if ($Index.Code -ne 0) { return $false }
    # 樣式以固定文字開頭，幾十萬個檔案的 index 才找得快
    $found = [regex]::Matches($Index.Text, '160000 (?<=(?:^|\0)160000 )[0-9a-f]+ (\d)\t([^\0]+)')
    if ($found.Count -eq 0) { return $true }
    $r = Invoke-GitRaw $Repo 'config -f .gitmodules -z --get-regexp ^submodule\..*\.path$'
    if ($r.Code -ne 0) { return $false }
    $nameOf = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
    foreach ($m in [regex]::Matches($r.Text, '(?:^|\0)submodule\.([^\0]*?)\.path\n([^\0]+)')) { $nameOf[$m.Groups[2].Value.TrimEnd('/')] = $m.Groups[1].Value }
    $c = Invoke-GitRaw $Repo 'config -z --get-regexp ^submodule\.(.*\.)?(url|active)$'
    if ($c.Code -ne 0 -and $c.Code -ne 1) { return $false }
    $url = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $active = [System.Collections.Generic.Dictionary[string,bool]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $c.Text.Split([char]0)) {
        $key, $value = $item -split "`n", 2
        if ($key -eq 'submodule.active') { return $false }   # 用路徑規則決定，交給 git 判斷
        if ($key -match '^submodule\.(.*)\.url$') { [void]$url.Add($matches[1]) }
        elseif ($key -match '^submodule\.(.*)\.active$') { $active[$matches[1]] = (@('false', 'no', 'off', '0') -notcontains [string]$value) }
    }
    $seen = @{}
    $children = New-Object 'System.Collections.Generic.List[object]'
    foreach ($e in $found) {
        $p = $e.Groups[2].Value
        if (-not $nameOf.ContainsKey($p)) { return $false }
        if ($seen.ContainsKey($p)) { continue }
        $seen[$p] = $true
        $name = $nameOf[$p]
        $on = if ($active.ContainsKey($name)) { $active[$name] } else { $url.Contains($name) }
        $full = Join-Path $Repo $p
        $children.Add([pscustomobject]@{ Path = $p; Full = $full; Ready = [bool]($e.Groups[1].Value -eq '0' -and $on -and (Test-SubmoduleReady $full)) }) | Out-Null
    }
    $ready = @($children | Where-Object { $_.Ready })
    $indexes = @()
    if ($ready.Count -gt 0) { $indexes = @(Invoke-GitRaw @($ready | ForEach-Object { $_.Full }) $script:ListIndexArgs) }
    $n = 0
    foreach ($child in $children) {
        $List.Add([pscustomobject]@{ path = $Prefix + $child.Path; initialized = $child.Ready }) | Out-Null
        if (-not $child.Ready) { continue }
        if (-not (Add-SubmoduleChildren $child.Full ($Prefix + $child.Path + '/') $List $indexes[$n])) { return $false }
        $n++
    }
    return $true
}

function Get-SubmoduleStatusList([string]$Repo) {
    # 遞迴列出所有 Submodule 相對路徑與初始化狀態（含未初始化 '-' 與衝突 'U'），供 Web 勾選清單用。
    # 掃描失敗會丟例外；沒有 Submodule 就不輸出任何東西，呼叫端用 @() 接（PowerShell 分不出空清單和 $null）。
    $fast = New-Object 'System.Collections.Generic.List[object]'
    if (Add-SubmoduleChildren $Repo '' $fast) { return @($fast.ToArray()) }
    $r = Invoke-Git -Repo $Repo -GitArgs @('submodule','status','--recursive') -AllowFail
    if ($r.Code -ne 0) {
        $why = [string](@($r.Lines) -match '^fatal:' | Select-Object -Last 1)
        throw ("無法讀取 Submodule 清單：$Repo" + $(if ($why) { "（$why）" } else { '' }))
    }
    $seen = @{}
    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($line in @($r.Lines)) {
        $value = [string]$line
        if ($value -notmatch '^([ +\-U])([0-9a-fA-F]{40,64})\s+(.+)$') { continue }
        $flag = $matches[1]
        $subpath = ($matches[3] -replace '\s+\([^)]*\)$', '')
        if ($subpath -like '*/.git/modules/*') { continue }
        $key = $subpath.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $list.Add([pscustomobject]@{ path = $subpath; initialized = ($flag -ne '-' -and $flag -ne 'U') }) | Out-Null
    }
    return @($list.ToArray())
}

function Get-RepoSummary([string]$Repo, [bool]$WithDirty = $true) {
    # WithDirty：要不要算未提交變更（只有來源 A 會顯示，大 Repo 要掃全部檔案）
    $timer = New-PhaseTimer
    try {
        $root = Get-GitRoot $Repo
        # 分支：detached 或還沒有 commit 時，舊版會把 git 的錯誤訊息當成分支名顯示
        $branch = ''
        $sr = Invoke-Git -Repo $root -GitArgs @('symbolic-ref', '-q', '--short', 'HEAD') -AllowFail
        if ($sr.Code -eq 0) { $branch = [string]($sr.Lines | Select-Object -First 1) }
        $hr = Invoke-Git -Repo $root -GitArgs @('rev-parse', '-q', '--verify', '--short', 'HEAD') -AllowFail
        $head = if ($hr.Code -eq 0) { [string]($hr.Lines | Select-Object -First 1) } else { '' }
        if (-not $branch) { $branch = if ($head) { '(detached)' } else { '(還沒有 commit)' } }
        $oc = Invoke-Git -Repo $root -GitArgs @('for-each-ref', '--format=x', 'refs/remotes/origin') -AllowFail
        $originRefs = @($oc.Lines | Where-Object { $_ -eq 'x' }).Count
        Add-PhaseTime $timer '基本資訊'
        $dirty = 0
        if ($WithDirty) {
            # 只看已追蹤的檔案，也不進 Submodule 裡面找：找新檔案和掃 Submodule 最花時間，而且不影響同步
            $st = Invoke-Git -Repo $root -GitArgs @('--no-optional-locks', 'status', '--porcelain', '--untracked-files=no', '--ignore-submodules=dirty') -AllowFail
            $dirty = @($st.Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
            Add-PhaseTime $timer 'git status'
        }
        $subOk = $true
        $subTotal = 0; $subInit = 0
        $subPaths = @()
        # 單趟 --recursive 同時供完整清單與計數：無 '/' 的條目即頂層 Submodule，
        # 維持舊版非遞迴輸出的 total/initialized 顯示語意，省掉第二次 git 行程。
        try { $subPaths = @(Get-SubmoduleStatusList $root) } catch { $subOk = $false }
        if (-not $subOk) {
            # 遞迴掃描失敗（例如某顆子模块工作樹損壞讓 --recursive fatal）：
            # 退回非遞迴計數，避免有 Submodule 的 Repo 靜默報 0 顆。
            $sm = Invoke-Git -Repo $root -GitArgs @('submodule','status') -AllowFail
            foreach ($l in @($sm.Lines)) {
                if ($l -match '^\s*[ +\-U][0-9a-fA-F]{40,64}') { $subTotal++; if (-not $l.StartsWith('-')) { $subInit++ } }
            }
        } else {
            # 計數與 Web 的 Submodule 勾選清單用同一份（遞迴、含巢狀），畫面上的數字才對得起來。
            # 舊版用「路徑沒有 /」判斷頂層，放在子資料夾的頂層 Submodule（如 Intel/FspBinPkg）會漏算。
            foreach ($sp in $subPaths) { $subTotal++; if ($sp.initialized) { $subInit++ } }
        }
        Add-PhaseTime $timer 'Submodule 清單'
        $commonDir = ''
        try { $commonDir = [string](Get-CommonDir $root) } catch { }   # 取得失敗留空，驗證端會退回即時查詢
        $origin = [string](Get-OriginUrl $root)
        Add-PhaseTime $timer '基本資訊'
        return [pscustomobject]@{
            path = $root
            ok = $true
            branch = [string]$branch
            head = $head
            originRefs = $originRefs
            origin = $origin
            dirty = $dirty
            commonDir = $commonDir
            submodules = @{ total = $subTotal; initialized = $subInit }
            submodulePaths = $subPaths
            submodulesOk = $subOk
            timing = @($timer.Items.Keys | ForEach-Object { [ordered]@{ name = $_; ms = [int]$timer.Items[$_].Ms; git = [int]$timer.Items[$_].Git } })
        }
    } catch {
        return [pscustomobject]@{ path = $Repo; ok = $false; error = $_.Exception.Message }
    }
}

# ---------------- Repo 摘要 TTL 快取（Web 重整驗證突發去重） ----------------
# 頁面重新載入時 UI 會對同一批 Repo 幾乎同時發出好幾筆驗證，每筆原本都要
# 開短命子行程掃 git（含 submodule status）。主迴圈把摘要短效快取，突發期
# 內直接記憶體回覆；UI 按 Enter 強制重驗會繞過此快取，外部改動仍可即時反映。

function Get-NormalizedRepoKey([string]$Repo) {
    $v = ([string]$Repo).Trim().Trim('"')
    $v = $v -replace '/', '\'   # C:/x 與 C:\x 同一顆 Repo
    $v = $v -replace '(?<=.)[\\]{2,}', '\'   # 中間重複的斜線（保留 UNC 開頭的 \\）
    $v = $v -replace '[\\]+$', ''
    return $v.ToLowerInvariant()
}

function New-SummaryCache([double]$TtlSec = 8) {
    return [pscustomobject]@{ Ttl = [TimeSpan]::FromSeconds($TtlSec); Items = [hashtable]::Synchronized(@{}) }
}

function Get-CachedSummary($Cache, [string]$Repo) {
    if ($null -eq $Cache) { return $null }
    $key = Get-NormalizedRepoKey $Repo
    if ([string]::IsNullOrWhiteSpace($key)) { return $null }
    if (-not $Cache.Items.ContainsKey($key)) { return $null }
    $ent = $Cache.Items[$key]
    if ((Get-Date) -gt $ent.Expires) { [void]$Cache.Items.Remove($key); return $null }
    return $ent.Summary
}

function Set-CachedSummary($Cache, $Summary) {
    if ($null -eq $Cache -or $null -eq $Summary) { return }
    if (-not $Summary.PSObject.Properties['ok'] -or -not [bool]$Summary.ok) { return }   # 失敗摘要不緩存，重試即時重掃
    if (-not $Summary.PSObject.Properties['path']) { return }
    $key = Get-NormalizedRepoKey ([string]$Summary.path)
    if ([string]::IsNullOrWhiteSpace($key)) { return }
    $Cache.Items[$key] = [pscustomobject]@{ Summary = $Summary; Expires = (Get-Date).Add($Cache.Ttl) }
}

function Remove-CachedSummary($Cache, [string]$Repo) {
    # Repo 狀態被變更（如 Submodule 初始化）後淘汰舊摘要，下次驗證即時重掃
    if ($null -eq $Cache) { return }
    $key = Get-NormalizedRepoKey $Repo
    if ([string]::IsNullOrWhiteSpace($key)) { return }
    [void]$Cache.Items.Remove($key)
}

function Get-OrdinalSortedNames([string[]]$Names) {
    # 去重（大小寫視為不同）並以 Ordinal 排序，供 Find-RefConflicts 的 BinarySearch 使用。
    $nameSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($n in @($Names)) { if ($null -ne $n) { [void]$nameSet.Add([string]$n) } }
    $sorted = New-Object string[] $nameSet.Count
    $nameSet.CopyTo($sorted)
    [Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    # 逗號：避免單一元素陣列被 PowerShell 展開成純量
    return ,$sorted
}

function Find-RefConflicts($Updates, $DstNamesSorted, [System.Collections.Generic.HashSet[string]]$DstNameSet) {
    # 找出「ref 同時要當檔案與資料夾」的 D/F 衝突：
    #   正向：目標 T 的某個上層路徑在目的端已存在為 ref。
    #   反向：目的端已有 T/xxx，表示 T 在目的端必須是目錄。
    # Windows 的 loose ref 是檔案：大小寫不同也會撞（B 有 origin/Release 檔，就不能再建 origin/release/ 資料夾），
    # 所以上層與子分支都用不分大小寫比對。
    $clean = New-Object 'System.Collections.Generic.List[object]'
    $conf = @()
    $icSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in @($DstNamesSorted)) { [void]$icSet.Add([string]$n) }
    $icSorted = New-Object string[] @($DstNamesSorted).Count
    if ($icSorted.Length -gt 0) { [Array]::Copy([string[]]$DstNamesSorted, $icSorted, $icSorted.Length) }
    [Array]::Sort($icSorted, [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($u in @($Updates)) {
        $t = $u.To
        $bad = $null
        $parts = $t.Split('/')
        for ($i = $parts.Count - 1; $i -ge 1; $i--) {
            $anc = ($parts[0..($i - 1)] -join '/')
            if ($DstNameSet.Contains($anc)) { $bad = "目的端已有 ref 佔用上層路徑：$anc"; break }
            if ($icSet.Contains($anc)) { $bad = "目的端已有只差大小寫的 ref 佔用上層路徑：$anc（Windows 限制）"; break }
        }
        if (-not $bad) {
            $prefix = $t + '/'
            $idx = [Array]::BinarySearch($icSorted, $prefix, [System.StringComparer]::OrdinalIgnoreCase)
            # PowerShell 運算子優先序：必須寫成 (-$idx) - 1；`-not $idx - 1` 會被解析成
            # (-not $idx) - 1 = -1，反向 D/F 檢查永遠查錯位置而漏判。
            if ($idx -lt 0) { $idx = (-$idx) - 1 }
            if ($idx -lt $icSorted.Count -and $icSorted[$idx].StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $bad = "目的端已有子分支：$($icSorted[$idx])"
            }
        }
        if ($bad) { $conf += [pscustomobject]@{ To = $t; Reason = $bad; Kind = 'conflict' } } else { $clean.Add($u) | Out-Null }
    }
    return [pscustomobject]@{ Clean = @($clean.ToArray()); Conflicts = @($conf) }
}

function Test-RefPrefixFormat([string]$Prefix) {
    # 驗證並正規化 ref 命名空間前綴（規則比照 git check-ref-format，離線實作）。
    # 回傳正規化前綴（去首尾 '/'）；空白回傳 ''（呼叫端採預設值）。不合法直接 throw。
    $p = ([string]$Prefix).Trim()
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    if ($p -match '[\x00-\x1f\x7f]') { throw "命名空間含控制字元：$p" }
    if ($p -match '[\s~^:?*\[\]\\]' -or $p.Contains('@{')) { throw "命名空間含非法字元：$p（不支援空白、~ ^ : ? * [ \\ 與 @{）" }
    if ($p -match '\.\.') { throw "命名空間不能含『..』：$p" }
    $p = $p.Trim('/')
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    foreach ($seg in $p.Split('/')) {
        if (-not $seg) { throw "命名空間不能有空段（連續 //）：$p" }
        if ($seg.StartsWith('.')) { throw "命名空間段不能以『.』開頭：$p" }
        if ($seg.EndsWith('.lock') -or $seg.EndsWith('.')) { throw "命名空間段不能以『.』或『.lock』結尾：$p" }
    }
    # 保留／危險命名空間：大小寫變體都要擋（Windows 檔案系統不區分大小寫，
    # 『REFS/HEADS/x』寫進去會直接動到 .git\refs\heads\ 下的真實分支檔案）。
    $pl = $p.ToLowerInvariant()
    if ($pl -eq 'head' -or $pl -eq 'refs/heads' -or $pl.StartsWith('refs/heads/')) {
        throw "命名空間不能是 $p：會直接覆寫目的端的真實分支，請改用 refs/ 下的獨立空間"
    }
    if ($pl -eq 'refs/remotes' -or $pl.StartsWith('refs/remotes/') -or $pl -eq 'refs/tags' -or $pl.StartsWith('refs/tags/')) {
        throw "命名空間 $p 會污染目的端的遠端追蹤 Ref 或標籤，請改用獨立空間"
    }
    if ($pl -eq 'refs/bisect' -or $pl.StartsWith('refs/bisect/') -or $pl -eq 'refs/next' -or $pl.StartsWith('refs/next/') -or
        $pl -eq 'refs/replace' -or $pl.StartsWith('refs/replace/')) {
        throw "命名空間 $p 為 Git 保留，請改用其他名稱"
    }
    return $p
}

function Get-RefPairUpdates($Src, $Dst, [string[]]$Namespaces, [string]$HeadsPrefix, [bool]$Overwrite = $false, $Shared = $null) {
    # 只計算 A->B 需要的 ref 異動（含 D/F 衝突與大小寫衝突預檢），不做任何寫入。
    # Shared（可省略）：@{ Timer = 分段計時; Directions = 分支方向快取; SrcRefs = 來源 ref 快取（多個目的 Repo 共用） }
    # HeadsPrefix：refs/heads/* 備份到目的端的命名空間；空白＝預設 refs/sync/source-heads。
    if ([string]::IsNullOrWhiteSpace($HeadsPrefix)) { $HeadsPrefix = 'refs/sync/source-heads' }
    # 大小寫必須用 Ordinal 比對；PowerShell 預設 hashtable 不區分大小寫，
    # 會讓 A 端「僅大小寫不同」的重複 Ref（如 Feature/feature）永遠無法收斂。
    $timer = if ($Shared) { $Shared.Timer } else { $null }
    $srcRefs = $null
    if ($Shared -and $Shared.SrcRefs.ContainsKey([string]$Src)) { $srcRefs = $Shared.SrcRefs[[string]$Src] }
    else {
        $srcRefs = @(Get-Refs $Src $Namespaces)
        if ($Shared) { $Shared.SrcRefs[[string]$Src] = $srcRefs }
    }
    # 目的端全部 ref 只讀一次：比對內容用 origin 和備份命名空間，查名稱衝突用全部
    $dstRefs = @(Get-Refs $Dst @())
    Add-PhaseTime $timer '讀 ref 清單'
    $dstExact = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
    foreach ($r in $dstRefs) {
        if (-not ($r.Name.StartsWith('refs/remotes/origin/', [StringComparison]::Ordinal) -or $r.Name -ceq $HeadsPrefix -or $r.Name.StartsWith($HeadsPrefix + '/', [StringComparison]::Ordinal))) { continue }
        if (-not $dstExact.ContainsKey($r.Name)) { $dstExact[$r.Name] = $r.ObjectId }
    }
    # 排序與 Find-RefConflicts 的 BinarySearch 必須用同一個 comparer（Ordinal）。
    # 不可用 Sort-Object：它依 CurrentCulture 排序且大小寫不敏感去重，
    # 例如 @('refs/heads/aa','refs/heads/B') 排序後 ordinal BinarySearch 會找錯位置而漏掉 D/F 衝突。
    $sorted = Get-OrdinalSortedNames @($dstRefs | ForEach-Object { [string]$_.Name })
    $dstAllNames = $sorted
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $setIC = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $dstAllNames) { [void]$set.Add($n); [void]$setIC.Add($n) }
    $seenCase = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $updates = New-Object 'System.Collections.Generic.List[object]'
    $caseConf = @()
    foreach ($r in $srcRefs) {
        if (-not [string]::IsNullOrEmpty($r.Symbolic)) { continue }   # 略過 symbolic ref（如 origin/HEAD）
        $to = $r.Name
        if ($r.Name.StartsWith('refs/heads/')) {
            $to = $HeadsPrefix + '/' + $r.Name.Substring('refs/heads/'.Length)
        }
        $oldId = $null
        if ($dstExact.ContainsKey($to)) {
            if ($dstExact[$to] -eq $r.ObjectId) { continue }
            $action = '更新'
            $oldId = $dstExact[$to]
        } else {
            $action = '新增'
            # Windows 檔案系統無法同時容納僅大小寫不同的 Ref：目的端已有變體、
            # 或來源端本身重複時，一律略過並回報，避免互相覆蓋與永不收斂。
            if ($setIC.Contains($to)) {
                $caseConf += [pscustomobject]@{ To = $to; Reason = '目的端已有僅大小寫不同的同名 Ref（Windows 限制，無法同時存在，略過）'; Kind = 'conflict' }
                continue
            }
            if ($seenCase.Contains($to)) {
                $caseConf += [pscustomobject]@{ To = $to; Reason = '來源端存在僅大小寫不同的重複 Ref，避免目的端互相覆蓋，只同步第一個'; Kind = 'conflict' }
                continue
            }
            [void]$seenCase.Add($to)
        }
        $updates.Add([pscustomobject]@{ From = $r.Name; To = $to; ObjectId = $r.ObjectId; Action = $action; OldId = $oldId; Note = '' }) | Out-Null
    }
    # 「更新」要分清楚方向：B 的舊值是 A 新值的祖先才是前進；B 比較新（A 太久沒 Fetch）或兩邊分岔
    # （有人 force push）時，照名稱強制覆蓋會把 B 倒退。預設略過並列出來，Overwrite 才以 A 為準。
    $held = @()
    $moved = @($updates | Where-Object { $_.Action -eq '更新' })
    Add-PhaseTime $timer '找出不同的 ref'
    if ($moved.Count -gt 0) {
        $known = if ($Shared) { $Shared.Directions } else { $null }
        $inA = Get-ExistingObjects $Src @($moved | ForEach-Object { $_.OldId })
        $askA = @($moved | Where-Object { $inA.Contains($_.OldId) })
        $askB = @($moved | Where-Object { -not $inA.Contains($_.OldId) })   # B 有 A 沒有的 commit：到 B 看它是否已包含 A 的新值
        if ($askA.Count -gt 0) {
            $dir = Get-RefDirections $Src $askA $known
            foreach ($u in $askA) { $u.Note = $dir["$($u.OldId) $($u.ObjectId)"] }
        }
        if ($askB.Count -gt 0) {
            $inB = Get-ExistingObjects $Dst @($askB | ForEach-Object { $_.ObjectId })
            $both = @($askB | Where-Object { $inB.Contains($_.ObjectId) })
            $dir = if ($both.Count -gt 0) { Get-RefDirections $Dst $both $known } else { @{} }
            foreach ($u in $askB) { $u.Note = if ($dir["$($u.OldId) $($u.ObjectId)"] -eq 'newer') { 'newer' } else { 'diverged' } }
        }
        Add-PhaseTime $timer '判斷分支方向'
        if (-not $Overwrite) {
            $keep = New-Object 'System.Collections.Generic.List[object]'
            foreach ($u in $updates) {
                if ($u.Note -eq 'newer') { $held += [pscustomobject]@{ To = $u.To; Reason = 'B 的版本比 A 新（A 可能比較久沒 Fetch），不倒退'; Kind = 'newer' } }
                elseif ($u.Note -eq 'diverged') { $held += [pscustomobject]@{ To = $u.To; Reason = '兩邊分岔（可能有人 force push），略過'; Kind = 'diverged' } }
                else { $keep.Add($u) | Out-Null }
            }
            $updates = $keep
        }
    }
    $rc = Find-RefConflicts $updates.ToArray() $sorted $set
    $clean = @($rc.Clean | ForEach-Object { @{ From = $_.From; To = $_.To; ObjectId = $_.ObjectId; Action = $_.Action; OldId = $_.OldId; Note = $_.Note } })
    Add-PhaseTime $timer '檢查名稱衝突'
    return [pscustomobject]@{
        UpdateList = $clean
        Add        = @($clean | Where-Object { $_.Action -eq '新增' }).Count
        Update     = @($clean | Where-Object { $_.Action -eq '更新' }).Count
        Rewind     = @($clean | Where-Object { $_.Note -eq 'newer' -or $_.Note -eq 'diverged' }).Count
        Conflicts  = @($rc.Conflicts) + @($caseConf) + @($held)
    }
}

function Invoke-RefPairSync($Src, $Dst, $Updates, [scriptblock]$OnLog) {
    # 以 30 筆/批 atomic 方式套用；批次失敗時降為逐筆重試，壞的跳過不卡整批。
    $applied = 0
    $failed = @()
    if (@($Updates).Count -eq 0) { return [pscustomobject]@{ Applied = 0; Failed = @() } }
    $batchSize = 30
    $total = @($Updates).Count
    for ($i = 0; $i -lt $total; $i += $batchSize) {
        $last = [Math]::Min($i + $batchSize - 1, $total - 1)
        $batch = @($Updates[$i..$last])
        $specs = @($batch | ForEach-Object { '+' + $_.From + ':' + $_.To })
        if ($OnLog) { & $OnLog ("  批次 {0}-{1} / {2} ..." -f ($i + 1), ($last + 1), $total) }
        $r = Invoke-Git -Repo $Dst -GitArgs (@('fetch','--no-tags','--no-recurse-submodules','--atomic', $Src) + $specs) -AllowFail
        if ($r.Code -eq 0) { $applied += $batch.Count; continue }
        if ($OnLog) { & $OnLog '  批次失敗，改為逐筆套用...' }
        foreach ($u in $batch) {
            $r1 = Invoke-Git -Repo $Dst -GitArgs @('fetch','--no-tags','--no-recurse-submodules', $Src, ('+' + $u.From + ':' + $u.To)) -AllowFail
            if ($r1.Code -eq 0) { $applied++ }
            else {
                $failed += $u.To
                if ($OnLog) { & $OnLog ("  [失敗，已略過] {0}：{1}" -f $u.To, (@($r1.Lines | Select-Object -Last 1))) }
            }
        }
    }
    return [pscustomobject]@{ Applied = $applied; Failed = $failed }
}

function New-SyncPlan($Src, $Dst, $Options, [scriptblock]$OnLog) {
    # Options: @{ IncludeOrigin=$bool; IncludeHeads=$bool; Recurse=$bool; HeadsPrefix=$string（空白＝預設）; Overwrite=$bool（B 較新／分岔也以 A 為準） }
    $headsPrefix = [string]$Options.HeadsPrefix
    $fatal = $null
    $rootA = try { Get-GitRoot $Src } catch { $fatal = "A：$($_.Exception.Message)" }
    $rootB = try { Get-GitRoot $Dst } catch { if (-not $fatal) { $fatal = "B：$($_.Exception.Message)" } }
    if ($fatal) { return [pscustomobject]@{ Fatal = $fatal; Entries = @(); Skipped = @(); TotalAdd = 0; TotalUpdate = 0; TotalConflict = 0; OriginMismatch = $false } }
    if ((Get-CommonDir $rootA) -eq (Get-CommonDir $rootB)) {
        return [pscustomobject]@{ Fatal = 'A 與 B 共用同一個 Git Repository（Worktree），不需同步 Ref。'; Entries = @(); Skipped = @(); TotalAdd = 0; TotalUpdate = 0; TotalConflict = 0; OriginMismatch = $false }
    }
    $namespaces = @()
    if ($Options.IncludeOrigin) { $namespaces += 'refs/remotes/origin' }
    if ($Options.IncludeHeads)  { $namespaces += 'refs/heads' }
    if (@($namespaces).Count -eq 0) {
        return [pscustomobject]@{ Fatal = '未選擇任何要同步的 Ref 類型。'; Entries = @(); Skipped = @(); TotalAdd = 0; TotalUpdate = 0; TotalConflict = 0; OriginMismatch = $false }
    }
    $urlA = Get-OriginUrl $rootA
    $urlB = Get-OriginUrl $rootB
    $mismatch = ($Options.IncludeOrigin -and -not (Test-SameGitUrl $urlA $urlB))
    $entries = @()
    $skipped = @()
    $planLog = if ($OnLog) { [scriptblock]::Create('param($m) & $OnLog $m') } else { $null }

    $m = Get-RefPairUpdates $rootA $rootB $namespaces $headsPrefix ([bool]$Options.Overwrite)
    $entries += [pscustomobject]@{ Label = '主 Repo'; Src = $rootA; Dst = $rootB; UpdateList = $m.UpdateList; Add = $m.Add; Update = $m.Update; Conflicts = @($m.Conflicts) }
    if ($OnLog) { & $OnLog ("主 Repo：新增 {0}、更新 {1}、衝突略過 {2}" -f $m.Add, $m.Update, @($m.Conflicts).Count) }

    if ($Options.Recurse) {
        $subsA = @(Get-InitializedSubmodulePaths $rootA)
        $subsB = @(Get-InitializedSubmodulePaths $rootB)
        if ($OnLog) { & $OnLog ("A 已初始化 Submodule：{0} 個；B 已初始化：{1} 個" -f $subsA.Count, $subsB.Count) }
        $bMap = @{}
        foreach ($p in $subsB) { $bMap[$p.ToLowerInvariant()] = $p }
        $aSet = @{}
        foreach ($p in $subsA) { $aSet[$p.ToLowerInvariant()] = $true }
        foreach ($p in $subsA) {
            if ($p -like '*/.git/modules/*') { continue }
            $key = $p.ToLowerInvariant()
            if (-not $bMap.ContainsKey($key)) { $skipped += [pscustomobject]@{ Path = $p; Reason = 'Repo B 尚未初始化該 Submodule' }; continue }
            $subA = Join-Path $rootA $p
            $subB = Join-Path $rootB $bMap[$key]
            $ua = Get-OriginUrl $subA
            $ub = Get-OriginUrl $subB
            if (-not (Test-SameGitUrl $ua $ub)) { $skipped += [pscustomobject]@{ Path = $p; Reason = "兩邊 origin URL 不同（$ua / $ub），避免誤覆蓋" }; continue }
            if ((Get-CommonDir $subA) -eq (Get-CommonDir $subB)) { $skipped += [pscustomobject]@{ Path = $p; Reason = '兩邊共用同一個 Submodule Repo，不需同步' }; continue }
            $sm = Get-RefPairUpdates $subA $subB $namespaces $headsPrefix ([bool]$Options.Overwrite)
            $entries += [pscustomobject]@{ Label = "Submodule: $p"; Src = $subA; Dst = $subB; UpdateList = $sm.UpdateList; Add = $sm.Add; Update = $sm.Update; Conflicts = @($sm.Conflicts) }
            if ($OnLog) { & $OnLog ("[$p] 新增 {0}、更新 {1}、衝突略過 {2}" -f $sm.Add, $sm.Update, @($sm.Conflicts).Count) }
        }
        foreach ($q in $subsB) {
            if ($q -like '*/.git/modules/*') { continue }
            if (-not $aSet.ContainsKey($q.ToLowerInvariant())) { $skipped += [pscustomobject]@{ Path = $q; Reason = 'Repo A 沒有此 Submodule（僅供參考，不影響同步）' } }
        }
    }
    return [pscustomobject]@{
        Fatal = $null
        Entries = $entries
        Skipped = $skipped
        OriginMismatch = $mismatch
        OriginA = $urlA
        OriginB = $urlB
        TotalAdd = (@($entries | ForEach-Object { $_.Add }) | Measure-Object -Sum).Sum
        TotalUpdate = (@($entries | ForEach-Object { $_.Update }) | Measure-Object -Sum).Sum
        TotalConflict = (@($entries | ForEach-Object { @($_.Conflicts).Count }) | Measure-Object -Sum).Sum
    }
}

function Get-FetchTargets([string]$Repo, [bool]$Recurse) {
    $targets = @([pscustomobject]@{ Label = '主 Repo'; Path = $Repo })
    if ($Recurse) {
        foreach ($p in @(Get-InitializedSubmodulePaths $Repo)) {
            $targets += [pscustomobject]@{ Label = "Submodule: $p"; Path = (Join-Path $Repo $p) }
        }
    }
    return $targets
}

function Test-WorktreeRequest($Source, $Parent, $FolderName, $Branch, $StartingPoint) {
    $items = @()
    $target = $null
    $ok = $true
    try {
        $root = Get-GitRoot $Source
        $items += [pscustomobject]@{ Check = '來源 Repo 有效'; Ok = $true; Msg = $root }
    } catch {
        $items += [pscustomobject]@{ Check = '來源 Repo 有效'; Ok = $false; Msg = $_.Exception.Message }
        return [pscustomobject]@{ Items = $items; Target = $null; AllOk = $false; Warnings = @() }
    }
    if ([string]::IsNullOrWhiteSpace($FolderName)) {
        # 預設「來源-分支名」：舊版固定「來源-worktree」，第二次建立就撞名
        $bn = ([string]$Branch).Trim() -replace '[\\/:*?"<>|\s]+', '-'
        $bn = $bn.Trim('-', '.')
        $FolderName = (Split-Path $root -Leaf) + '-' + $(if ($bn) { $bn } else { 'worktree' })
    }
    $nameBad = ($FolderName -eq '.' -or $FolderName -eq '..' -or $FolderName -match '[\\/:*?"<>|]' -or $FolderName.TrimEnd(' ', '.') -ne $FolderName)
    if ($nameBad) {
        $ok = $false
        $items += [pscustomobject]@{ Check = '新資料夾名稱'; Ok = $false; Msg = '名稱不合法（不可含路徑或特殊字元）' }
    } else {
        $items += [pscustomobject]@{ Check = '新資料夾名稱'; Ok = $true; Msg = $FolderName }
    }
    if (-not $nameBad -and [string]::IsNullOrWhiteSpace($Parent)) {
        $ok = $false
        $items += [pscustomobject]@{ Check = '上層資料夾'; Ok = $false; Msg = '請選擇上層資料夾' }
    } elseif (-not $nameBad) {
        if (-not (Test-Path -LiteralPath $Parent -PathType Container)) {
            $ok = $false
            $items += [pscustomobject]@{ Check = '上層資料夾'; Ok = $false; Msg = "不存在：$Parent" }
        } else {
            $target = Join-Path ([System.IO.Path]::GetFullPath($Parent)) $FolderName
            $items += [pscustomobject]@{ Check = '上層資料夾'; Ok = $true; Msg = $Parent }
        }
    }
    if ($target) {
        $exists = Test-Path -LiteralPath $target
        if ($exists) { $ok = $false }
        $items += [pscustomobject]@{ Check = '目標資料夾'; Ok = (-not $exists); Msg = $(if ($exists) { "已存在，避免覆蓋：$target" } else { "可建立：$target" }) }
        $normSrc = $root.TrimEnd('\','/') + [System.IO.Path]::DirectorySeparatorChar
        $inside = ([System.IO.Path]::GetFullPath($target)).StartsWith($normSrc, [System.StringComparison]::OrdinalIgnoreCase)
        if ($inside) { $ok = $false }
        $items += [pscustomobject]@{ Check = '不在來源 Repo 內部'; Ok = (-not $inside); Msg = $(if ($inside) { '新 Worktree 不應建立在來源 Repo 內部' } else { 'OK' }) }
    }
    if ([string]::IsNullOrWhiteSpace($Branch)) {
        $ok = $false
        $items += [pscustomobject]@{ Check = 'Branch 名稱格式'; Ok = $false; Msg = '不可為空' }
    } else {
        $r = Invoke-Git -Repo $root -GitArgs @('check-ref-format','--branch', $Branch) -AllowFail
        if ($r.Code -ne 0) { $ok = $false }
        $items += [pscustomobject]@{ Check = 'Branch 名稱格式'; Ok = ($r.Code -eq 0); Msg = $(if ($r.Code -eq 0) { $Branch } else { '名稱不合法' }) }
        if ($r.Code -eq 0) {
            # 除了完全同名，還要擋 Windows 上會撞檔的情況：只差大小寫、上層或下層已是分支
            $heads = @(Get-Refs $root @('refs/heads') | ForEach-Object { $_.Name.Substring('refs/heads/'.Length) })
            $why = $null
            if ($heads -ccontains $Branch) { $why = "Branch 已存在：$Branch" }
            else {
                $hit = @($heads | Where-Object { $_ -ieq $Branch } | Select-Object -First 1)
                if ($hit.Count) { $why = "已有只差大小寫的 Branch：$($hit[0])（Windows 不能同時存在）" }
                else {
                    $hit = @($heads | Where-Object { $Branch.StartsWith($_ + '/', [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
                    if ($hit.Count) { $why = "已有 Branch $($hit[0])，不能再建它底下的 $Branch" }
                    else {
                        $hit = @($heads | Where-Object { $_.StartsWith($Branch + '/', [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
                        if ($hit.Count) { $why = "已有 Branch $($hit[0])，不能再建同名的上層 $Branch" }
                    }
                }
            }
            if ($why) {
                $ok = $false
                $items += [pscustomobject]@{ Check = 'Branch 未重複'; Ok = $false; Msg = $why }
            } else {
                $items += [pscustomobject]@{ Check = 'Branch 未重複'; Ok = $true; Msg = '可使用' }
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($StartingPoint)) { $StartingPoint = 'HEAD' }
    $StartingPoint = $StartingPoint.Trim()
    if ($StartingPoint.StartsWith('-')) {
        $items += [pscustomobject]@{ Check = '起始 Ref'; Ok = $false; Msg = "不能以 - 開頭：$StartingPoint" }
        return [pscustomobject]@{ Items = $items; Target = $target; AllOk = $false; Warnings = @(); Source = $root }
    }
    $sp = Invoke-Git -Repo $root -GitArgs @('rev-parse','--verify','--quiet', ($StartingPoint + '^{commit}')) -AllowFail
    if ($sp.Code -ne 0) {
        $ok = $false
        $items += [pscustomobject]@{ Check = '起始 Ref'; Ok = $false; Msg = "不是有效 Commit：$StartingPoint" }
    } else {
        $items += [pscustomobject]@{ Check = '起始 Ref'; Ok = $true; Msg = (($sp.Lines | Select-Object -First 1) + "（$StartingPoint）") }
    }
    $warnings = @()
    $gm = Invoke-Git -Repo $root -GitArgs @('cat-file','-e', ($StartingPoint + ':.gitmodules')) -AllowFail
    if ($gm.Code -eq 0) {
        $warnings += '起始 Commit 含 .gitmodules：Git 對 Worktree + Submodule 多重 Checkout 支援不完整；建立後不會自動初始化 Submodule。'
    }
    return [pscustomobject]@{ Items = $items; Target = $target; AllOk = ($ok -and $target); Warnings = $warnings; Source = $root }
}

function Browse-Filesystem([string]$Path, [switch]$Scan, [int]$Depth, [int]$Limit) {
    # 掃描 Git Repo 時略過這些大資料夾；一般瀏覽只藏系統資料夾（舊版連 Build、Conf 都藏，底下的 Repo 選不到）
    $skipped = @('$RECYCLE.BIN','System Volume Information','Windows','Program Files','Program Files (x86)','ProgramData','node_modules','.git','Build','Conf','AppData')
    $hidden = @('$RECYCLE.BIN','System Volume Information')
    if ($Scan) {
        # 用 List 與一般迴圈：不可在内部 scriptblock 用 $found +=（作用域會複製，且 @() 加單筆會退化為純量）。
        $found = New-Object 'System.Collections.Generic.List[object]'
        $stack = New-Object 'System.Collections.Generic.Stack[tuple[string,int]]'
        $rootP = try { (Get-Item -LiteralPath $Path).FullName } catch { throw "路徑不存在：$Path" }
        $stack.Push([tuple[string,int]]::new($rootP, 0))
        while ($stack.Count -gt 0 -and $found.Count -lt $Limit) {
            $cur = $stack.Pop()
            foreach ($d in @(Get-ChildItem -LiteralPath $cur.Item1 -Directory -Force -ErrorAction SilentlyContinue)) {
                if ($found.Count -ge $Limit) { break }
                if ($skipped -contains $d.Name) { continue }
                $gm = Join-Path $d.FullName '.git'
                if (Test-Path -LiteralPath $gm) { $found.Add([pscustomobject]@{ path = $d.FullName; name = $d.Name }) | Out-Null }
                if ($cur.Item2 -lt $Depth) { $stack.Push([tuple[string,int]]::new($d.FullName, $cur.Item2 + 1)) }
            }
        }
        return [pscustomobject]@{ repos = @($found.ToArray()) }
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $drives = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object {
            [pscustomobject]@{ name = $_.Root; path = $_.Root; hasGit = $false }
        })
        return [pscustomobject]@{ current = ''; parent = $null; items = $drives; truncated = $false }
    }
    $full = try { [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Path).Path) } catch { throw "路徑不存在：$Path" }
    $items = @()
    $trunc = $false
    $kids = @(Get-ChildItem -LiteralPath $full -Directory -Force -ErrorAction SilentlyContinue)
    $show = @($kids | Where-Object { $hidden -notcontains $_.Name })
    foreach ($d in @($show | Select-Object -First 500)) {
        $items += [pscustomobject]@{
            name   = $d.Name
            path   = $d.FullName
            hasGit = (Test-Path -LiteralPath (Join-Path $d.FullName '.git'))
        }
    }
    if (@($show).Count -gt 500) { $trunc = $true }
    $parent = $null
    if ($full.Length -gt 3) {
        $p = Split-Path $full -Parent
        if ($p -and $p -ne $full) { $parent = $p }
    }
    return [pscustomobject]@{ current = $full; parent = $parent; items = @($items); truncated = $trunc }
}
