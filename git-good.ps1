param(
    [Parameter(Position = 0)]
    [ValidateSet(
        "menu", "status", "commit", "branch", "stash", "rescue", "sync",
        "check", "install-hooks", "uninstall-hooks",
        "hook-pre-commit", "hook-commit-msg"
    )]
    [string]$Command = "menu",

    [Parameter(Position = 1)]
    [string]$Arg1 = ""
)

$ErrorActionPreference = 'Continue'
if ($PSVersionTable.PSVersion.Major -ge 7) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$script:IsWin = ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows)
$script:SelfPath = if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
$script:RepoRoot = $null

function Test-GitAvailable {
    return ($null -ne (Get-Command git -ErrorAction SilentlyContinue))
}

function Resolve-RepoRoot {
    $r = git rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($r)) {
        $script:RepoRoot = [System.IO.Path]::GetFullPath($r.Trim())
        return $true
    }
    return $false
}

function Invoke-GitRepo([string[]]$GitArgs) {
    if ($script:RepoRoot) {
        return @(& git -C "$($script:RepoRoot)" @GitArgs 2>$null)
    }
    return @(& git @GitArgs 2>$null)
}

function Invoke-GitRepoPassthrough([string[]]$GitArgs) {
    if ($script:RepoRoot) {
        & git -C "$($script:RepoRoot)" @GitArgs
    } else {
        & git @GitArgs
    }
    return $LASTEXITCODE
}

function Test-HasHead {
    Invoke-GitRepo @("rev-parse", "--verify", "HEAD") | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Test-HasParentCommit {
    Invoke-GitRepo @("rev-parse", "--verify", "HEAD~1") | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Get-HooksDir {
    $p = (Invoke-GitRepo @("rev-parse", "--git-path", "hooks") | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }
    if (-not [System.IO.Path]::IsPathRooted($p)) {
        $base = if ($script:RepoRoot) { $script:RepoRoot } else { (Get-Location).Path }
        $p = Join-Path $base $p
    }
    return [System.IO.Path]::GetFullPath($p)
}

function Get-ConfigPath([switch]$Global) {
    if (-not $Global -and $script:RepoRoot) {
        return (Join-Path $script:RepoRoot ".git-good.json")
    }
    return (Join-Path $HOME ".git-good.json")
}

function Get-GitGoodConfig {
    $cfg = @{
        StrictConventionalCommits = $true
        MaxFileSizeMB             = 5
        DebugCheckMode            = "Warn"
        ProtectedBranches         = @("main", "master")
        WarnSubjectLength         = 72
    }

    foreach ($p in @((Get-ConfigPath -Global), (Get-ConfigPath))) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
            try {
                $raw = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
                if ($null -ne $raw.StrictConventionalCommits) { $cfg.StrictConventionalCommits = [bool]$raw.StrictConventionalCommits }
                if ($null -ne $raw.MaxFileSizeMB -and [int]$raw.MaxFileSizeMB -gt 0) { $cfg.MaxFileSizeMB = [int]$raw.MaxFileSizeMB }
                if ($raw.DebugCheckMode -in @("Warn", "Block", "Off")) { $cfg.DebugCheckMode = [string]$raw.DebugCheckMode }
                if ($null -ne $raw.ProtectedBranches) { $cfg.ProtectedBranches = @($raw.ProtectedBranches) }
                if ($null -ne $raw.WarnSubjectLength -and [int]$raw.WarnSubjectLength -ge 40) { $cfg.WarnSubjectLength = [int]$raw.WarnSubjectLength }
            } catch {}
        }
    }
    return $cfg
}

function Save-GitGoodConfig($cfg, [switch]$Global) {
    $target = Get-ConfigPath -Global:$Global
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $json = $cfg | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($target, $json, $utf8NoBom)
    return $target
}

function Get-CurrentBranch {
    if (-not (Test-HasHead)) {
        $b = (Invoke-GitRepo @("symbolic-ref", "--short", "HEAD") | Select-Object -First 1)
        if ($LASTEXITCODE -eq 0 -and $b) { return $b }
        return "(no commits)"
    }
    $branch = (Invoke-GitRepo @("symbolic-ref", "--short", "HEAD") | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and $branch) { return $branch }
    $sha = (Invoke-GitRepo @("rev-parse", "--short", "HEAD") | Select-Object -First 1)
    return "DETACHED@$sha"
}

function Get-UpstreamStatus {
    if (-not (Test-HasHead)) { return @{ HasUpstream = $false; Label = "" } }
    $up = (Invoke-GitRepo @("rev-parse", "--abbrev-ref", "--symbolic-full-name", '@{upstream}') | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($up)) {
        return @{ HasUpstream = $false; Label = " (local)" }
    }
    $counts = (Invoke-GitRepo @("rev-list", "--left-right", "--count", 'HEAD...@{upstream}') | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($counts)) {
        $parts = ($counts.Trim() -split '\s+')
        if ($parts.Count -eq 2) {
            return @{ HasUpstream = $true; Upstream = $up; Ahead = [int]$parts[0]; Behind = [int]$parts[1]; Label = " [+$($parts[0])/-$($parts[1])]" }
        }
    }
    return @{ HasUpstream = $true; Upstream = $up; Ahead = 0; Behind = 0; Label = "" }
}

function Unquote-GitPath([string]$p) {
    if ($p.Length -ge 2 -and $p.StartsWith('"') -and $p.EndsWith('"')) {
        $p = $p.Substring(1, $p.Length - 2)
        $p = $p -replace '\\"', '"' -replace '\\\\', '\'
    }
    return $p
}

function Get-RepoFiles {
    $lines = Invoke-GitRepo @("-c", "core.quotepath=false", "status", "--porcelain=v1")
    $list = @()
    foreach ($line in $lines) {
        if ([string]::IsNullOrEmpty($line) -or $line.Length -lt 4) { continue }
        $x = $line[0]
        $y = $line[1]
        $rawPath = $line.Substring(3)
        if (($x -eq 'R' -or $x -eq 'C') -and $rawPath -match '^.+? -> (.+)$') {
            $rawPath = $Matches[1]
        }
        $path = Unquote-GitPath $rawPath
        $conflict = ($x -eq 'U' -or $y -eq 'U' -or ($x -eq 'A' -and $y -eq 'A') -or ($x -eq 'D' -and $y -eq 'D'))
        $list += [PSCustomObject]@{
            X         = $x
            Y         = $y
            Path      = $path
            Staged    = ($x -ne ' ' -and $x -ne '?' -and -not $conflict)
            Unstaged  = ($y -ne ' ' -and -not $conflict)
            Untracked = ($x -eq '?' -and $y -eq '?')
            Conflict  = $conflict
        }
    }
    return ,$list
}

function Test-IsBinaryFile([string]$fullPath) {
    try {
        $stream = [System.IO.File]::OpenRead($fullPath)
        try {
            $buf = New-Object byte[] 512
            $read = $stream.Read($buf, 0, $buf.Length)
            for ($i = 0; $i -lt $read; $i++) {
                if ($buf[$i] -eq 0) { return $true }
            }
            return $false
        } finally {
            $stream.Dispose()
        }
    } catch {
        return $false
    }
}

function Invoke-PreCommitCheck([switch]$Interactive) {
    $cfg = Get-GitGoodConfig
    $stagedFiles = Invoke-GitRepo @("-c", "core.quotepath=false", "diff", "--cached", "--name-only", "--diff-filter=ACMR")
    $stagedFiles = @($stagedFiles | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { Unquote-GitPath $_ })

    if ($stagedFiles.Count -eq 0) {
        if ($Interactive) {
            Write-Host "No staged files to check." -ForegroundColor Yellow
        }
        return 0
    }

    $errors = @()
    $warnings = @()

    $blockedFilePatterns = @(
        '(^|/)\.env$',
        '(^|/)\.env\.(?!example$|sample$|template$).+$',
        '(^|/)id_(rsa|dsa|ed25519|ecdsa)$',
        '\.(pem|key|p12|pfx|keystore)$'
    )

    $secretPatterns = @(
        @{ Name = "Private Key Block";    Regex = '-----BEGIN (RSA |EC |OPENSSH |DSA |PGP )?PRIVATE KEY-----' },
        @{ Name = "AWS Access Key";       Regex = '\b(AKIA|ASIA)[0-9A-Z]{16}\b' },
        @{ Name = "GitHub Token";         Regex = '\b((ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b' },
        @{ Name = "API Key (sk-*)";       Regex = '\bsk-(proj-|ant-api\d+-|live_|test_)[A-Za-z0-9_-]{20,}\b' },
        @{ Name = "Slack Token";          Regex = '\bxox[baprs]-[0-9A-Za-z-]{10,}\b' },
        @{ Name = "Hardcoded Credential"; Regex = '(?i)\b(api[_-]?key|client[_-]?secret|access[_-]?token|auth[_-]?token|password|passwd|db_pass|private[_-]?key)\b\s*[:=]\s*[''"](?!.*?(example|placeholder|changeme|your[_-]|dummy|xxxx|12345678))[^''"\s]{8,}[''"]' }
    )

    $maxBytes = [long]$cfg.MaxFileSizeMB * 1MB

    foreach ($file in $stagedFiles) {
        foreach ($pat in $blockedFilePatterns) {
            if ($file -match $pat) {
                $errors += "Sensitive file staged: $file"
                break
            }
        }

        $fullPath = Join-Path $script:RepoRoot $file
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $size = (Get-Item -LiteralPath $fullPath).Length
            if ($size -gt $maxBytes) {
                $mb = [Math]::Round($size / 1MB, 2)
                $errors += "Large file ($mb MB > $($cfg.MaxFileSizeMB) MB): $file"
            }
        }

        $diffLines = Invoke-GitRepo @("-c", "core.quotepath=false", "diff", "--cached", "-U0", "--", $file)
        foreach ($dl in $diffLines) {
            if ([string]::IsNullOrEmpty($dl) -or $dl -notmatch '^\+' -or $dl -match '^\+\+\+\s') { continue }
            $content = $dl.Substring(1)
            $snippet = $content.Trim()
            if ($snippet.Length -gt 75) { $snippet = $snippet.Substring(0, 72) + "..." }

            if ($content -match '^(<{7}|={7}|>{7})(\s|$)') {
                $errors += "Merge conflict marker in $file`: $snippet"
            }

            foreach ($sp in $secretPatterns) {
                if ($content -match $sp.Regex) {
                    $errors += "$($sp.Name) detected in $file"
                }
            }

            if ($cfg.DebugCheckMode -ne "Off") {
                if ($content -match '(?<![A-Za-z0-9_])(debugger\s*;?|console\.(log|debug)\s*\(|Write-Host\s+[''"]DEBUG|binding\.pry\b|pdb\.set_trace\s*\()') {
                    $msg = "Debug leftover in $file`: $snippet"
                    if ($cfg.DebugCheckMode -eq "Block") {
                        $errors += $msg
                    } else {
                        $warnings += $msg
                    }
                }
            }
        }
    }

    if ($warnings.Count -gt 0) {
        Write-Host ""
        Write-Host "[git-good] Warnings:" -ForegroundColor Yellow
        foreach ($w in ($warnings | Select-Object -Unique)) {
            Write-Host "  ! $w" -ForegroundColor Yellow
        }
    }

    if ($errors.Count -gt 0) {
        Write-Host ""
        Write-Host "[git-good] Pre-commit check FAILED:" -ForegroundColor Red
        foreach ($e in ($errors | Select-Object -Unique)) {
            Write-Host "  X $e" -ForegroundColor Red
        }
        Write-Host ""
        Write-Host "Fix the issues above (or bypass in an emergency with: git commit --no-verify)" -ForegroundColor DarkGray
        return 1
    }

    if ($Interactive) {
        Write-Host "[git-good] All $($stagedFiles.Count) staged file(s) passed safety checks." -ForegroundColor Green
    }
    return 0
}

function Invoke-CommitMsgCheck([string]$msgPath) {
    $cfg = Get-GitGoodConfig
    if ([string]::IsNullOrWhiteSpace($msgPath) -or -not (Test-Path -LiteralPath $msgPath)) {
        Write-Host "[git-good] Commit message file not found: $msgPath" -ForegroundColor Red
        return 1
    }

    $rawLines = Get-Content -LiteralPath $msgPath
    $cleanLines = @()
    foreach ($line in $rawLines) {
        if ($line -match '^#\s*-+ >8 -+') { break }
        if ($line -notmatch '^\s*#') { $cleanLines += $line }
    }

    $subject = ""
    foreach ($cl in $cleanLines) {
        if (-not [string]::IsNullOrWhiteSpace($cl)) {
            $subject = $cl.Trim()
            break
        }
    }

    if ([string]::IsNullOrWhiteSpace($subject)) {
        Write-Host "[git-good] Commit message cannot be empty." -ForegroundColor Red
        return 1
    }

    if ($subject -match '^(Merge |Revert "|(fixup|squash|amend)! )') {
        return 0
    }

    if ($cfg.StrictConventionalCommits) {
        $convRegex = '^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([a-zA-Z0-9._/-]+\))?!?: .{3,}$'
        if ($subject -notmatch $convRegex) {
            Write-Host ""
            Write-Host "[git-good] Invalid commit message format!" -ForegroundColor Red
            Write-Host "  Your message : '$subject'" -ForegroundColor Yellow
            Write-Host "  Expected     : <type>(<optional-scope>): <description>" -ForegroundColor Cyan
            Write-Host "  Valid types  : feat, fix, docs, style, refactor, perf, test, build, ci, chore, revert" -ForegroundColor Gray
            Write-Host "  Examples     : feat(auth): add OAuth2 token refresh" -ForegroundColor Green
            Write-Host "                 fix: prevent crash on empty stash list" -ForegroundColor Green
            Write-Host ""
            return 1
        }
    } elseif ($subject.Length -lt 4 -or $subject -match '^(wip|tmp|temp|asdf|test|fix)$') {
        Write-Host "[git-good] Commit message '$subject' is too short or non-descriptive." -ForegroundColor Red
        return 1
    }

    if ($subject.Length -gt $cfg.WarnSubjectLength) {
        Write-Host "[git-good] Note: Subject is $($subject.Length) chars (recommended <= $($cfg.WarnSubjectLength))." -ForegroundColor Yellow
    }

    return 0
}

function Get-HookStatus {
    $hooksDir = Get-HooksDir
    if (-not $hooksDir) { return @{ PreCommit = "No Repo"; CommitMsg = "No Repo" } }
    $res = @{}
    foreach ($pair in @(@("PreCommit", "pre-commit"), @("CommitMsg", "commit-msg"))) {
        $p = Join-Path $hooksDir $pair[1]
        if (-not (Test-Path -LiteralPath $p)) {
            $res[$pair[0]] = "Not Installed"
        } else {
            $txt = Get-Content -LiteralPath $p -Raw -ErrorAction SilentlyContinue
            if ($txt -match 'GIT-GOOD-MANAGED') {
                $res[$pair[0]] = "Installed (git-good)"
            } else {
                $res[$pair[0]] = "Custom Hook Exists"
            }
        }
    }
    return $res
}

function Install-GitGoodHooks([switch]$Quiet) {
    if ([string]::IsNullOrWhiteSpace($script:SelfPath) -or -not (Test-Path -LiteralPath $script:SelfPath)) {
        Write-Host "Cannot install hooks: save git-good.ps1 to a file on disk first." -ForegroundColor Red
        return
    }
    $hooksDir = Get-HooksDir
    if (-not $hooksDir) {
        Write-Host "Not inside a Git repository." -ForegroundColor Red
        return
    }
    if (-not (Test-Path -LiteralPath $hooksDir)) {
        New-Item -ItemType Directory -Path $hooksDir -Force | Out-Null
    }

    $posixScript = ($script:SelfPath -replace '\\', '/') -replace '"', '\"'
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false

    $specs = @(
        @{ File = "pre-commit"; Cmd = "hook-pre-commit"; Args = '"$@"' },
        @{ File = "commit-msg"; Cmd = "hook-commit-msg"; Args = '"$1"' }
    )

    foreach ($sp in $specs) {
        $target = Join-Path $hooksDir $sp.File
        if (Test-Path -LiteralPath $target) {
            $existing = Get-Content -LiteralPath $target -Raw -ErrorAction SilentlyContinue
            if ($existing -notmatch 'GIT-GOOD-MANAGED') {
                $bak = "$target.bak"
                Copy-Item -LiteralPath $target -Destination $bak -Force
                if (-not $Quiet) {
                    Write-Host "Backed up existing $($sp.File) to $($sp.File).bak" -ForegroundColor Yellow
                }
            }
        }

        $shim = @"
#!/bin/sh
# GIT-GOOD-MANAGED
if command -v pwsh >/dev/null 2>&1; then
    exec pwsh -NoProfile -ExecutionPolicy Bypass -File "$posixScript" $($sp.Cmd) $($sp.Args)
else
    exec powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$posixScript" $($sp.Cmd) $($sp.Args)
fi
"@
        $lfContent = ($shim -replace "`r`n", "`n")
        [System.IO.File]::WriteAllText($target, $lfContent, $utf8NoBom)

        if (-not $script:IsWin -and (Get-Command chmod -ErrorAction SilentlyContinue)) {
            & chmod +x $target
        }
    }

    if (-not $Quiet) {
        Write-Host "Installed git-good hooks (pre-commit, commit-msg) into:" -ForegroundColor Green
        Write-Host "  $hooksDir" -ForegroundColor Cyan
    }
}

function Uninstall-GitGoodHooks([switch]$Quiet) {
    $hooksDir = Get-HooksDir
    if (-not $hooksDir) { return }
    foreach ($name in @("pre-commit", "commit-msg")) {
        $target = Join-Path $hooksDir $name
        if (Test-Path -LiteralPath $target) {
            $txt = Get-Content -LiteralPath $target -Raw -ErrorAction SilentlyContinue
            if ($txt -match 'GIT-GOOD-MANAGED') {
                Remove-Item -LiteralPath $target -Force
                $bak = "$target.bak"
                if (Test-Path -LiteralPath $bak) {
                    Move-Item -LiteralPath $bak -Destination $target -Force
                }
                if (-not $Quiet) {
                    Write-Host "Removed git-good $name hook." -ForegroundColor Yellow
                }
            }
        }
    }
}

function Install-ProfileShortcut {
    if ([string]::IsNullOrWhiteSpace($script:SelfPath) -or -not (Test-Path -LiteralPath $script:SelfPath)) {
        Write-Host "Cannot register shortcut: save git-good.ps1 to a file on disk first." -ForegroundColor Red
        return
    }
    $profDir = Split-Path $PROFILE -Parent
    if (-not (Test-Path -LiteralPath $profDir)) {
        New-Item -ItemType Directory -Path $profDir -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $PROFILE)) {
        New-Item -ItemType File -Path $PROFILE -Force | Out-Null
    }
    $content = Get-Content -LiteralPath $PROFILE -Raw -ErrorAction SilentlyContinue
    if ($content -match 'function gg\s*\{') {
        Write-Host "'gg' shortcut already exists in $PROFILE" -ForegroundColor Yellow
        return
    }
    $escapedPath = $script:SelfPath -replace "'", "''"
    $snippet = "`r`nfunction gg { & '$escapedPath' @args }`r`n"
    Add-Content -LiteralPath $PROFILE -Value $snippet
    Write-Host "Added 'gg' command to your PowerShell profile: $PROFILE" -ForegroundColor Green
    Write-Host "Restart PowerShell (or run '. `$PROFILE') to use 'gg' anywhere!" -ForegroundColor Cyan
}

function Clear-ScreenClean {
    [Console]::BackgroundColor = [ConsoleColor]::Black
    [Console]::ForegroundColor = [ConsoleColor]::Gray
    [Console]::Clear()
}

function Write-TUI([int]$x, [int]$y, [string]$text, [ConsoleColor]$fg = [ConsoleColor]::Gray, [ConsoleColor]$bg = [ConsoleColor]::Black) {
    $w = [Console]::WindowWidth
    $h = [Console]::WindowHeight
    if ($x -lt 0 -or $y -lt 0 -or $y -ge $h -or $x -ge $w) { return }
    $safeLimit = if ($y -eq ($h - 1)) { $w - 1 - $x } else { $w - $x }
    if ($safeLimit -le 0) { return }
    $clean = $text -replace '[\x00-\x1F\x7F]', ' '
    if ($clean.Length -gt $safeLimit) { $clean = $clean.Substring(0, $safeLimit) }
    [Console]::SetCursorPosition($x, $y)
    [Console]::ForegroundColor = $fg
    [Console]::BackgroundColor = $bg
    [Console]::Write($clean)
}

function Draw-Header([string]$subtitle) {
    $w = [Console]::WindowWidth
    $repoName = if ($script:RepoRoot) { Split-Path $script:RepoRoot -Leaf } else { "git" }
    $branch = Get-CurrentBranch
    $up = Get-UpstreamStatus
    $bar = (" GIT GOOD  |  $repoName  |  $branch$($up.Label)  |  $subtitle ").PadRight($w)
    Write-TUI 0 0 $bar ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)
}

function Draw-Footer([string]$hints) {
    $w = [Console]::WindowWidth
    $y = [Console]::WindowHeight - 1
    Write-TUI 0 $y (" " + $hints).PadRight([Math]::Max(1, $w - 1)) ([ConsoleColor]::White) ([ConsoleColor]::DarkBlue)
}

function Show-PausePrompt([string]$msg = "Press any key to continue...") {
    Write-Host ""
    Write-Host $msg -ForegroundColor DarkGray
    [void][Console]::ReadKey($true)
}

function Confirm-Action([string]$prompt) {
    Write-Host ""
    Write-Host "$prompt [y/N]: " -ForegroundColor Yellow -NoNewline
    $k = [Console]::ReadKey($true)
    Write-Host $k.KeyChar
    return ($k.Key -eq [ConsoleKey]::Y)
}

function Read-StyledLine([string]$subtitle, [string]$prompt, [string]$prefixPreview = "", [string]$initial = "", [int]$warnLen = 50, [int]$maxLen = 72, [bool]$allowEmpty = $false) {
    $buf = $initial
    $cursor = $buf.Length
    $searchScroll = 0

    while ($true) {
        Clear-ScreenClean
        Draw-Header $subtitle
        $w = [Console]::WindowWidth
        Write-TUI 2 3 $prompt ([ConsoleColor]::Cyan)

        $avail = [Math]::Max(10, $w - 6 - $prefixPreview.Length)
        if ($cursor -lt $searchScroll) { $searchScroll = $cursor }
        if ($cursor -gt ($searchScroll + $avail)) { $searchScroll = $cursor - $avail }
        $visibleBuf = if ($buf.Length -gt $searchScroll) {
            $take = [Math]::Min($avail, $buf.Length - $searchScroll)
            $buf.Substring($searchScroll, $take)
        } else { "" }

        $fullLen = ($prefixPreview + $buf).Length
        $meterCol = if ($fullLen -le $warnLen) { [ConsoleColor]::Green } elseif ($fullLen -le $maxLen) { [ConsoleColor]::Yellow } else { [ConsoleColor]::Red }

        Write-TUI 2 5 ("> " + $prefixPreview) ([ConsoleColor]::DarkGray)
        Write-TUI (4 + $prefixPreview.Length) 5 $visibleBuf ([ConsoleColor]::White)
        if ($maxLen -gt 0) {
            Write-TUI 2 7 ("Length: $fullLen / $maxLen (recommended)") $meterCol
        }
        Draw-Footer "Enter: Confirm | Left/Right/Home/End: Edit | Ctrl+U: Clear | Esc: Cancel"

        [Console]::CursorVisible = $true
        $cx = [Math]::Min($w - 2, 4 + $prefixPreview.Length + ($cursor - $searchScroll))
        [Console]::SetCursorPosition($cx, 5)

        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::Escape) {
            [Console]::CursorVisible = $false
            return $null
        } elseif ($k.Key -eq [ConsoleKey]::Enter) {
            if ($buf.Trim().Length -eq 0 -and -not $allowEmpty) { continue }
            [Console]::CursorVisible = $false
            return $buf.Trim()
        } elseif ($k.Key -eq [ConsoleKey]::LeftArrow) {
            if ($cursor -gt 0) { $cursor-- }
        } elseif ($k.Key -eq [ConsoleKey]::RightArrow) {
            if ($cursor -lt $buf.Length) { $cursor++ }
        } elseif ($k.Key -eq [ConsoleKey]::Home) {
            $cursor = 0
        } elseif ($k.Key -eq [ConsoleKey]::End) {
            $cursor = $buf.Length
        } elseif ($k.Modifiers -band [ConsoleModifiers]::Control -and $k.Key -eq [ConsoleKey]::U) {
            $buf = ""; $cursor = 0; $searchScroll = 0
        } elseif ($k.Key -eq [ConsoleKey]::Backspace) {
            if ($cursor -gt 0) {
                $buf = $buf.Remove($cursor - 1, 1)
                $cursor--
            }
        } elseif ($k.Key -eq [ConsoleKey]::Delete) {
            if ($cursor -lt $buf.Length) {
                $buf = $buf.Remove($cursor, 1)
            }
        } elseif ($k.KeyChar -ge ' ' -and $k.KeyChar -ne "`0" -and -not ($k.Modifiers -band [ConsoleModifiers]::Control)) {
            $buf = $buf.Insert($cursor, $k.KeyChar.ToString())
            $cursor++
        }
    }
}

function Show-Pager([string]$title, [string[]]$rawLines, [switch]$DiffColoring) {
    $lines = @()
    foreach ($rl in $rawLines) {
        $expanded = ($rl -replace "`t", "    ") -replace '[\x00-\x1F\x7F]', ' '
        $lines += $expanded
    }
    if ($lines.Count -eq 0) { $lines = @("(empty)") }

    $scroll = 0
    $search = ""
    $searchMode = $false
    [Console]::CursorVisible = $false

    while ($true) {
        $h = [Console]::WindowHeight
        $w = [Console]::WindowWidth
        $viewH = [Math]::Max(3, $h - 4)
        $maxScroll = [Math]::Max(0, $lines.Count - $viewH)
        if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
        if ($scroll -lt 0) { $scroll = 0 }

        Clear-ScreenClean
        $pct = if ($lines.Count -le $viewH) { 100 } else { [Math]::Round((($scroll + $viewH) / $lines.Count) * 100) }
        Draw-Header "$title  ($($scroll + 1)/$($lines.Count) - $pct%)"

        if ($searchMode) {
            Write-TUI 1 1 ("Search: " + $search + "_").PadRight($w - 2) ([ConsoleColor]::Yellow)
        } elseif ($search -ne "") {
            Write-TUI 1 1 ("Filter highlight: '$search'  (N: Next match, /: New search)").PadRight($w - 2) ([ConsoleColor]::DarkCyan)
        }

        for ($r = 0; $r -lt $viewH; $r++) {
            $idx = $scroll + $r
            if ($idx -ge $lines.Count) { break }
            $txt = $lines[$idx]
            $col = [ConsoleColor]::Gray
            $bg = [ConsoleColor]::Black

            if ($DiffColoring) {
                if ($txt -match '^\+\+\+|^---|^diff ') { $col = [ConsoleColor]::White }
                elseif ($txt -match '^\+') { $col = [ConsoleColor]::Green }
                elseif ($txt -match '^-') { $col = [ConsoleColor]::Red }
                elseif ($txt -match '^@@') { $col = [ConsoleColor]::Cyan }
                elseif ($txt -match '^\[.*\]$') { $col = [ConsoleColor]::Yellow }
            }
            if ($search -ne "" -and $txt.IndexOf($search, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $col = [ConsoleColor]::Black
                $bg = [ConsoleColor]::Yellow
            }
            Write-TUI 1 (2 + $r) $txt.PadRight($w - 2) $col $bg
        }

        if ($searchMode) {
            Draw-Footer "Type search query | Enter: Apply | Esc: Cancel Search"
        } else {
            Draw-Footer "Up/Down/PgUp/PgDn: Scroll | Home/End: Top/Bottom | /: Search | N: Next | Q/Esc: Back"
        }

        $k = [Console]::ReadKey($true)
        if ($searchMode) {
            if ($k.Key -eq [ConsoleKey]::Escape) {
                $search = ""; $searchMode = $false
            } elseif ($k.Key -eq [ConsoleKey]::Enter) {
                $searchMode = $false
                if ($search -ne "") {
                    for ($i = $scroll; $i -lt $lines.Count; $i++) {
                        if ($lines[$i].IndexOf($search, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                            $scroll = $i; break
                        }
                    }
                }
            } elseif ($k.Key -eq [ConsoleKey]::Backspace) {
                if ($search.Length -gt 0) { $search = $search.Substring(0, $search.Length - 1) }
            } elseif ($k.KeyChar -ge ' ' -and $k.KeyChar -ne "`0") {
                $search += $k.KeyChar
            }
            continue
        }

        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K }   { if ($scroll -gt 0) { $scroll-- } }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } { if ($scroll -lt $maxScroll) { $scroll++ } }
            [ConsoleKey]::PageUp   { $scroll = [Math]::Max(0, $scroll - $viewH) }
            [ConsoleKey]::PageDown { $scroll = [Math]::Min($maxScroll, $scroll + $viewH) }
            [ConsoleKey]::Home     { $scroll = 0 }
            [ConsoleKey]::End      { $scroll = $maxScroll }
            [ConsoleKey]::Oem2     { $searchMode = $true; $search = "" }
            [ConsoleKey]::N {
                if ($search -ne "") {
                    for ($i = $scroll + 1; $i -lt $lines.Count; $i++) {
                        if ($lines[$i].IndexOf($search, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                            $scroll = $i; break
                        }
                    }
                }
            }
            { $_ -in [ConsoleKey]::Q, [ConsoleKey]::Escape, [ConsoleKey]::Enter } { return }
        }
    }
}

function Show-StageUI {
    $sel = 0
    $scroll = 0

    while ($true) {
        $files = Get-RepoFiles
        Clear-ScreenClean
        Draw-Header "Interactive Stager"

        $h = [Console]::WindowHeight
        $listHeight = [Math]::Max(3, $h - 5)

        if ($files.Count -eq 0) {
            Write-TUI 3 4 "Working tree clean! Nothing to stage or commit." ([ConsoleColor]::Green)
            Write-TUI 3 6 "Press [B] for branches, [R] for rescue/undo, or [Esc] for menu." ([ConsoleColor]::Gray)
        } else {
            if ($sel -ge $files.Count) { $sel = $files.Count - 1 }
            if ($sel -lt 0) { $sel = 0 }
            if ($sel -lt $scroll) { $scroll = $sel }
            if ($sel -ge ($scroll + $listHeight)) { $scroll = $sel - $listHeight + 1 }

            Write-TUI 2 2 "STAGED  UNSTAGED  FILE" ([ConsoleColor]::DarkCyan)
            $end = [Math]::Min($files.Count, $scroll + $listHeight)
            for ($i = $scroll; $i -lt $end; $i++) {
                $f = $files[$i]
                $row = 3 + ($i - $scroll)
                $isSel = ($i -eq $sel)
                $bg = if ($isSel) { [ConsoleColor]::DarkGray } else { [ConsoleColor]::Black }

                if ($f.Conflict) {
                    $sTag = "[CFL]"
                    $uTag = "[$($f.X)$($f.Y)]"
                    $sCol = [ConsoleColor]::Red
                    $uCol = [ConsoleColor]::Red
                } else {
                    $sTag = if ($f.Staged) { "[$($f.X)]" } else { "[ ]" }
                    $uTag = if ($f.Untracked) { "[?]" } elseif ($f.Unstaged) { "[$($f.Y)]" } else { "[ ]" }
                    $sCol = if ($f.Staged) { [ConsoleColor]::Green } else { [ConsoleColor]::DarkGray }
                    $uCol = if ($f.Untracked) { [ConsoleColor]::Magenta } elseif ($f.Unstaged) { [ConsoleColor]::Yellow } else { [ConsoleColor]::DarkGray }
                }
                $fCol = if ($isSel) { [ConsoleColor]::White } else { [ConsoleColor]::Gray }

                $marker = if ($isSel) { ">" } else { " " }
                Write-TUI 0 $row (" " * ([Console]::WindowWidth)) $fCol $bg
                Write-TUI 1 $row $marker ([ConsoleColor]::Cyan) $bg
                Write-TUI 3 $row $sTag $sCol $bg
                Write-TUI 10 $row $uTag $uCol $bg
                Write-TUI 18 $row $f.Path $fCol $bg
            }
        }

        Draw-Footer "Space: Stage/Unstage | P: Patch | A: All | U: Unstage | D: Diff | X: Discard | C: Commit | Esc: Back"
        $k = [Console]::ReadKey($true)

        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K } {
                if ($files.Count -gt 0) { $sel = ($sel + $files.Count - 1) % $files.Count }
            }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } {
                if ($files.Count -gt 0) { $sel = ($sel + 1) % $files.Count }
            }
            [ConsoleKey]::Spacebar {
                if ($files.Count -gt 0) {
                    $f = $files[$sel]
                    if ($f.Conflict) {
                        Clear-ScreenClean; [Console]::CursorVisible = $true
                        if (Confirm-Action "Mark conflicted file '$($f.Path)' as resolved (git add)?") {
                            Invoke-GitRepo @("add", "--", $f.Path) | Out-Null
                        }
                        [Console]::CursorVisible = $false
                    } elseif ($f.Staged -and -not $f.Unstaged) {
                        if (Test-HasHead) { Invoke-GitRepo @("reset", "HEAD", "--", $f.Path) | Out-Null }
                        else { Invoke-GitRepo @("rm", "--cached", "-q", "--", $f.Path) | Out-Null }
                    } else {
                        Invoke-GitRepo @("add", "--", $f.Path) | Out-Null
                    }
                }
            }
            [ConsoleKey]::P {
                if ($files.Count -gt 0 -and -not $files[$sel].Untracked) {
                    Clear-ScreenClean
                    [Console]::CursorVisible = $true
                    [void](Invoke-GitRepoPassthrough @("add", "-p", "--", $files[$sel].Path))
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::A {
                Invoke-GitRepo @("add", "-A") | Out-Null
            }
            [ConsoleKey]::U {
                if (Test-HasHead) { Invoke-GitRepo @("reset") | Out-Null }
                else { Invoke-GitRepo @("rm", "-r", "--cached", "-q", ".") | Out-Null }
            }
            { $_ -in [ConsoleKey]::D, [ConsoleKey]::Enter } {
                if ($files.Count -gt 0) {
                    $f = $files[$sel]
                    $fullPath = Join-Path $script:RepoRoot $f.Path
                    $outLines = @()
                    if ($f.Untracked) {
                        if (Test-Path -LiteralPath $fullPath -PathType Container) {
                            $outLines += "[Untracked Directory: $($f.Path)]"
                            $outLines += (Get-ChildItem -LiteralPath $fullPath -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 80 | ForEach-Object { "  + " + $_.FullName.Substring($script:RepoRoot.Length).TrimStart('\', '/') })
                        } elseif (Test-Path -LiteralPath $fullPath -PathType Leaf) {
                            if (Test-IsBinaryFile $fullPath) {
                                $kb = [Math]::Round((Get-Item -LiteralPath $fullPath).Length / 1KB, 1)
                                $outLines += "[Binary Untracked File: $($f.Path) ($kb KB)]"
                            } else {
                                $outLines += "[New Untracked File: $($f.Path)]"
                                $outLines += @(Get-Content -LiteralPath $fullPath -TotalCount 300 -ErrorAction SilentlyContinue)
                            }
                        }
                    } else {
                        $sd = Invoke-GitRepo @("-c", "core.quotepath=false", "diff", "--cached", "--", $f.Path)
                        if ($sd.Count -gt 0) {
                            $outLines += "[Staged Diff]"
                            $outLines += $sd
                            $outLines += ""
                        }
                        $ud = Invoke-GitRepo @("-c", "core.quotepath=false", "diff", "--", $f.Path)
                        if ($ud.Count -gt 0) {
                            $outLines += "[Unstaged Diff]"
                            $outLines += $ud
                        }
                    }
                    Show-Pager "Diff: $($f.Path)" $outLines -DiffColoring
                }
            }
            [ConsoleKey]::X {
                if ($files.Count -gt 0) {
                    $f = $files[$sel]
                    Clear-ScreenClean
                    [Console]::CursorVisible = $true
                    $fullPath = Join-Path $script:RepoRoot $f.Path
                    if ($f.Untracked) {
                        if (Confirm-Action "Permanently DELETE untracked item '$($f.Path)'?") {
                            if (Test-Path -LiteralPath $fullPath -PathType Container) {
                                Remove-Item -LiteralPath $fullPath -Recurse -Force
                            } elseif (Test-Path -LiteralPath $fullPath) {
                                Remove-Item -LiteralPath $fullPath -Force
                            }
                        }
                    } elseif ($f.Unstaged) {
                        if (Confirm-Action "Discard unstaged edits in '$($f.Path)'?") {
                            Invoke-GitRepo @("checkout", "--", $f.Path) | Out-Null
                        }
                    } elseif ($f.Staged) {
                        if (Confirm-Action "Unstage and discard staged edits in '$($f.Path)'?") {
                            if (Test-HasHead) {
                                Invoke-GitRepo @("reset", "HEAD", "--", $f.Path) | Out-Null
                                Invoke-GitRepo @("checkout", "--", $f.Path) | Out-Null
                            } else {
                                Invoke-GitRepo @("rm", "--cached", "-f", "--", $f.Path) | Out-Null
                            }
                        }
                    }
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::C { Invoke-CommitWizard }
            [ConsoleKey]::B { Show-BranchUI }
            [ConsoleKey]::R { Show-RescueUI }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } { return }
        }
    }
}

function Invoke-CommitWizard {
    while ($true) {
        $staged = Invoke-GitRepo @("-c", "core.quotepath=false", "diff", "--cached", "--name-only")
        if ($staged.Count -gt 0) { break }

        Clear-ScreenClean
        Draw-Header "Commit Wizard"
        $unstaged = Get-RepoFiles
        if ($unstaged.Count -eq 0) {
            Write-TUI 3 4 "Working tree is completely clean. Nothing to commit." ([ConsoleColor]::Green)
            Draw-Footer "Press any key to go back..."
            [void][Console]::ReadKey($true)
            return
        }

        Write-TUI 3 4 "No changes are currently staged for commit ($($unstaged.Count) modified/untracked file(s))." ([ConsoleColor]::Yellow)
        Write-TUI 3 6 "[A] Stage ALL changes and continue" ([ConsoleColor]::Cyan)
        Write-TUI 3 7 "[I] Open Interactive Stager" ([ConsoleColor]::Cyan)
        Write-TUI 3 8 "[Esc] Cancel" ([ConsoleColor]::DarkGray)
        Draw-Footer "A: Stage All | I: Stager | Esc: Cancel"
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::A) {
            Invoke-GitRepo @("add", "-A") | Out-Null
        } elseif ($k.Key -eq [ConsoleKey]::I) {
            Show-StageUI
        } else {
            return
        }
    }

    $types = @(
        @{ Key = "feat";     Desc = "A new feature" },
        @{ Key = "fix";      Desc = "A bug fix" },
        @{ Key = "refactor"; Desc = "Code change that neither fixes a bug nor adds a feature" },
        @{ Key = "docs";     Desc = "Documentation only changes" },
        @{ Key = "test";     Desc = "Adding or correcting tests" },
        @{ Key = "chore";    Desc = "Build process, tooling, or maintenance" },
        @{ Key = "perf";     Desc = "Performance improvement" },
        @{ Key = "style";    Desc = "Formatting, whitespace, missing semicolons" },
        @{ Key = "ci";       Desc = "CI/CD configuration changes" },
        @{ Key = "build";    Desc = "Dependencies or build system changes" }
    )

    $sel = 0
    while ($true) {
        Clear-ScreenClean
        Draw-Header "Commit Wizard - Step 1/4: Pick Type"
        $stagedCount = (Invoke-GitRepo @("diff", "--cached", "--name-only")).Count
        Write-TUI 2 2 "Staged files: $stagedCount" ([ConsoleColor]::Green)

        for ($i = 0; $i -lt $types.Count; $i++) {
            $isSel = ($i -eq $sel)
            $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
            $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
            $mark = if ($isSel) { "> " } else { "  " }
            $line = ($mark + $types[$i].Key.PadRight(10) + " - " + $types[$i].Desc).PadRight([Console]::WindowWidth - 2)
            Write-TUI 2 (4 + $i) $line $fg $bg
        }

        Draw-Footer "Up/Down: Choose Type | Enter: Next | Esc: Cancel"
        $k = [Console]::ReadKey($true)
        if ($k.Key -in @([ConsoleKey]::UpArrow, [ConsoleKey]::K)) {
            $sel = ($sel + $types.Count - 1) % $types.Count
        } elseif ($k.Key -in @([ConsoleKey]::DownArrow, [ConsoleKey]::J)) {
            $sel = ($sel + 1) % $types.Count
        } elseif ($k.Key -in @([ConsoleKey]::Escape, [ConsoleKey]::Q)) {
            return
        } elseif ($k.Key -eq [ConsoleKey]::Enter) {
            break
        }
    }

    $chosenType = $types[$sel].Key

    while ($true) {
        $scope = Read-StyledLine "Commit Wizard - Step 2/4: Scope" "Optional scope (letters/digits/.-_/ only, Enter to skip):" "$chosenType(" "" 15 25 $true
        if ($null -eq $scope) { return }
        if ($scope -eq "" -or $scope -match '^[a-zA-Z0-9._/-]+$') { break }
    }
    $scopePart = if ($scope -ne "") { "($scope)" } else { "" }

    Clear-ScreenClean
    Draw-Header "Commit Wizard - Step 2b: Breaking Change"
    Write-TUI 2 3 "Is this a BREAKING CHANGE? [y/N]" ([ConsoleColor]::Yellow)
    $bk = [Console]::ReadKey($true)
    $isBreaking = ($bk.Key -eq [ConsoleKey]::Y)
    $bang = if ($isBreaking) { "!" } else { "" }

    $prefix = "${chosenType}${scopePart}${bang}: "
    while ($true) {
        $subject = Read-StyledLine "Commit Wizard - Step 3/4: Subject" "Short imperative description (min 3 chars, e.g. 'add login validation'):" $prefix "" 50 72 $false
        if ($null -eq $subject) { return }
        if ($subject.Length -ge 3) { break }
    }

    $body = Read-StyledLine "Commit Wizard - Step 4/4: Optional Body" "Optional detailed explanation (press Enter to skip):" "" "" 120 200 $true
    if ($null -eq $body) { return }

    $fullHeader = "$prefix$subject"
    Clear-ScreenClean
    Draw-Header "Commit Wizard - Review & Commit"
    [Console]::CursorVisible = $true
    Write-Host ""
    Write-Host "Commit Preview:" -ForegroundColor DarkCyan
    Write-Host "  $fullHeader" -ForegroundColor Green
    if ($body -ne "") {
        Write-Host ""
        Write-Host "  $body" -ForegroundColor Gray
    }
    Write-Host ""

    $checkCode = Invoke-PreCommitCheck -Interactive
    $useNoVerify = $false
    if ($checkCode -ne 0) {
        if (-not (Confirm-Action "Pre-commit safety check failed. Force commit with --no-verify?")) {
            Show-PausePrompt "Commit cancelled."
            [Console]::CursorVisible = $false
            return
        }
        $useNoVerify = $true
    }

    if (Confirm-Action "Proceed with commit?") {
        $argsList = @("commit", "-m", $fullHeader)
        if ($body -ne "") { $argsList += @("-m", $body) }
        if ($isBreaking) { $argsList += @("-m", "BREAKING CHANGE: $subject") }
        if ($useNoVerify) { $argsList += "--no-verify" }

        $code = Invoke-GitRepoPassthrough $argsList
        if ($code -eq 0) {
            Write-Host "Committed successfully!" -ForegroundColor Green
        } else {
            Write-Host "Git commit returned an error." -ForegroundColor Red
        }
        Show-PausePrompt
    }
    [Console]::CursorVisible = $false
}

function Show-BranchUI {
    $filter = ""
    $filterMode = $false
    $sel = 0
    $scroll = 0

    while ($true) {
        $branches = @()
        if (-not (Test-HasHead)) {
            $branches += [PSCustomObject]@{
                Current = $true
                Name    = (Get-CurrentBranch)
                Age     = "unborn"
                Subject = "(initial branch - no commits yet)"
            }
        } else {
            $rawBranches = Invoke-GitRepo @("for-each-ref", "--sort=-committerdate", "--format=%(HEAD)|%(refname:short)|%(committerdate:relative)|%(subject)", "refs/heads/")
            foreach ($rb in $rawBranches) {
                $parts = $rb -split '\|', 4
                if ($parts.Count -lt 4) { continue }
                $bName = $parts[1]
                if ($filter -eq "" -or $bName.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $branches += [PSCustomObject]@{
                        Current = ($parts[0] -eq '*')
                        Name    = $bName
                        Age     = $parts[2]
                        Subject = $parts[3]
                    }
                }
            }
        }

        $h = [Console]::WindowHeight
        $maxRows = [Math]::Max(3, $h - 6)
        if ($sel -ge $branches.Count) { $sel = [Math]::Max(0, $branches.Count - 1) }
        if ($sel -lt $scroll) { $scroll = $sel }
        if ($sel -ge ($scroll + $maxRows)) { $scroll = $sel - $maxRows + 1 }

        Clear-ScreenClean
        Draw-Header "Branch Switcher & Cleaner"

        if ($filterMode) {
            Write-TUI 2 2 ("Search Filter (typing): " + $filter + "_") ([ConsoleColor]::Yellow)
        } elseif ($filter -ne "") {
            Write-TUI 2 2 ("Filtered by: '$filter'  (/ to edit, Esc to clear)") ([ConsoleColor]::Cyan)
        } else {
            Write-TUI 2 2 ("Press / to filter branches   ($($branches.Count) branch(es))") ([ConsoleColor]::DarkGray)
        }

        if ($branches.Count -eq 0) {
            Write-TUI 2 4 "No branches match '$filter'." ([ConsoleColor]::DarkGray)
        } else {
            $end = [Math]::Min($branches.Count, $scroll + $maxRows)
            for ($i = $scroll; $i -lt $end; $i++) {
                $b = $branches[$i]
                $row = 4 + ($i - $scroll)
                $isSel = ($i -eq $sel)
                $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
                $fg = if ($b.Current) { [ConsoleColor]::Green } elseif ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
                $star = if ($b.Current) { "* " } else { "  " }
                $line = ("$star$($b.Name.PadRight(26)) $($b.Age.PadRight(14)) $($b.Subject)").PadRight([Console]::WindowWidth - 2)
                Write-TUI 1 $row $line $fg $bg
            }
        }

        if ($filterMode) {
            Draw-Footer "Type to filter | Backspace: Delete | Enter: Lock Filter | Esc: Clear & Exit Search"
        } else {
            Draw-Footer "Enter: Checkout | /: Search | N: New | R: Rename | C: Clean Merged | D: Delete | Esc: Back"
        }

        $k = [Console]::ReadKey($true)
        if ($filterMode) {
            if ($k.Key -eq [ConsoleKey]::Escape) {
                $filter = ""; $filterMode = $false; $sel = 0; $scroll = 0
            } elseif ($k.Key -eq [ConsoleKey]::Enter) {
                $filterMode = $false
            } elseif ($k.Key -eq [ConsoleKey]::Backspace) {
                if ($filter.Length -gt 0) { $filter = $filter.Substring(0, $filter.Length - 1); $sel = 0; $scroll = 0 }
            } elseif ($k.KeyChar -ge ' ' -and $k.KeyChar -ne "`0" -and -not ($k.Modifiers -band [ConsoleModifiers]::Control)) {
                $filter += $k.KeyChar; $sel = 0; $scroll = 0
            }
            continue
        }

        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K } {
                if ($branches.Count -gt 0) { $sel = ($sel + $branches.Count - 1) % $branches.Count }
            }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } {
                if ($branches.Count -gt 0) { $sel = ($sel + 1) % $branches.Count }
            }
            [ConsoleKey]::Oem2 {
                $filterMode = $true
            }
            [ConsoleKey]::Enter {
                if ($branches.Count -gt 0 -and -not $branches[$sel].Current -and (Test-HasHead)) {
                    $target = $branches[$sel].Name
                    Clear-ScreenClean
                    [Console]::CursorVisible = $true
                    $dirty = (Get-RepoFiles).Count -gt 0
                    if ($dirty) {
                        Write-Host "Working tree has uncommitted changes." -ForegroundColor Yellow
                        if (Confirm-Action "Auto-stash changes, switch to '$target', and pop stash?") {
                            $stCode = Invoke-GitRepoPassthrough @("stash", "push", "-u", "-m", "git-good auto-stash")
                            if ($stCode -eq 0) {
                                $coCode = Invoke-GitRepoPassthrough @("checkout", $target)
                                if ($coCode -eq 0) {
                                    $popCode = Invoke-GitRepoPassthrough @("stash", "pop")
                                    if ($popCode -ne 0) {
                                        Write-Host "Auto-stash pop had conflicts. Resolve them in the Stager." -ForegroundColor Yellow
                                    }
                                }
                            }
                        }
                    } else {
                        [void](Invoke-GitRepoPassthrough @("checkout", $target))
                    }
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::N {
                if (-not (Test-HasHead)) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    Write-Host "Make an initial commit before branching." -ForegroundColor Yellow
                    Show-PausePrompt; [Console]::CursorVisible = $false
                    continue
                }
                $newName = Read-StyledLine "Create New Branch" "New branch name (e.g. feat/dark-mode, fix/auth):" "" "" 30 60 $false
                if ($null -ne $newName) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    [void](Invoke-GitRepoPassthrough @("checkout", "-b", $newName))
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::R {
                if ($branches.Count -gt 0 -and (Test-HasHead)) {
                    $oldName = $branches[$sel].Name
                    $newName = Read-StyledLine "Rename Branch '$oldName'" "Enter new name for '$oldName':" "" $oldName 30 60 $false
                    if ($null -ne $newName -and $newName -ne $oldName) {
                        Clear-ScreenClean; [Console]::CursorVisible = $true
                        [void](Invoke-GitRepoPassthrough @("branch", "-m", $oldName, $newName))
                        Show-PausePrompt
                        [Console]::CursorVisible = $false
                    }
                }
            }
            [ConsoleKey]::C {
                if (-not (Test-HasHead)) { continue }
                Clear-ScreenClean; [Console]::CursorVisible = $true
                $cur = Get-CurrentBranch
                $cfg = Get-GitGoodConfig
                $protected = @($cfg.ProtectedBranches) + @("develop", $cur)
                $merged = @(Invoke-GitRepo @("branch", "--merged") | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith("*") -and $_ -notin $protected })
                if ($merged.Count -eq 0) {
                    Write-Host "No stale merged branches to clean up!" -ForegroundColor Green
                } else {
                    Write-Host "Merged branches eligible for safe deletion:" -ForegroundColor Cyan
                    foreach ($m in $merged) { Write-Host "  - $m" -ForegroundColor Yellow }
                    if (Confirm-Action "Delete these $($merged.Count) merged branch(es)?") {
                        foreach ($m in $merged) { [void](Invoke-GitRepoPassthrough @("branch", "-d", $m)) }
                    }
                }
                Show-PausePrompt
                [Console]::CursorVisible = $false
            }
            [ConsoleKey]::D {
                if ($branches.Count -gt 0 -and -not $branches[$sel].Current -and (Test-HasHead)) {
                    $target = $branches[$sel].Name
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    if (Confirm-Action "Delete branch '$target'?") {
                        $dc = Invoke-GitRepoPassthrough @("branch", "-d", $target)
                        if ($dc -ne 0) {
                            if (Confirm-Action "Branch '$target' is unmerged. Force delete (-D)?") {
                                [void](Invoke-GitRepoPassthrough @("branch", "-D", $target))
                            }
                        }
                    }
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } {
                if ($filter -ne "" -and $k.Key -eq [ConsoleKey]::Escape) {
                    $filter = ""; $sel = 0; $scroll = 0
                } else {
                    return
                }
            }
        }
    }
}

function Show-StashUI {
    $sel = 0
    $scroll = 0
    while ($true) {
        $stashes = Invoke-GitRepo @("stash", "list")
        $h = [Console]::WindowHeight
        $maxRows = [Math]::Max(3, $h - 6)
        if ($sel -ge $stashes.Count) { $sel = [Math]::Max(0, $stashes.Count - 1) }
        if ($sel -lt $scroll) { $scroll = $sel }
        if ($sel -ge ($scroll + $maxRows)) { $scroll = $sel - $maxRows + 1 }

        Clear-ScreenClean
        Draw-Header "Stash Manager"

        if ($stashes.Count -eq 0) {
            Write-TUI 3 4 "No stashes saved." ([ConsoleColor]::DarkGray)
            Write-TUI 3 6 "Press [N] to create a new stash from current changes." ([ConsoleColor]::Gray)
        } else {
            $end = [Math]::Min($stashes.Count, $scroll + $maxRows)
            for ($i = $scroll; $i -lt $end; $i++) {
                $row = 3 + ($i - $scroll)
                $isSel = ($i -eq $sel)
                $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
                $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
                $mark = if ($isSel) { "> " } else { "  " }
                Write-TUI 1 $row ($mark + $stashes[$i]).PadRight([Console]::WindowWidth - 2) $fg $bg
            }
        }

        Draw-Footer "V/Enter: Preview | P: Pop | A: Apply | N: New Stash | D: Drop | Esc: Back"
        $k = [Console]::ReadKey($true)

        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K } {
                if ($stashes.Count -gt 0) { $sel = ($sel + $stashes.Count - 1) % $stashes.Count }
            }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } {
                if ($stashes.Count -gt 0) { $sel = ($sel + 1) % $stashes.Count }
            }
            { $_ -in [ConsoleKey]::Enter, [ConsoleKey]::V } {
                if ($stashes.Count -gt 0) {
                    $ref = "stash@{" + $sel + "}"
                    $lines = Invoke-GitRepo @("-c", "core.quotepath=false", "stash", "show", "-p", "--include-untracked", $ref)
                    Show-Pager "Preview $ref" $lines -DiffColoring
                }
            }
            [ConsoleKey]::P {
                if ($stashes.Count -gt 0) {
                    $ref = "stash@{" + $sel + "}"
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    [void](Invoke-GitRepoPassthrough @("stash", "pop", $ref))
                    Show-PausePrompt; [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::A {
                if ($stashes.Count -gt 0) {
                    $ref = "stash@{" + $sel + "}"
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    [void](Invoke-GitRepoPassthrough @("stash", "apply", $ref))
                    Show-PausePrompt; [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::N {
                if ((Get-RepoFiles).Count -eq 0) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    Write-Host "Nothing to stash (working tree is clean)." -ForegroundColor Yellow
                    Show-PausePrompt; [Console]::CursorVisible = $false
                    continue
                }
                $msg = Read-StyledLine "Create Stash" "Optional stash message (press Enter for default):" "" "" 40 80 $true
                if ($null -ne $msg) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    if ($msg -eq "") { [void](Invoke-GitRepoPassthrough @("stash", "push", "-u")) }
                    else { [void](Invoke-GitRepoPassthrough @("stash", "push", "-u", "-m", $msg)) }
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::D {
                if ($stashes.Count -gt 0) {
                    $ref = "stash@{" + $sel + "}"
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    if (Confirm-Action "Drop $ref permanently?") {
                        [void](Invoke-GitRepoPassthrough @("stash", "drop", $ref))
                    }
                    Show-PausePrompt; [Console]::CursorVisible = $false
                }
            }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } { return }
        }
    }
}

function Show-RescueUI {
    $actions = @(
        @{ Title = "Undo last commit (KEEP changes staged)";   Desc = "Safely steps back 1 commit while keeping edits staged" },
        @{ Title = "Undo last commit (KEEP changes unstaged)"; Desc = "Safely steps back 1 commit and unstages edits" },
        @{ Title = "Amend last commit with staged files";      Desc = "Fold newly staged fixes into the latest commit" },
        @{ Title = "Move last commit off branch to new branch";Desc = "Safely stashes work, moves HEAD commit to new branch, restores work" },
        @{ Title = "Unstage all files";                        Desc = "git reset (Keep all edits in working tree)" },
        @{ Title = "Browse Reflog (Time-Travel Recovery)";     Desc = "Recover lost commits or branches from git reflog" }
    )
    $sel = 0

    while ($true) {
        Clear-ScreenClean
        Draw-Header "Oops! Undo & Rescue"

        if (Test-HasHead) {
            $last = (Invoke-GitRepo @("log", "-1", "--oneline") | Select-Object -First 1)
            Write-TUI 2 2 "Latest commit: $last" ([ConsoleColor]::Green)
        } else {
            Write-TUI 2 2 "Latest commit: (none yet)" ([ConsoleColor]::DarkGray)
        }

        for ($i = 0; $i -lt $actions.Count; $i++) {
            $isSel = ($i -eq $sel)
            $bg = if ($isSel) { [ConsoleColor]::DarkRed } else { [ConsoleColor]::Black }
            $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
            $mark = if ($isSel) { "> " } else { "  " }
            Write-TUI 2 (4 + $i * 2) ($mark + $actions[$i].Title).PadRight([Console]::WindowWidth - 4) $fg $bg
            Write-TUI 4 (5 + $i * 2) ($actions[$i].Desc).PadRight([Console]::WindowWidth - 6) ([ConsoleColor]::DarkGray)
        }

        Draw-Footer "Up/Down: Choose | Enter: Execute | Esc: Back"
        $k = [Console]::ReadKey($true)

        if ($k.Key -in @([ConsoleKey]::UpArrow, [ConsoleKey]::K)) {
            $sel = ($sel + $actions.Count - 1) % $actions.Count
        } elseif ($k.Key -in @([ConsoleKey]::DownArrow, [ConsoleKey]::J)) {
            $sel = ($sel + 1) % $actions.Count
        } elseif ($k.Key -in @([ConsoleKey]::Escape, [ConsoleKey]::Q)) {
            return
        } elseif ($k.Key -eq [ConsoleKey]::Enter) {
            Clear-ScreenClean
            [Console]::CursorVisible = $true
            switch ($sel) {
                0 {
                    if (-not (Test-HasHead)) { Write-Host "No commits to undo." -ForegroundColor Yellow }
                    elseif (-not (Test-HasParentCommit)) {
                        if (Confirm-Action "This is the initial root commit. Undo it (keep files staged)?") {
                            Invoke-GitRepo @("update-ref", "-d", "HEAD") | Out-Null
                            Write-Host "Removed initial commit; files remain staged." -ForegroundColor Green
                        }
                    } elseif (Confirm-Action "Soft reset HEAD~1 (keep changes staged)?") {
                        [void](Invoke-GitRepoPassthrough @("reset", "--soft", "HEAD~1"))
                    }
                }
                1 {
                    if (-not (Test-HasHead)) { Write-Host "No commits to undo." -ForegroundColor Yellow }
                    elseif (-not (Test-HasParentCommit)) {
                        if (Confirm-Action "This is the initial root commit. Undo it (keep files unstaged)?") {
                            Invoke-GitRepo @("update-ref", "-d", "HEAD") | Out-Null
                            Invoke-GitRepo @("rm", "-r", "--cached", "-q", ".") | Out-Null
                            Write-Host "Removed initial commit; files remain unstaged in working tree." -ForegroundColor Green
                        }
                    } elseif (Confirm-Action "Mixed reset HEAD~1 (keep changes unstaged)?") {
                        [void](Invoke-GitRepoPassthrough @("reset", "--mixed", "HEAD~1"))
                    }
                }
                2 {
                    if (-not (Test-HasHead)) { Write-Host "No commits to amend." -ForegroundColor Yellow }
                    elseif (Confirm-Action "Amend last commit with currently staged changes?") {
                        [void](Invoke-GitRepoPassthrough @("commit", "--amend", "--no-edit"))
                    }
                }
                3 {
                    if (-not (Test-HasHead)) {
                        Write-Host "No commits yet." -ForegroundColor Yellow
                    } elseif (-not (Test-HasParentCommit)) {
                        Write-Host "Cannot move the initial root commit—there is no parent commit to reset back to." -ForegroundColor Yellow
                    } else {
                        [Console]::CursorVisible = $false
                        $newBr = Read-StyledLine "Move Commit to New Branch" "New branch name (e.g. feat/moved-work):" "" "" 30 60 $false
                        if ($null -ne $newBr) {
                            Clear-ScreenClean; [Console]::CursorVisible = $true
                            Invoke-GitRepo @("check-ref-format", "--branch", $newBr) | Out-Null
                            if ($LASTEXITCODE -ne 0) {
                                Write-Host "Invalid branch name: '$newBr'" -ForegroundColor Red
                            } else {
                                $dirty = (Get-RepoFiles).Count -gt 0
                                $stashed = $false
                                if ($dirty) {
                                    Write-Host "Stashing uncommitted changes safely..." -ForegroundColor Cyan
                                    if ((Invoke-GitRepoPassthrough @("stash", "push", "-u", "-m", "git-good rescue-stash")) -eq 0) {
                                        $stashed = $true
                                    } else {
                                        Write-Host "Failed to stash dirty changes. Aborting for safety." -ForegroundColor Red
                                        Show-PausePrompt; [Console]::CursorVisible = $false; continue
                                    }
                                }

                                $bCode = Invoke-GitRepoPassthrough @("branch", $newBr)
                                if ($bCode -eq 0) {
                                    $rCode = Invoke-GitRepoPassthrough @("reset", "--hard", "HEAD~1")
                                    if ($rCode -eq 0) {
                                        [void](Invoke-GitRepoPassthrough @("checkout", $newBr))
                                        Write-Host "Moved last commit onto '$newBr' cleanly!" -ForegroundColor Green
                                    }
                                }
                                if ($stashed) {
                                    [void](Invoke-GitRepoPassthrough @("stash", "pop"))
                                }
                            }
                        }
                    }
                }
                4 {
                    if (Test-HasHead) { Invoke-GitRepo @("reset") | Out-Null }
                    else { Invoke-GitRepo @("rm", "-r", "--cached", "-q", ".") | Out-Null }
                    Write-Host "Unstaged all files." -ForegroundColor Green
                }
                5 {
                    $entries = Invoke-GitRepo @("reflog", "-n", "20", "--oneline")
                    if ($entries.Count -eq 0) {
                        Write-Host "Reflog is empty." -ForegroundColor Yellow
                    } else {
                        for ($idx = 0; $idx -lt $entries.Count; $idx++) {
                            Write-Host ("[{0,2}] {1}" -f $idx, $entries[$idx]) -ForegroundColor Cyan
                        }
                        Write-Host ""
                        $pick = Read-Host "Enter number to rescue into a new branch (or Enter to cancel)"
                        if ($pick -match '^\d+$' -and [int]$pick -lt $entries.Count) {
                            $sha = ($entries[[int]$pick] -split '\s+')[0]
                            $rName = Read-Host "New recovery branch name (e.g. rescue/$sha)"
                            if (-not [string]::IsNullOrWhiteSpace($rName)) {
                                Invoke-GitRepo @("check-ref-format", "--branch", $rName) | Out-Null
                                if ($LASTEXITCODE -eq 0) {
                                    [void](Invoke-GitRepoPassthrough @("checkout", "-b", $rName, $sha))
                                } else {
                                    Write-Host "Invalid branch name." -ForegroundColor Red
                                }
                            }
                        }
                    }
                }
            }
            Show-PausePrompt
            [Console]::CursorVisible = $false
        }
    }
}

function Show-ConfigEditorUI {
    $cfg = Get-GitGoodConfig
    $debugModes = @("Warn", "Block", "Off")
    $sizes = @(1, 2, 5, 10, 25, 50)
    $sel = 0

    while ($true) {
        Clear-ScreenClean
        Draw-Header "Hook Rules Configuration"

        $rows = @(
            @{ Label = "Strict Conventional Commits"; Val = $(if ($cfg.StrictConventionalCommits) { "< ON >" } else { "< OFF >" }) },
            @{ Label = "Max Staged File Size";      Val = "< $($cfg.MaxFileSizeMB) MB >" },
            @{ Label = "Debug Leftover Check";      Val = "< $($cfg.DebugCheckMode) >" },
            @{ Label = "Subject Warning Length";    Val = "< $($cfg.WarnSubjectLength) chars >" },
            @{ Label = "Save to Repo (.git-good.json)"; Val = "" },
            @{ Label = "Save Globally (~/.git-good.json)"; Val = "" },
            @{ Label = "Back without saving";       Val = "" }
        )

        for ($i = 0; $i -lt $rows.Count; $i++) {
            $isSel = ($i -eq $sel)
            $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
            $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
            $mark = if ($isSel) { "> " } else { "  " }
            $line = ($mark + $rows[$i].Label.PadRight(36) + $rows[$i].Val.PadLeft(18)).PadRight([Console]::WindowWidth - 2)
            Write-TUI 1 (3 + $i * 2) $line $fg $bg
        }

        Draw-Footer "Up/Down: Select | Left/Right/Enter: Change or Save | Esc: Back"
        $k = [Console]::ReadKey($true)
        $step = if ($k.Key -in @([ConsoleKey]::LeftArrow, [ConsoleKey]::A)) { -1 } elseif ($k.Key -in @([ConsoleKey]::RightArrow, [ConsoleKey]::D)) { 1 } else { 0 }

        if ($k.Key -in @([ConsoleKey]::UpArrow, [ConsoleKey]::K)) {
            $sel = ($sel + $rows.Count - 1) % $rows.Count
        } elseif ($k.Key -in @([ConsoleKey]::DownArrow, [ConsoleKey]::J)) {
            $sel = ($sel + 1) % $rows.Count
        } elseif ($k.Key -in @([ConsoleKey]::Escape, [ConsoleKey]::Q)) {
            return
        } elseif ($step -ne 0 -or $k.Key -eq [ConsoleKey]::Enter) {
            $s = if ($step -eq 0) { 1 } else { $step }
            switch ($sel) {
                0 { $cfg.StrictConventionalCommits = -not $cfg.StrictConventionalCommits }
                1 {
                    $idx = [Array]::IndexOf($sizes, [int]$cfg.MaxFileSizeMB)
                    if ($idx -lt 0) { $idx = 2 }
                    $idx = ($idx + $sizes.Count + $s) % $sizes.Count
                    $cfg.MaxFileSizeMB = $sizes[$idx]
                }
                2 {
                    $idx = [Array]::IndexOf($debugModes, $cfg.DebugCheckMode)
                    if ($idx -lt 0) { $idx = 0 }
                    $idx = ($idx + $debugModes.Count + $s) % $debugModes.Count
                    $cfg.DebugCheckMode = $debugModes[$idx]
                }
                3 {
                    $cfg.WarnSubjectLength = [Math]::Max(50, [Math]::Min(120, $cfg.WarnSubjectLength + ($s * 5)))
                }
                4 {
                    if ($k.Key -eq [ConsoleKey]::Enter) {
                        $saved = Save-GitGoodConfig $cfg
                        Clear-ScreenClean; [Console]::CursorVisible = $true
                        Write-Host "Saved rules to: $saved" -ForegroundColor Green
                        Show-PausePrompt; [Console]::CursorVisible = $false
                        return
                    }
                }
                5 {
                    if ($k.Key -eq [ConsoleKey]::Enter) {
                        $saved = Save-GitGoodConfig $cfg -Global
                        Clear-ScreenClean; [Console]::CursorVisible = $true
                        Write-Host "Saved global rules to: $saved" -ForegroundColor Green
                        Show-PausePrompt; [Console]::CursorVisible = $false
                        return
                    }
                }
                6 {
                    if ($k.Key -eq [ConsoleKey]::Enter) { return }
                }
            }
        }
    }
}

function Show-HookManagerUI {
    while ($true) {
        $st = Get-HookStatus
        $cfg = Get-GitGoodConfig
        Clear-ScreenClean
        Draw-Header "Hooks, Rules & Shortcut"

        Write-TUI 2 2 "HOOK STATUS IN THIS REPOSITORY:" ([ConsoleColor]::Cyan)
        $pcCol = if ($st.PreCommit -like "Installed*") { [ConsoleColor]::Green } else { [ConsoleColor]::Yellow }
        $cmCol = if ($st.CommitMsg -like "Installed*") { [ConsoleColor]::Green } else { [ConsoleColor]::Yellow }
        Write-TUI 4 4 ("pre-commit (secrets, conflicts, big files) : " + $st.PreCommit) $pcCol
        Write-TUI 4 5 ("commit-msg (Conventional Commits guard)    : " + $st.CommitMsg) $cmCol
        Write-TUI 4 6 ("Active rules: StrictCC=$($cfg.StrictConventionalCommits) | Max=$($cfg.MaxFileSizeMB)MB | Debug=$($cfg.DebugCheckMode)") ([ConsoleColor]::DarkGray)

        Write-TUI 2 9  "[1] Install / Update git-good hooks in this repo" ([ConsoleColor]::White)
        Write-TUI 2 10 "[2] Uninstall git-good hooks from this repo" ([ConsoleColor]::White)
        Write-TUI 2 11 "[3] Run pre-commit safety scan right now" ([ConsoleColor]::White)
        Write-TUI 2 12 "[4] Configure hook rules (.git-good.json)" ([ConsoleColor]::White)
        Write-TUI 2 13 "[5] Add 'gg' shortcut to PowerShell `$PROFILE" ([ConsoleColor]::White)

        Draw-Footer "1-5: Choose Action | Esc: Back"
        $k = [Console]::ReadKey($true)
        switch ($k.Key) {
            [ConsoleKey]::D1 { Clear-ScreenClean; [Console]::CursorVisible = $true; Install-GitGoodHooks; Show-PausePrompt; [Console]::CursorVisible = $false }
            [ConsoleKey]::D2 { Clear-ScreenClean; [Console]::CursorVisible = $true; Uninstall-GitGoodHooks; Show-PausePrompt; [Console]::CursorVisible = $false }
            [ConsoleKey]::D3 { Clear-ScreenClean; [Console]::CursorVisible = $true; [void](Invoke-PreCommitCheck -Interactive); Show-PausePrompt; [Console]::CursorVisible = $false }
            [ConsoleKey]::D4 { Show-ConfigEditorUI }
            [ConsoleKey]::D5 { Clear-ScreenClean; [Console]::CursorVisible = $true; Install-ProfileShortcut; Show-PausePrompt; [Console]::CursorVisible = $false }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } { return }
        }
    }
}

function Show-RemoteSyncUI {
    while ($true) {
        $remotes = Invoke-GitRepo @("remote", "-v")
        $up = Get-UpstreamStatus
        $branch = Get-CurrentBranch
        Clear-ScreenClean
        Draw-Header "Remote Sync & Remotes"

        Write-TUI 2 2 "Current Branch : $branch$($up.Label)" ([ConsoleColor]::Green)
        if ($up.HasUpstream) {
            Write-TUI 2 3 "Tracking       : $($up.Upstream)" ([ConsoleColor]::Cyan)
        } else {
            Write-TUI 2 3 "Tracking       : No remote tracking branch configured yet" ([ConsoleColor]::Yellow)
        }

        Write-TUI 2 5 "CONFIGURED REMOTES:" ([ConsoleColor]::DarkCyan)
        if ($remotes.Count -eq 0) {
            Write-TUI 4 6 "(none configured)" ([ConsoleColor]::DarkGray)
        } else {
            $shown = 0
            foreach ($rem in ($remotes | Select-Object -First 4)) {
                Write-TUI 4 (6 + $shown) $rem ([ConsoleColor]::Gray)
                $shown++
            }
        }

        Write-TUI 2 11 "[F] Fetch & Prune all remotes (git fetch --all --prune)" ([ConsoleColor]::White)
        Write-TUI 2 12 "[R] Pull with Rebase (git pull --rebase)" ([ConsoleColor]::White)
        Write-TUI 2 13 "[M] Pull with Merge (git pull)" ([ConsoleColor]::White)
        Write-TUI 2 14 "[P] Push to remote (auto sets upstream if missing)" ([ConsoleColor]::White)

        Draw-Footer "F/R/M/P: Run Remote Action | Esc: Back"
        $k = [Console]::ReadKey($true)
        switch ($k.Key) {
            [ConsoleKey]::F {
                Clear-ScreenClean; [Console]::CursorVisible = $true
                [void](Invoke-GitRepoPassthrough @("fetch", "--all", "--prune"))
                Show-PausePrompt; [Console]::CursorVisible = $false
            }
            [ConsoleKey]::R {
                Clear-ScreenClean; [Console]::CursorVisible = $true
                [void](Invoke-GitRepoPassthrough @("pull", "--rebase"))
                Show-PausePrompt; [Console]::CursorVisible = $false
            }
            [ConsoleKey]::M {
                Clear-ScreenClean; [Console]::CursorVisible = $true
                [void](Invoke-GitRepoPassthrough @("pull"))
                Show-PausePrompt; [Console]::CursorVisible = $false
            }
            [ConsoleKey]::P {
                Clear-ScreenClean; [Console]::CursorVisible = $true
                $cfg = Get-GitGoodConfig
                $proceed = $true
                if ($branch -in $cfg.ProtectedBranches) {
                    $proceed = Confirm-Action "You are pushing directly to protected branch '$branch'. Continue?"
                }
                if ($proceed) {
                    if ($up.HasUpstream) {
                        [void](Invoke-GitRepoPassthrough @("push"))
                    } else {
                        $remName = (Invoke-GitRepo @("remote") | Select-Object -First 1)
                        if ([string]::IsNullOrWhiteSpace($remName)) {
                            Write-Host "No remote configured to push to." -ForegroundColor Red
                        } else {
                            [void](Invoke-GitRepoPassthrough @("push", "-u", $remName, $branch))
                        }
                    }
                }
                Show-PausePrompt; [Console]::CursorVisible = $false
            }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } { return }
        }
    }
}

function Show-CommitBrowserUI {
    if (-not (Test-HasHead)) {
        Clear-ScreenClean; [Console]::CursorVisible = $true
        Write-Host "No commits in this repository yet." -ForegroundColor Yellow
        Show-PausePrompt; [Console]::CursorVisible = $false
        return
    }

    $rawLogs = Invoke-GitRepo @("-c", "core.quotepath=false", "log", "-n", "40", "--format=%h|%ar|%an|%s|%D")
    $commits = @()
    foreach ($rl in $rawLogs) {
        $p = $rl -split '\|', 5
        if ($p.Count -lt 4) { continue }
        $commits += [PSCustomObject]@{
            Hash    = $p[0]
            Age     = $p[1]
            Author  = $p[2]
            Subject = $p[3]
            Refs    = if ($p.Count -ge 5) { $p[4] } else { "" }
        }
    }

    $sel = 0
    $scroll = 0
    while ($true) {
        $h = [Console]::WindowHeight
        $maxRows = [Math]::Max(3, $h - 5)
        if ($sel -ge $commits.Count) { $sel = [Math]::Max(0, $commits.Count - 1) }
        if ($sel -lt $scroll) { $scroll = $sel }
        if ($sel -ge ($scroll + $maxRows)) { $scroll = $sel - $maxRows + 1 }

        Clear-ScreenClean
        Draw-Header "Commit Browser (Last $($commits.Count))"
        Write-TUI 2 2 "HASH     AGE             AUTHOR          SUBJECT" ([ConsoleColor]::DarkCyan)

        $end = [Math]::Min($commits.Count, $scroll + $maxRows)
        for ($i = $scroll; $i -lt $end; $i++) {
            $c = $commits[$i]
            $row = 3 + ($i - $scroll)
            $isSel = ($i -eq $sel)
            $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
            $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
            $mark = if ($isSel) { ">" } else { " " }
            $auth = if ($c.Author.Length -gt 14) { $c.Author.Substring(0, 13) + "." } else { $c.Author }
            $refTag = if ($c.Refs) { " [$($c.Refs)]" } else { "" }
            $line = ("$mark $($c.Hash.PadRight(8)) $($c.Age.PadRight(15)) $($auth.PadRight(15)) $($c.Subject)$refTag").PadRight([Console]::WindowWidth - 2)
            Write-TUI 1 $row $line $fg $bg
        }

        Draw-Footer "Up/Down: Select | Enter: Inspect Diff (git show) | G: ASCII Graph | Esc: Back"
        $k = [Console]::ReadKey($true)
        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K }   { if ($commits.Count -gt 0) { $sel = ($sel + $commits.Count - 1) % $commits.Count } }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } { if ($commits.Count -gt 0) { $sel = ($sel + 1) % $commits.Count } }
            [ConsoleKey]::Enter {
                if ($commits.Count -gt 0) {
                    $sha = $commits[$sel].Hash
                    $showLines = Invoke-GitRepo @("-c", "core.quotepath=false", "show", "--stat=70", "--patch", $sha)
                    Show-Pager "Commit $sha" $showLines -DiffColoring
                }
            }
            [ConsoleKey]::G {
                $graphLines = Invoke-GitRepo @("-c", "core.quotepath=false", "log", "--graph", "--oneline", "--decorate", "-n", "40")
                Show-Pager "Branch Graph" $graphLines
            }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } { return }
        }
    }
}

function Show-MainMenu {
    $items = @(
        @{ Key = "1"; Label = "Interactive Stager & Diff";   Desc = "Stage/unstage files, patch hunks, inspect diffs, discard" },
        @{ Key = "2"; Label = "Guided Commit Wizard";        Desc = "Conventional Commit builder with live character meter" },
        @{ Key = "3"; Label = "Branch Switcher & Cleaner";   Desc = "Search branches, auto-stash switch, rename, clean merged" },
        @{ Key = "4"; Label = "Stash Manager";               Desc = "Preview, apply, pop, create, and drop stashes" },
        @{ Key = "5"; Label = "Oops! Undo & Rescue";         Desc = "Undo commits, move commits off main, browse reflog" },
        @{ Key = "6"; Label = "Remote Sync & Push/Pull";     Desc = "Fetch/prune, pull rebase/merge, smart upstream push" },
        @{ Key = "7"; Label = "Commit Browser & Graph";      Desc = "Browse history & inspect full commit diffs interactively" },
        @{ Key = "8"; Label = "Git Hooks, Rules & 'gg'";     Desc = "Manage pre-commit/commit-msg hooks, config & profile alias" },
        @{ Key = "Q"; Label = "Quit";                        Desc = "Exit git-good" }
    )
    $sel = 0

    while ($true) {
        $files = Get-RepoFiles
        $stagedN = @($files | Where-Object { $_.Staged }).Count
        $unstagedN = @($files | Where-Object { $_.Unstaged -or $_.Untracked }).Count
        $conflictN = @($files | Where-Object { $_.Conflict }).Count
        $stashN = (Invoke-GitRepo @("stash", "list")).Count
        $hk = Get-HookStatus
        $hkLabel = if ($hk.PreCommit -like "Installed*" -and $hk.CommitMsg -like "Installed*") { "ACTIVE" } else { "OFF" }

        Clear-ScreenClean
        Draw-Header "Workflow Copilot"

        Write-TUI 2 2 "Summary:" ([ConsoleColor]::DarkCyan)
        Write-TUI 11 2 "Staged: $stagedN" ([ConsoleColor]::Green)
        Write-TUI 23 2 "Changed/New: $unstagedN" ([ConsoleColor]::Yellow)
        if ($conflictN -gt 0) {
            Write-TUI 40 2 "Conflicts: $conflictN" ([ConsoleColor]::Red)
        } else {
            Write-TUI 40 2 "Stashes: $stashN" ([ConsoleColor]::Magenta)
        }
        Write-TUI 54 2 ("Hooks: $hkLabel") $(if ($hkLabel -eq "ACTIVE") { [ConsoleColor]::Green } else { [ConsoleColor]::DarkGray })

        $compact = ([Console]::WindowHeight -lt 24)
        for ($i = 0; $i -lt $items.Count; $i++) {
            $it = $items[$i]
            $isSel = ($i -eq $sel)
            $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
            $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
            $mark = if ($isSel) { "> " } else { "  " }
            $rowStr = ($mark + "[$($it.Key)] " + $it.Label).PadRight([Console]::WindowWidth - 2)

            if ($compact) {
                Write-TUI 1 (4 + $i) $rowStr $fg $bg
            } else {
                Write-TUI 1 (4 + $i * 2) $rowStr $fg $bg
                Write-TUI 7 (5 + $i * 2) $it.Desc ([ConsoleColor]::DarkGray)
            }
        }

        Draw-Footer "Up/Down or 1-8: Select | Enter: Open | Q/Esc: Quit"
        $k = [Console]::ReadKey($true)

        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K }   { $sel = ($sel + $items.Count - 1) % $items.Count }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } { $sel = ($sel + 1) % $items.Count }
            [ConsoleKey]::D1 { $sel = 0; Show-StageUI }
            [ConsoleKey]::D2 { $sel = 1; Invoke-CommitWizard }
            [ConsoleKey]::D3 { $sel = 2; Show-BranchUI }
            [ConsoleKey]::D4 { $sel = 3; Show-StashUI }
            [ConsoleKey]::D5 { $sel = 4; Show-RescueUI }
            [ConsoleKey]::D6 { $sel = 5; Show-RemoteSyncUI }
            [ConsoleKey]::D7 { $sel = 6; Show-CommitBrowserUI }
            [ConsoleKey]::D8 { $sel = 7; Show-HookManagerUI }
            [ConsoleKey]::Enter {
                switch ($sel) {
                    0 { Show-StageUI }
                    1 { Invoke-CommitWizard }
                    2 { Show-BranchUI }
                    3 { Show-StashUI }
                    4 { Show-RescueUI }
                    5 { Show-RemoteSyncUI }
                    6 { Show-CommitBrowserUI }
                    7 { Show-HookManagerUI }
                    8 { return }
                }
            }
            { $_ -in [ConsoleKey]::Q, [ConsoleKey]::Escape } { return }
        }
    }
}

if (-not (Test-GitAvailable)) {
    Write-Host "Error: 'git' is not installed or not in your PATH." -ForegroundColor Red
    exit 1
}

if ($Command -eq "hook-commit-msg") {
    $resolvedMsg = $Arg1
    if (-not [string]::IsNullOrWhiteSpace($Arg1) -and (Test-Path -LiteralPath $Arg1)) {
        $resolvedMsg = (Resolve-Path -LiteralPath $Arg1).Path
    }
    [void](Resolve-RepoRoot)
    exit (Invoke-CommitMsgCheck $resolvedMsg)
}

if ($Command -eq "hook-pre-commit") {
    if (-not (Resolve-RepoRoot)) { exit 0 }
    exit (Invoke-PreCommitCheck)
}

if (-not (Resolve-RepoRoot)) {
    Write-Host "Not currently inside a Git repository: $(Get-Location)" -ForegroundColor Yellow
    Write-Host "Initialize a new Git repository here? [y/N]: " -ForegroundColor Cyan -NoNewline
    $ans = [Console]::ReadKey($true)
    Write-Host $ans.KeyChar
    if ($ans.Key -eq [ConsoleKey]::Y) {
        git init
        if ($LASTEXITCODE -ne 0 -or -not (Resolve-RepoRoot)) { exit 1 }
    } else {
        exit 0
    }
}

switch ($Command) {
    "check"           { exit (Invoke-PreCommitCheck -Interactive) }
    "install-hooks"   { Install-GitGoodHooks; exit 0 }
    "uninstall-hooks" { Uninstall-GitGoodHooks; exit 0 }
}

if ([Console]::WindowWidth -lt 60 -or [Console]::WindowHeight -lt 16) {
    Write-Host "Please resize your terminal to at least 60x16 (current: $([Console]::WindowWidth)x$([Console]::WindowHeight))." -ForegroundColor Yellow
    exit 1
}

$origFg = [Console]::ForegroundColor
$origBg = [Console]::BackgroundColor
$origCursor = [Console]::CursorVisible
$origEnc = [Console]::OutputEncoding

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::CursorVisible = $false
    switch ($Command) {
        "status" { Show-StageUI }
        "commit" { Invoke-CommitWizard }
        "branch" { Show-BranchUI }
        "stash"  { Show-StashUI }
        "rescue" { Show-RescueUI }
        "sync"   { Show-RemoteSyncUI }
        default  { Show-MainMenu }
    }
}
finally {
    [Console]::OutputEncoding = $origEnc
    [Console]::ForegroundColor = $origFg
    [Console]::BackgroundColor = $origBg
    [Console]::CursorVisible = $origCursor
    [Console]::Clear()
}
