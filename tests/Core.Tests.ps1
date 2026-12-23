# Pester 5：Invoke-Pester -Path tests
BeforeAll {
    . (Join-Path $PSScriptRoot '..\GitRefCore.ps1')
}

Describe 'Get-OrdinalSortedNames' {
    It '以 Ordinal 排序（大寫在小寫之前）' {
        $r = Get-OrdinalSortedNames @('refs/heads/aa', 'refs/heads/B')
        $r[0] | Should -BeExactly 'refs/heads/B'
        $r[1] | Should -BeExactly 'refs/heads/aa'
    }
    It '只差大小寫的名稱都保留' {
        $r = Get-OrdinalSortedNames @('refs/heads/x', 'refs/heads/X', 'refs/heads/x')
        $r.Count | Should -Be 2
    }
    It '單一元素時仍回傳陣列' {
        $r = Get-OrdinalSortedNames @('refs/heads/only')
        ,$r | Should -BeOfType [string[]]
        $r.Count | Should -Be 1
    }
    It '空清單回傳空陣列' {
        $r = Get-OrdinalSortedNames @()
        $r.Count | Should -Be 0
    }
}

Describe 'Find-RefConflicts' {
    BeforeAll {
        $names = Get-OrdinalSortedNames @('refs/heads/aa', 'refs/heads/B/child')
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($n in $names) { [void]$set.Add($n) }
        $script:names = $names
        $script:set = $set
    }
    It '找得到反向 D/F 衝突（目的端已有子分支）——舊版會漏掉' {
        $u = @([pscustomobject]@{ From = 'x'; To = 'refs/heads/B'; ObjectId = '0'; Action = '新增' })
        $r = Find-RefConflicts $u $script:names $script:set
        @($r.Conflicts).Count | Should -Be 1
        @($r.Clean).Count | Should -Be 0
    }
    It '找得到正向 D/F 衝突（上層路徑已是 ref）' {
        $u = @([pscustomobject]@{ From = 'x'; To = 'refs/heads/aa/new'; ObjectId = '0'; Action = '新增' })
        $r = Find-RefConflicts $u $script:names $script:set
        @($r.Conflicts).Count | Should -Be 1
    }
    It '沒有衝突時放行' {
        $u = @([pscustomobject]@{ From = 'x'; To = 'refs/heads/c'; ObjectId = '0'; Action = '新增' })
        $r = Find-RefConflicts $u $script:names $script:set
        @($r.Clean).Count | Should -Be 1
    }
}

Describe 'Find-RefConflicts（Windows 不分大小寫）' {
    It '上層只差大小寫也算 D/F 衝突' {
        $names = Get-OrdinalSortedNames @('refs/remotes/origin/Release')
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($n in $names) { [void]$set.Add($n) }
        $u = @([pscustomobject]@{ From = 'x'; To = 'refs/remotes/origin/release/1.2'; ObjectId = '0'; Action = '新增' })
        @((Find-RefConflicts $u $names $set).Conflicts).Count | Should -Be 1
    }
    It '子分支只差大小寫也算 D/F 衝突' {
        $names = Get-OrdinalSortedNames @('refs/remotes/origin/Feature/a')
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($n in $names) { [void]$set.Add($n) }
        $u = @([pscustomobject]@{ From = 'x'; To = 'refs/remotes/origin/feature'; ObjectId = '0'; Action = '新增' })
        @((Find-RefConflicts $u $names $set).Conflicts).Count | Should -Be 1
    }
}

Describe 'Test-SameGitUrl（origin 比對正規化）' {
    It 'https／scp、結尾 .git、大小寫視為同一個' {
        Test-SameGitUrl 'https://Git.Example.com/bios/platform.git' 'git@git.example.com:bios/platform' | Should -BeTrue
        Test-SameGitUrl 'ssh://git@git.example.com:7999/bios/platform.git/' 'https://git.example.com/bios/platform' | Should -BeTrue
    }
    It '不同 Repo 仍然不同' {
        Test-SameGitUrl 'https://git.example.com/bios/a' 'https://git.example.com/bios/b' | Should -BeFalse
    }
    It '本機路徑忽略斜線方向與大小寫；磁碟機代號不當成 scp' {
        Test-SameGitUrl 'D:\Repos\X' 'd:/repos/x/' | Should -BeTrue
        ConvertTo-GitUrlKey 'C:/x' | Should -Be 'c:/x'
    }
    It '兩邊都沒有 origin 視為相同' {
        Test-SameGitUrl $null '' | Should -BeTrue
    }
}

Describe 'Get-RepoSummary（submodule 單趟掃描）' {
    # git 偵測放 Describe 主體：-Skip: 在 discovery 階段求值，放 BeforeAll(run) 會永遠跳過
    $script:HasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
    BeforeAll {
        function script:GitInit([string]$Dir) {
            New-Item -ItemType Directory -Force -Path $Dir | Out-Null
            git -C $Dir init -q 2>&1 | Out-Null
            git -C $Dir config user.email test@example.com
            git -C $Dir config user.name Tester
            git -C $Dir config commit.gpgsign false
        }
        function script:GitCommitFile([string]$Repo, [string]$Name) {
            Set-Content -Path (Join-Path $Repo $Name) -Value $Name
            git -C $Repo add -A 2>&1 | Out-Null
            git -C $Repo commit -q -m $Name 2>&1 | Out-Null
        }
    }

    It '無 .gitmodules：submodule 計數 0，commonDir 有值' -Skip:(-not $script:HasGit) {
        $main = Join-Path $TestDrive plain
        GitInit $main
        GitCommitFile $main 'a.txt'
        $s = Get-RepoSummary $main
        $s.ok | Should -BeTrue
        $s.submodules.total | Should -Be 0
        $s.submodules.initialized | Should -Be 0
        @($s.submodulePaths).Count | Should -Be 0
        $s.commonDir | Should -Not -BeNullOrEmpty
    }

    It '頂層＋巢狀 Submodule：計數與 paths 都是完整遞迴（與勾選清單同一份）' -Skip:(-not $script:HasGit) {
        $src1 = Join-Path $TestDrive src1
        GitInit $src1; GitCommitFile $src1 's.txt'
        $main = Join-Path $TestDrive main2
        GitInit $main; GitCommitFile $main 'm.txt'
        git -c protocol.file.allow=always -C $main submodule add -f $src1 sub1 2>&1 | Out-Null
        git -C $main commit -q -m add-sub1 2>&1 | Out-Null
        $sub1Dir = Join-Path $main 'sub1'
        Test-Path -LiteralPath $sub1Dir | Should -BeTrue   # add 失敗就直接失敗，別讓斷言變成假通過
        $src2 = Join-Path $TestDrive src2
        GitInit $src2; GitCommitFile $src2 'n.txt'
        git -c protocol.file.allow=always -C $sub1Dir submodule add -f $src2 sub2 2>&1 | Out-Null
        git -C $sub1Dir commit -q -m add-sub2 2>&1 | Out-Null
        git -C $main add -A 2>&1 | Out-Null
        git -C $main commit -q -m bump-sub1 2>&1 | Out-Null
        $s = Get-RepoSummary $main
        $s.ok | Should -BeTrue
        $s.submodules.total | Should -Be 2          # 頂層 sub1＋巢狀 sub1/sub2
        $s.submodules.initialized | Should -Be 2
        $paths = @($s.submodulePaths | ForEach-Object { $_.path })
        $paths | Should -Contain 'sub1'
        ($paths | Where-Object { $_ -match 'sub1/sub2' }).Count | Should -Be 1
    }

    It '未初始化的 Submodule：計入 total 不計入 initialized' -Skip:(-not $script:HasGit) {
        $src = Join-Path $TestDrive src3
        GitInit $src; GitCommitFile $src 's.txt'
        $main = Join-Path $TestDrive main4
        GitInit $main; GitCommitFile $main 'm.txt'
        git -c protocol.file.allow=always -C $main submodule add -f $src sub1 2>&1 | Out-Null
        git -C $main commit -q -m add 2>&1 | Out-Null
        git -C $main submodule deinit -f sub1 2>&1 | Out-Null
        $s = Get-RepoSummary $main
        $s.submodules.total | Should -Be 1
        $s.submodules.initialized | Should -Be 0
        @($s.submodulePaths)[0].initialized | Should -BeFalse
    }
}

Describe '驗證摘要 TTL 快取' {
    It '大小寫／尾斜線歸一化後命中' {
        $c = New-SummaryCache 60
        Set-CachedSummary $c ([pscustomobject]@{ ok = $true; path = 'C:\Repos\Mix' })
        $hit = Get-CachedSummary $c 'C:\repos\mix\'
        $hit.path | Should -BeExactly 'C:\Repos\Mix'
    }
    It '失敗摘要不進快取（重試即時重掃）' {
        $c = New-SummaryCache 60
        Set-CachedSummary $c ([pscustomobject]@{ ok = $false; path = 'C:\Repos\Bad' })
        Get-CachedSummary $c 'C:\Repos\Bad' | Should -BeNullOrEmpty
    }
    It 'TTL 到期後不再命中' {
        $c = New-SummaryCache -1
        Set-CachedSummary $c ([pscustomobject]@{ ok = $true; path = 'C:\Repos\Old' })
        Get-CachedSummary $c 'C:\Repos\Old' | Should -BeNullOrEmpty
    }
    It '空路徑不進快取' {
        $c = New-SummaryCache 60
        Set-CachedSummary $c ([pscustomobject]@{ ok = $true; path = '   ' })
        Get-CachedSummary $c '' | Should -BeNullOrEmpty
    }
}

Describe 'Get-RefPairUpdates（前進／B 較新／分岔）' {
    $script:HasGit2 = [bool](Get-Command git -ErrorAction SilentlyContinue)
    It 'B 比較新時預設略過、不倒退；Overwrite 才以 A 為準' -Skip:(-not $script:HasGit2) {
        $root = Join-Path $TestDrive 'rp'
        $seed = Join-Path $root 'seed'
        New-Item -ItemType Directory -Force -Path $seed | Out-Null
        git -C $seed init -q 2>&1 | Out-Null
        git -C $seed config user.email t@example.com; git -C $seed config user.name t; git -C $seed config commit.gpgsign false
        Set-Content -Path (Join-Path $seed 'a') -Value 1
        git -C $seed add -A 2>&1 | Out-Null; git -C $seed commit -q -m c1 2>&1 | Out-Null
        git -C $seed branch -M main 2>&1 | Out-Null
        $up = Join-Path $root 'up.git'
        git clone -q --bare $seed $up 2>&1 | Out-Null
        $a = Join-Path $root 'A'; $b = Join-Path $root 'B'
        git clone -q $up $a 2>&1 | Out-Null; git clone -q $up $b 2>&1 | Out-Null
        Set-Content -Path (Join-Path $seed 'a') -Value 2
        git -C $seed commit -q -am c2 2>&1 | Out-Null
        git -C $b fetch -q $seed '+main:refs/remotes/origin/main' 2>&1 | Out-Null   # 只有 B 拿到新 commit
        $m = Get-RefPairUpdates $a $b @('refs/remotes/origin') ''
        $m.Update | Should -Be 0
        @($m.Conflicts | Where-Object { $_.Kind -eq 'newer' }).Count | Should -Be 1
        $m2 = Get-RefPairUpdates $a $b @('refs/remotes/origin') '' $true
        $m2.Update | Should -Be 1
        $m2.Rewind | Should -Be 1
        $m3 = Get-RefPairUpdates $b $a @('refs/remotes/origin') ''   # 反過來就是正常前進
        $m3.Update | Should -Be 1
        @($m3.UpdateList)[0].Note | Should -Be 'forward'
    }
}

Describe '預覽加速（Submodule 清單、分支方向、快取、計時）' {
    BeforeAll {
        $script:R3 = Join-Path $TestDrive 'fast'
        New-Item -ItemType Directory -Force -Path $script:R3 | Out-Null
        function script:New-TestRepo([string]$Name) {
            $p = Join-Path $script:R3 $Name
            New-Item -ItemType Directory -Force -Path $p | Out-Null
            git -C $p init -q 2>&1 | Out-Null
            git -C $p config user.email t@example.com; git -C $p config user.name t; git -C $p config commit.gpgsign false
            Set-Content -Path (Join-Path $p 'f') -Value 1
            git -C $p add -A 2>&1 | Out-Null; git -C $p commit -q -m c1 2>&1 | Out-Null
            $p
        }
        $script:Sub = New-TestRepo 'sub'
        $script:Main = New-TestRepo 'main'
        foreach ($n in 'S1', 'S 2', 'S3') { git -C $script:Main -c protocol.file.allow=always submodule add -q $script:Sub "Pkg/$n" 2>&1 | Out-Null }
        git -C $script:Main commit -q -m subs 2>&1 | Out-Null
        git -C $script:Main submodule deinit -q -f 'Pkg/S3' 2>&1 | Out-Null
        $script:C1 = [string](git -C $script:Sub rev-parse HEAD)
        git -C $script:Sub commit -q --allow-empty -m c2 2>&1 | Out-Null
        $script:C2 = [string](git -C $script:Sub rev-parse HEAD)
        git -C $script:Sub checkout -q --detach $script:C1 2>&1 | Out-Null
        git -C $script:Sub commit -q --allow-empty -m other 2>&1 | Out-Null
        $script:C3 = [string](git -C $script:Sub rev-parse HEAD)
    }
    It 'Submodule 清單和 git submodule status 一致' {
        $list = @(Get-SubmoduleStatusList $script:Main)
        ($list | ForEach-Object { "$($_.path)|$($_.initialized)" }) -join ';' | Should -BeExactly 'Pkg/S 2|True;Pkg/S1|True;Pkg/S3|False'
    }
    It '沒有 Submodule 是空清單，不是讀取失敗（重掃、沿用驗證清單都一樣）' {
        $empty = New-TestRepo 'nosubs'
        @(Get-SubmoduleStatusList $empty).Count | Should -Be 0
        @(Get-InitializedSubmodulePaths $empty).Count | Should -Be 0
        @(Get-InitializedSubmodulePaths $empty @()).Count | Should -Be 0
        @(Get-FetchTargets $empty $true).Count | Should -Be 1
        # .gitmodules 還在，但裡面已經沒有 Submodule
        Set-Content -Path (Join-Path $empty '.gitmodules') -Value '# empty'
        @(Get-InitializedSubmodulePaths $empty).Count | Should -Be 0
        $s = Get-RepoSummary $empty
        $s.submodulesOk | Should -BeTrue
        $s.submodules.total | Should -Be 0
    }
    It '全部都沒初始化也是空清單' {
        $none = New-TestRepo 'allout'
        git -C $none -c protocol.file.allow=always submodule add -q $script:Sub 'Pkg/S1' 2>&1 | Out-Null
        git -C $none submodule deinit -q -f 'Pkg/S1' 2>&1 | Out-Null
        @(Get-InitializedSubmodulePaths $none).Count | Should -Be 0
    }
    It '真的讀不到 Submodule 清單時要報錯，驗證摘要標示不完整' {
        $bad = New-TestRepo 'badsubs'
        git -C $bad update-index --add --cacheinfo "160000,$($script:C1),Pkg/x"
        Set-Content -Path (Join-Path $bad '.gitmodules') -Value '[submodule "x'
        { Get-SubmoduleStatusList $bad } | Should -Throw '*無法讀取 Submodule 清單*'
        { Get-InitializedSubmodulePaths $bad } | Should -Throw '*無法讀取 Submodule 清單*'
        $s = Get-RepoSummary $bad
        $s.ok | Should -BeTrue
        $s.submodulesOk | Should -BeFalse
    }
    It 'index 有 Submodule，但 .gitmodules <Name>：要報錯，不能當成沒有' -TestCases @(
        @{ Name = '不存在'; Kind = 'missing' }
        @{ Name = '是資料夾'; Kind = 'folder' }
        @{ Name = '沒有任何路徑'; Kind = 'nopath' }
        @{ Name = '只列出其中一個'; Kind = 'partial' }
    ) {
        $r = New-TestRepo "map-$Kind"
        $gm = Join-Path $r '.gitmodules'
        git -C $r update-index --add --cacheinfo "160000,$($script:C1),Pkg/x" --cacheinfo "160000,$($script:C1),Pkg/中文 y"
        if ($Kind -eq 'folder') { New-Item -ItemType Directory -Path $gm | Out-Null }
        if ($Kind -eq 'nopath') { Set-Content -Path $gm -Value '[submodule "x"]', 'url = ../x' }
        if ($Kind -eq 'partial') { Set-Content -Path $gm -Value '[submodule "x"]', 'path = Pkg/x', 'url = ../x' }
        { Get-InitializedSubmodulePaths $r } | Should -Throw '*無法讀取 Submodule 清單*no submodule mapping*'
        $s = Get-RepoSummary $r
        $s.ok | Should -BeTrue
        $s.submodulesOk | Should -BeFalse
    }
    It '巢狀 Submodule 缺少 .gitmodules 對應時也要報錯' {
        $sub = Join-Path $script:Main 'Pkg/S1'
        git -C $sub update-index --add --cacheinfo "160000,$($script:C1),deep"
        try { { Get-InitializedSubmodulePaths $script:Main } | Should -Throw '*無法讀取 Submodule 清單*' }
        finally { git -C $sub update-index --force-remove deep }
        @(Get-InitializedSubmodulePaths $script:Main).Count | Should -Be 2
    }
    It '.gitmodules 有列、index 沒有的路徑不算 Submodule；中文路徑照常列出' {
        $r = New-TestRepo 'map-extra'
        git -C $r update-index --add --cacheinfo "160000,$($script:C1),Pkg/中文 y"
        git -C $r config -f .gitmodules submodule.gone.path Pkg/gone
        git -C $r config -f .gitmodules submodule.y.path 'Pkg/中文 y'
        (@(Get-SubmoduleStatusList $r) | ForEach-Object { "$($_.path)|$($_.initialized)" }) -join ';' | Should -BeExactly 'Pkg/中文 y|False'
    }
    It '預覽：A 有、B 沒有 Submodule 時照常列出主 Repo（子行程）' {
        $b = New-TestRepo 'preview-b'
        $dir = Join-Path $TestDrive 'job'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $web = Join-Path $PSScriptRoot '..\Git-Ref-Manager-Web.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $web).Path, [ref]$null, [ref]$null)
        $names = 'Invoke-PreviewChild', 'Get-UpdateChanges'
        $defs = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $x.Name }, $true)
        . ([scriptblock]::Create((@($defs | ForEach-Object { $_.Extent.Text }) -join "`n")))
        function Write-ChildLog { }
        function Write-ChildProgress { }
        function Write-JsonFile { }
        foreach ($lists in @(), @([pscustomobject]@{ path = $b; list = @() })) {
            foreach ($pair in @($script:Main, $b), @($b, $script:Main)) {
                $body = [pscustomobject]@{ src = $pair[0]; dstList = @($pair[1]); includeOrigin = $false; includeHeads = $true; recurse = $true; subLists = $lists }
                { Invoke-PreviewChild $body @{ Dir = $dir } } | Should -Not -Throw
            }
        }
    }
    It 'active=false 的 Submodule 當成沒初始化' {
        git -C $script:Main config 'submodule.Pkg/S1.active' false
        try { @(Get-SubmoduleStatusList $script:Main | Where-Object { $_.path -eq 'Pkg/S1' })[0].initialized | Should -BeFalse }
        finally { git -C $script:Main config --unset 'submodule.Pkg/S1.active' }
    }
    It '分支方向：前進、B 較新、分岔；第二次用快取不跑 git' {
        $cache = [System.Collections.Generic.Dictionary[string, string]]::new()
        $pairs = foreach ($x in @(@($script:C1, $script:C2), @($script:C2, $script:C1), @($script:C2, $script:C3))) { [pscustomobject]@{ OldId = $x[0]; ObjectId = $x[1] } }
        [void](Get-RefDirections $script:Sub $pairs $cache)
        $cache["$($script:C1) $($script:C2)"] | Should -Be 'forward'
        $cache["$($script:C2) $($script:C1)"] | Should -Be 'newer'
        $cache["$($script:C2) $($script:C3)"] | Should -Be 'diverged'
        $r = Get-RefDirections (Join-Path $TestDrive '不存在') $pairs $cache   # 全部命中快取：Repo 不存在也算得出來
        $r["$($script:C1) $($script:C2)"] | Should -Be 'forward'
        $r.Count | Should -Be 3
    }
    It '方向快取可以存檔再讀回；壞掉的行略過' {
        $f = Join-Path $TestDrive 'dir.txt'
        $c = [System.Collections.Generic.Dictionary[string, string]]::new()
        $c["$($script:C1) $($script:C2)"] = 'forward'
        Save-DirectionCache $f $c
        Add-Content -Path $f -Value 'broken line'
        $r = Read-DirectionCache $f
        $r.Count | Should -Be 1
        $r["$($script:C1) $($script:C2)"] | Should -Be 'forward'
    }
    It '未提交變更只算已追蹤的檔案，並附上各步驟時間' {
        Set-Content -Path (Join-Path $script:Main 'untracked.txt') -Value x
        (Get-RepoSummary $script:Main).dirty | Should -Be 0
        Set-Content -Path (Join-Path $script:Main 'f') -Value 2
        $s = Get-RepoSummary $script:Main
        $s.dirty | Should -Be 1
        @($s.timing).Count | Should -BeGreaterThan 0
    }
}
