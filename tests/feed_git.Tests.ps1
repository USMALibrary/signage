<#
Regression tests for feed_git.ps1.

Run with Pester 5 on Windows, under both Windows PowerShell 5.1 (what Task
Scheduler uses in production) and pwsh:

    Invoke-Pester -Path tests -Output Detailed

Every scenario runs in a child PowerShell process. The helpers call `exit`
through Exit-Feed, which would otherwise kill the test runner, and a child
process also gives each case the same top-level script scope the real feed
scripts have.

Each case builds a throwaway clone with a local bare repo as `origin`, so
nothing touches GitHub.
#>

BeforeAll {
    $script:FeedGit = (Resolve-Path (Join-Path $PSScriptRoot '..\feed_git.ps1')).Path
    $script:Shell   = (Get-Process -Id $PID).Path

    function Invoke-NativeGit {
        param([string]$Repo, [string[]]$GitArgs)
        # Windows PowerShell 5.1 turns redirected native stderr into error
        # records, which throw under Pester's Stop preference.
        $ErrorActionPreference = 'Continue'
        $out = & git -C $Repo @GitArgs 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
    }

    function New-FeedFixture {
        $ErrorActionPreference = 'Continue'
        $root   = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $origin = Join-Path $root 'origin.git'
        $work   = Join-Path $root 'work'
        New-Item -ItemType Directory -Path $root | Out-Null

        & git init --quiet --bare $origin | Out-Null
        & git init --quiet $work | Out-Null
        foreach ($a in @(
            @('config', 'user.name', 'Feed Test'),
            @('config', 'user.email', 'feed-test@example.invalid'),
            @('config', 'core.autocrlf', 'false'),
            @('checkout', '--quiet', '-b', 'data'))) {
            & git -C $work @a | Out-Null
        }

        New-Item -ItemType Directory -Path (Join-Path $work 'data') | Out-Null
        Set-Content -LiteralPath (Join-Path $work 'data\feed.json') -Value '{"n":1}' -Encoding ascii

        & git -C $work add -A | Out-Null
        & git -C $work commit --quiet -m 'initial' | Out-Null
        & git -C $work remote add origin $origin | Out-Null
        & git -C $work push --quiet -u origin data 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'fixture push failed' }

        return $work
    }

    # Runs $Body in a fresh PowerShell process with feed_git.ps1 dot-sourced
    # and pointed at $Repo. Anything the body writes as "RESULT:<json>" comes
    # back parsed in .Result.
    function Invoke-FeedHarness {
        param([string]$Repo, [string]$Body)

        $q = { param($s) "'" + ($s -replace "'", "''") + "'" }
        $script = @"
. $(& $q $script:FeedGit)
`$script:FeedName     = 'test'
`$script:FeedRepo     = $(& $q $Repo)
`$script:FeedLogPath  = Join-Path `$script:FeedRepo 'logs\feeds.log'
`$script:FeedLockPath = Join-Path `$script:FeedRepo 'logs\git.lock'
function Out-Result(`$o) { 'RESULT:' + (`$o | ConvertTo-Json -Compress -Depth 4) }
$Body
"@
        $path = Join-Path $TestDrive ("harness-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
        Set-Content -LiteralPath $path -Value $script -Encoding UTF8

        $ErrorActionPreference = 'Continue'
        $out  = & $script:Shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path 2>&1
        $code = $LASTEXITCODE
        $text = ($out | ForEach-Object { "$_" }) -join "`n"

        $resultLine = ($out | ForEach-Object { "$_" } | Where-Object { $_ -like 'RESULT:*' } | Select-Object -Last 1)
        $result = if ($resultLine) { $resultLine.Substring(7) | ConvertFrom-Json } else { $null }

        [pscustomobject]@{ ExitCode = $code; Output = $text; Result = $result }
    }

    function Get-FeedLog {
        param([string]$Repo)
        $p = Join-Path $Repo 'logs\feeds.log'
        if (Test-Path -LiteralPath $p) { Get-Content -LiteralPath $p -Raw } else { '' }
    }
}


Describe 'Invoke-Git on success' {
    BeforeAll { $script:Repo = New-FeedFixture }

    It 'returns exit code 0 and the output for an up-to-date pull' {
        $run = Invoke-FeedHarness -Repo $script:Repo -Body @'
$r = Invoke-Git -Arguments @('pull', 'origin', 'data')
Out-Result @{ ExitCode = $r.ExitCode; IsInt = ($r.ExitCode -is [int]); Output = $r.Output; TimedOut = $r.TimedOut }
'@
        $run.ExitCode        | Should -Be 0 -Because $run.Output
        $run.Result          | Should -Not -BeNullOrEmpty -Because $run.Output
        # The original bug: Start-Process -PassThru left ExitCode $null, so
        # this exact call was treated as a failure.
        $run.Result.ExitCode | Should -Be 0
        $run.Result.IsInt    | Should -BeTrue
        $run.Result.TimedOut | Should -BeFalse
        $run.Result.Output   | Should -Match 'Already up.to.date'
    }

    It 'lets Invoke-GitOrFail pass a successful call through without exiting' {
        $run = Invoke-FeedHarness -Repo $script:Repo -Body @'
$r = Invoke-GitOrFail -Arguments @('rev-parse', '--abbrev-ref', 'HEAD')
Out-Result @{ ExitCode = $r.ExitCode; Output = $r.Output }
exit 0
'@
        $run.ExitCode        | Should -Be 0 -Because $run.Output
        $run.Result.ExitCode | Should -Be 0
        $run.Result.Output   | Should -Be 'data'
        Get-FeedLog $script:Repo | Should -Not -Match "`terror`t"
    }

    It 'passes arguments with spaces and quotes to git intact' {
        $msg = 'Update "feed" 2026-12-15 09:37'
        Set-Content -LiteralPath (Join-Path $script:Repo 'data\feed.json') -Value '{"n":2}' -Encoding ascii
        $run = Invoke-FeedHarness -Repo $script:Repo -Body @"
Invoke-GitOrFail -Arguments @('add', 'data/feed.json') | Out-Null
`$r = Invoke-GitOrFail -Arguments @('commit', '-m', '$($msg -replace "'", "''")')
Out-Result @{ ExitCode = `$r.ExitCode }
exit 0
"@
        $run.ExitCode        | Should -Be 0 -Because $run.Output
        $run.Result.ExitCode | Should -Be 0
        (Invoke-NativeGit $script:Repo @('log', '-1', '--format=%s')).Output | Should -Be $msg
    }
}


Describe 'Invoke-Git on failure' {
    BeforeAll { $script:Repo = New-FeedFixture }

    It 'reports the real exit code of a failing git command' {
        $expected = (Invoke-NativeGit $script:Repo @('rev-parse', '--verify', 'no-such-ref')).ExitCode
        $expected | Should -Not -Be 0

        $run = Invoke-FeedHarness -Repo $script:Repo -Body @'
$r = Invoke-Git -Arguments @('rev-parse', '--verify', 'no-such-ref')
Out-Result @{ ExitCode = $r.ExitCode; IsInt = ($r.ExitCode -is [int]); Output = $r.Output; TimedOut = $r.TimedOut }
'@
        $run.Result          | Should -Not -BeNullOrEmpty -Because $run.Output
        $run.Result.ExitCode | Should -Be $expected
        $run.Result.IsInt    | Should -BeTrue
        $run.Result.TimedOut | Should -BeFalse
        $run.Result.Output   | Should -Match 'fatal'
    }

    It 'makes Invoke-GitOrFail exit 1 and log the git exit code' {
        $expected = (Invoke-NativeGit $script:Repo @('checkout', 'no-such-branch')).ExitCode
        $expected | Should -Not -Be 0

        $run = Invoke-FeedHarness -Repo $script:Repo -Body @'
Invoke-GitOrFail -Arguments @('checkout', 'no-such-branch') | Out-Null
Out-Result @{ Reached = $true }
exit 0
'@
        $run.ExitCode | Should -Be 1 -Because $run.Output
        $run.Result   | Should -BeNullOrEmpty -Because 'Invoke-GitOrFail must stop the script'
        Get-FeedLog $script:Repo | Should -Match ([regex]::Escape("git checkout no-such-branch failed ($expected)"))
    }
}


Describe 'Failure between git add and git commit' {
    BeforeAll { $script:Repo = New-FeedFixture }

    It 'fails loudly, and the next run starts from a clean index on origin/data' {
        $refLock = Join-Path $script:Repo '.git\refs\heads\data.lock'

        # Run 1 reproduces the 2026-09-30 incident: a crashed git process left
        # refs/heads/data.lock behind, so the run stages its change and then
        # cannot commit.
        $run1 = Invoke-FeedHarness -Repo $script:Repo -Body @"
Start-Feed -Name 'test' -RepoPath `$script:FeedRepo
Set-Content -LiteralPath (Join-Path `$script:FeedRepo 'data\feed.json') -Value '{"n":99}' -Encoding ascii
Invoke-GitOrFail -Arguments @('add', 'data/feed.json') | Out-Null
New-Item -ItemType File -Path $("'" + ($refLock -replace "'", "''") + "'") -Force | Out-Null
Invoke-GitOrFail -Arguments @('commit', '-m', 'should not land') | Out-Null
Exit-Feed -Code 0 -Result 'ok'
"@
        $run1.ExitCode | Should -Be 1 -Because $run1.Output
        Get-FeedLog $script:Repo | Should -Match "`terror`tgit commit -m should not land failed \(\d+\)"
        Test-Path -LiteralPath (Join-Path $script:Repo 'logs\git.lock') | Should -BeFalse -Because 'Exit-Feed releases the feed mutex'

        # Age the ref lock past the stale threshold so the next run's
        # Clear-StaleGitLocks treats it as wreckage.
        (Get-Item -LiteralPath $refLock).LastWriteTime = (Get-Date).AddMinutes(-30)

        $run2 = Invoke-FeedHarness -Repo $script:Repo -Body @'
Start-Feed -Name 'test' -RepoPath $script:FeedRepo
$cached = Invoke-Git -Arguments @('diff', '--cached', '--name-only')
$status = Invoke-Git -Arguments @('status', '--porcelain', '--untracked-files=no')
$head   = Invoke-Git -Arguments @('rev-parse', 'HEAD')
$remote = Invoke-Git -Arguments @('rev-parse', 'origin/data')
Out-Result @{ Cached = $cached.Output; CachedCode = $cached.ExitCode; Status = $status.Output; Head = $head.Output; Remote = $remote.Output }
Exit-Feed -Code 0 -Result 'ok'
'@
        $run2.ExitCode | Should -Be 0 -Because $run2.Output
        $run2.Result.CachedCode | Should -Be 0
        $run2.Result.Cached     | Should -BeNullOrEmpty -Because 'no staged-but-uncommitted change may survive'
        $run2.Result.Status     | Should -BeNullOrEmpty
        $run2.Result.Head       | Should -Be $run2.Result.Remote
        Test-Path -LiteralPath $refLock | Should -BeFalse

        $log = Get-FeedLog $script:Repo
        $log | Should -Match "`tlock-cleared`t"
        $log | Should -Match "`trepairing`t.*dirty index or working tree"
        $log | Should -Match "`trepaired`t"

        Get-Content -LiteralPath (Join-Path $script:Repo 'data\feed.json') -Raw | Should -Match '"n":1'
    }
}
