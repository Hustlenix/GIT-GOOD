param(
    [Parameter(Position = 0)]
    [ValidateSet(
        "menu", "status", "commit", "branch", "stash", "rescue",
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
$script:SelfPath = $PSCommandPath

function Test-GitAvailable {
    return ($null -ne (Get-Command git -ErrorAction SilentlyContinue))
}

function Test-InGitRepo {
    $res = git rev-parse --is-inside-work-tree 2>$null
    return ($LASTEXITCODE -eq 0 -and $res -eq "true")
}

function Test-HasHead {
    git rev-parse --verify HEAD 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Get-RepoRoot {
    return (git rev-parse --show-toplevel 2>$null)
}

function Get-HooksDir {
    $p = git rev-parse --git-path hooks 2>$null
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }
    if (-not [System.IO.Path]::IsPathRooted($p)) {
        $p = Join-Path (Get-Location) $p
    }
    return [System.IO.Path]::GetFullPath($p)
}

function Get-CurrentBranch {
    if (-not (Test-HasHead)) {
        $b = git symbolic-ref --short HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $b) { return $b }
        return "(no commits)"
    }
    $branch = git symbolic-ref --short HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $branch) { return $branch }
    $sha = git rev-parse --short HEAD 2>$null
    return "DETACHED@$sha"
}

function Get-AheadBehind {
    if (-not (Test-HasHead)) { return "" }
    $counts = git rev-list --left-right --count 'HEAD...@{upstream}' 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($counts)) { return "" }
    $parts = ($counts.Trim() -split '\s+')
    if ($parts.Count -eq 2) {
        return " [+$($parts[0]) / -$($parts[1])]"
    }
    return ""
}

function Get-RepoFiles {
    $lines = @(git -c core.quotepath=false status --porcelain=v1 2>$null)
    $list = @()
    foreach ($line in $lines) {
        if ([string]::IsNullOrEmpty($line) -or $line.Length -lt 4) { continue }
        $x = $line[0]
        $y = $line[1]
        $path = $line.Substring(3)
        if ($path -match ' -> (.+)$') { $path = $Matches[1] }
        $list += [PSCustomObject]@{
            X         = $x
            Y         = $y
            Path      = $path
            Staged    = ($x -ne ' ' -and $x -ne '?')
            Unstaged  = ($y -ne ' ')
            Untracked = ($x -eq '?' -and $y -eq '?')
        }
    }
    return ,$list
}

function Invoke-PreCommitCheck([switch]$Interactive) {
    $stagedFiles = @(git -c core.quotepath=false diff --cached --name-only --diff-filter=ACM 2>$null)
    if ($stagedFiles.Count -eq 0) {
        if ($Interactive) {
            Write-Host "No staged files to check." -ForegroundColor Yellow
        }
        return 0
    }

    $root = Get-RepoRoot
    $errors = @()
    $warnings = @()

    $blockedFilePatterns = @(
        '(^|/)\.env(\..+)?$',
        '(^|/)id_(rsa|dsa|ed25519|ecdsa)$',
        '\.(pem|key|p12|pfx|keystore)$'
    )

    $secretPatterns = @(
        @{ Name = "Private Key Block";     Regex = '-----BEGIN (RSA |EC |OPENSSH |DSA |PGP )?PRIVATE KEY-----' },
        @{ Name = "AWS Access Key";        Regex = '\bAKIA[0-9A-Z]{16}\b' },
        @{ Name = "GitHub Token";          Regex = '\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{20,}\b' },
        @{ Name = "Slack Token";           Regex = '\bxox[baprs]-[0-9A-Za-z-]{10,}\b' },
        @{ Name = "Hardcoded Secret/Key";  Regex = '(?i)(api[_-]?key|client[_-]?secret|access[_-]?token|password|passwd|db_pass)\s*[:=]\s*[''"][^''"\s]{8,}[''"]' }
    )

    $maxBytes = 5 * 1024 * 1024

    foreach ($file in $stagedFiles) {
        if ([string]::IsNullOrWhiteSpace($file)) { continue }

        foreach ($pat in $blockedFilePatterns) {
            if ($file -match $pat) {
                $errors += "Sensitive file staged: $file"
                break
            }
        }

        $fullPath = Join-Path $root $file
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $size = (Get-Item -LiteralPath $fullPath).Length
            if ($size -gt $maxBytes) {
                $mb = [Math]::Round($size / 1MB, 2)
                $errors += "Large file ($mb MB > 5 MB): $file"
            }
        }

        $diffLines = @(git -c core.quotepath=false diff --cached -U0 -- "$file" 2>$null)
        foreach ($dl in $diffLines) {
            if ($dl -notmatch '^\+' -or $dl -match '^\+\+\+\s') { continue }
            $content = $dl.Substring(1)

            if ($content -match '^(<{7}|={7}|>{7})(\s|$)') {
                $errors += "Merge conflict marker in $file`: $($content.Trim())"
            }

            foreach ($sp in $secretPatterns) {
                if ($content -match $sp.Regex) {
                    $errors += "$($sp.Name) detected in $file"
                }
            }

            if ($content -match '\b(debugger;|console\.log\(|Write-Host\s+[''"]DEBUG)\b') {
                $warnings += "Debug leftover in $file`: $($content.Trim())"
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
    if ([string]::IsNullOrWhiteSpace($msgPath) -or -not (Test-Path -LiteralPath $msgPath)) {
        Write-Host "[git-good] Commit message file not found: $msgPath" -ForegroundColor Red
        return 1
    }

    $rawLines = Get-Content -LiteralPath $msgPath
    $cleanLines = @($rawLines | Where-Object { $_ -notmatch '^\s*#' })
    $subject = if ($cleanLines.Count -gt 0) { $cleanLines[0].Trim() } else { "" }

    if ([string]::IsNullOrWhiteSpace($subject)) {
        Write-Host "[git-good] Commit message cannot be empty." -ForegroundColor Red
        return 1
    }

    if ($subject -match '^(Merge |Revert "|(fixup|squash)! )') {
        return 0
    }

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

    if ($subject.Length -gt 72) {
        Write-Host "[git-good] Note: Subject is $($subject.Length) chars (recommended <= 72)." -ForegroundColor Yellow
    }

    return 0
}

function Get-HookStatus {
    $hooksDir = Get-HooksDir
    if (-not $hooksDir) { return @{ PreCommit = "No Repo"; CommitMsg = "No Repo" } }
    $res = @{}
    foreach ($pair in @(@("PreCommit", "pre-commit"), @("CommitMsg", "commit-msg"))) {
        $p = Join-Path $hooksDir $pair[1]
        if (-not (Test-Path $p)) {
            $res[$pair[0]] = "Not Installed"
        } else {
            $txt = Get-Content $p -Raw -ErrorAction SilentlyContinue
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
    $hooksDir = Get-HooksDir
    if (-not $hooksDir) {
        Write-Host "Not inside a Git repository." -ForegroundColor Red
        return
    }
    if (-not (Test-Path $hooksDir)) {
        New-Item -ItemType Directory -Path $hooksDir -Force | Out-Null
    }

    $posixScript = $script:SelfPath -replace '\\', '/'
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false

    $specs = @(
        @{ File = "pre-commit"; Cmd = "hook-pre-commit"; Args = '"$@"' },
        @{ File = "commit-msg"; Cmd = "hook-commit-msg"; Args = '"$1"' }
    )

    foreach ($sp in $specs) {
        $target = Join-Path $hooksDir $sp.File
        if (Test-Path $target) {
            $existing = Get-Content $target -Raw -ErrorAction SilentlyContinue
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
        if (Test-Path $target) {
            $txt = Get-Content $target -Raw -ErrorAction SilentlyContinue
            if ($txt -match 'GIT-GOOD-MANAGED') {
                Remove-Item -LiteralPath $target -Force
                $bak = "$target.bak"
                if (Test-Path $bak) {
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
    $profDir = Split-Path $PROFILE -Parent
    if (-not (Test-Path $profDir)) {
        New-Item -ItemType Directory -Path $profDir -Force | Out-Null
    }
    if (-not (Test-Path $PROFILE)) {
        New-Item -ItemType File -Path $PROFILE -Force | Out-Null
    }
    $content = Get-Content $PROFILE -Raw -ErrorAction SilentlyContinue
    if ($content -match 'function gg\s*\{') {
        Write-Host "'gg' shortcut already exists in $PROFILE" -ForegroundColor Yellow
        return
    }
    $snippet = "`r`nfunction gg { & '$($script:SelfPath)' @args }`r`n"
    Add-Content -Path $PROFILE -Value $snippet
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
    $maxLen = $w - $x
    if ($text.Length -gt $maxLen) { $text = $text.Substring(0, $maxLen) }
    [Console]::SetCursorPosition($x, $y)
    [Console]::ForegroundColor = $fg
    [Console]::BackgroundColor = $bg
    [Console]::Write($text)
}

function Draw-Header([string]$subtitle) {
    $w = [Console]::WindowWidth
    $repoName = Split-Path (Get-RepoRoot) -Leaf
    $branch = Get-CurrentBranch
    $ab = Get-AheadBehind
    $bar = (" GIT GOOD  |  Repo: $repoName  |  Branch: $branch$ab  |  $subtitle ").PadRight($w)
    Write-TUI 0 0 $bar ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)
}

function Draw-Footer([string]$hints) {
    $w = [Console]::WindowWidth
    $y = [Console]::WindowHeight - 1
    Write-TUI 0 $y (" " + $hints).PadRight($w) ([ConsoleColor]::White) ([ConsoleColor]::DarkBlue)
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

function Read-StyledLine([string]$prompt, [string]$prefixPreview = "", [int]$warnLen = 50, [int]$maxLen = 72, [bool]$allowEmpty = $false) {
    $buf = ""
    [Console]::CursorVisible = $true
    Write-Host ""
    Write-Host $prompt -ForegroundColor Cyan

    $inputRow = [Console]::CursorTop
    if ($inputRow -ge [Console]::WindowHeight - 2) {
        Write-Host ""
        Write-Host ""
        $inputRow = [Console]::CursorTop - 2
    }

    while ($true) {
        $full = "$prefixPreview$buf"
        $len = $full.Length
        $meterCol = if ($len -le $warnLen) { [ConsoleColor]::Green } elseif ($len -le $maxLen) { [ConsoleColor]::Yellow } else { [ConsoleColor]::Red }

        $w = [Console]::WindowWidth
        Write-TUI 0 $inputRow ("> " + $prefixPreview).PadRight($w) ([ConsoleColor]::DarkGray) ([ConsoleColor]::Black)
        Write-TUI (2 + $prefixPreview.Length) $inputRow $buf ([ConsoleColor]::White) ([ConsoleColor]::Black)
        Write-TUI 0 ($inputRow + 1) ("Length: $len/$maxLen   (Enter: Confirm, Esc: Cancel)").PadRight($w) $meterCol ([ConsoleColor]::Black)
        [Console]::SetCursorPosition([Math]::Min($w - 1, 2 + $full.Length), $inputRow)

        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::Escape) {
            [Console]::CursorVisible = $false
            return $null
        } elseif ($k.Key -eq [ConsoleKey]::Enter) {
            if ($buf.Trim().Length -eq 0 -and -not $allowEmpty) { continue }
            [Console]::CursorVisible = $false
            Write-Host ""
            Write-Host ""
            return $buf.Trim()
        } elseif ($k.Key -eq [ConsoleKey]::Backspace) {
            if ($buf.Length -gt 0) {
                $buf = $buf.Substring(0, $buf.Length - 1)
            }
        } elseif ($k.KeyChar -ge ' ' -and $k.KeyChar -ne "`0") {
            $buf += $k.KeyChar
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
        $listHeight = $h - 5

        if ($files.Count -eq 0) {
            Write-TUI 3 4 "Working tree clean! Nothing to stage or commit." ([ConsoleColor]::Green)
            Write-TUI 3 6 "Press [B] to manage branches, [R] for rescue/undo, or [Esc] for menu." ([ConsoleColor]::Gray)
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

                $sTag = if ($f.Staged) { "[$($f.X)]" } else { "[ ]" }
                $uTag = if ($f.Untracked) { "[?]" } elseif ($f.Unstaged) { "[$($f.Y)]" } else { "[ ]" }
                $sCol = if ($f.Staged) { [ConsoleColor]::Green } else { [ConsoleColor]::DarkGray }
                $uCol = if ($f.Untracked) { [ConsoleColor]::Magenta } elseif ($f.Unstaged) { [ConsoleColor]::Yellow } else { [ConsoleColor]::DarkGray }
                $fCol = if ($isSel) { [ConsoleColor]::White } else { [ConsoleColor]::Gray }

                $marker = if ($isSel) { ">" } else { " " }
                Write-TUI 0 $row (" " * ([Console]::WindowWidth)) $fCol $bg
                Write-TUI 1 $row $marker ([ConsoleColor]::Cyan) $bg
                Write-TUI 3 $row $sTag $sCol $bg
                Write-TUI 10 $row $uTag $uCol $bg
                Write-TUI 18 $row $f.Path $fCol $bg
            }
        }

        Draw-Footer "Space: Stage/Unstage | A: Stage All | U: Unstage All | D: Diff | X: Discard | C: Commit | Esc: Back"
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
                    if ($f.Staged -and -not $f.Unstaged) {
                        if (Test-HasHead) { git reset HEAD -- "$($f.Path)" 2>$null | Out-Null }
                        else { git rm --cached -q -- "$($f.Path)" 2>$null | Out-Null }
                    } else {
                        git add -- "$($f.Path)" 2>$null | Out-Null
                    }
                }
            }
            [ConsoleKey]::A {
                git add -A 2>$null | Out-Null
            }
            [ConsoleKey]::U {
                if (Test-HasHead) { git reset 2>$null | Out-Null }
                else { git rm -r --cached -q . 2>$null | Out-Null }
            }
            [ConsoleKey]::D {
                if ($files.Count -gt 0) {
                    $f = $files[$sel]
                    Clear-ScreenClean
                    [Console]::CursorVisible = $true
                    Write-Host "=== DIFF: $($f.Path) ===" -ForegroundColor Cyan
                    $diffOut = @()
                    if ($f.Untracked) {
                        $diffOut = Get-Content -LiteralPath (Join-Path (Get-RepoRoot) $f.Path) -TotalCount 60 -ErrorAction SilentlyContinue
                    } else {
                        $diffOut = @(git diff -- "$($f.Path)" 2>$null)
                        $stagedDiff = @(git diff --cached -- "$($f.Path)" 2>$null)
                        if ($stagedDiff.Count -gt 0) {
                            Write-Host "[Staged Diff]" -ForegroundColor Green
                            foreach ($dl in ($stagedDiff | Select-Object -First 40)) {
                                $c = if ($dl -match '^\+') { "Green" } elseif ($dl -match '^-') { "Red" } elseif ($dl -match '^@@') { "Cyan" } else { "Gray" }
                                Write-Host $dl -ForegroundColor $c
                            }
                            Write-Host ""
                        }
                    }
                    if ($diffOut.Count -gt 0) {
                        if (-not $f.Untracked) { Write-Host "[Unstaged Diff]" -ForegroundColor Yellow }
                        foreach ($dl in ($diffOut | Select-Object -First 45)) {
                            $c = if ($f.Untracked) { "White" } elseif ($dl -match '^\+') { "Green" } elseif ($dl -match '^-') { "Red" } elseif ($dl -match '^@@') { "Cyan" } else { "Gray" }
                            Write-Host $dl -ForegroundColor $c
                        }
                    }
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::X {
                if ($files.Count -gt 0) {
                    $f = $files[$sel]
                    Clear-ScreenClean
                    [Console]::CursorVisible = $true
                    if (Confirm-Action "Permanently discard unstaged changes to '$($f.Path)'?") {
                        if ($f.Untracked) {
                            Remove-Item -LiteralPath (Join-Path (Get-RepoRoot) $f.Path) -Force
                        } else {
                            git checkout -- "$($f.Path)" 2>$null | Out-Null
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
    $staged = @(git -c core.quotepath=false diff --cached --name-only 2>$null)
    if ($staged.Count -eq 0) {
        Clear-ScreenClean
        [Console]::CursorVisible = $true
        Write-Host "No changes are currently staged for commit." -ForegroundColor Yellow
        $unstaged = Get-RepoFiles
        if ($unstaged.Count -eq 0) {
            Write-Host "Working tree is completely clean." -ForegroundColor Green
            Show-PausePrompt
            [Console]::CursorVisible = $false
            return
        }
        Write-Host "  [A] Stage ALL $($unstaged.Count) changed file(s) and continue" -ForegroundColor Cyan
        Write-Host "  [I] Open Interactive Stager" -ForegroundColor Cyan
        Write-Host "  [Esc] Cancel" -ForegroundColor DarkGray
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::A) {
            git add -A 2>$null | Out-Null
        } elseif ($k.Key -eq [ConsoleKey]::I) {
            [Console]::CursorVisible = $false
            Show-StageUI
            return
        } else {
            [Console]::CursorVisible = $false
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
        $stagedCount = @(git diff --cached --name-only 2>$null).Count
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
        } elseif ($k.Key -eq [ConsoleKey]::Escape) {
            return
        } elseif ($k.Key -eq [ConsoleKey]::Enter) {
            break
        }
    }

    $chosenType = $types[$sel].Key

    Clear-ScreenClean
    Draw-Header "Commit Wizard - Step 2/4: Scope & Subject"
    $scope = Read-StyledLine "Optional scope (e.g. auth, ui, api) - press Enter to skip:" "$chosenType(" 20 30 $true
    if ($null -eq $scope) { return }
    $scopePart = if ($scope -ne "") { "($scope)" } else { "" }

    [Console]::CursorVisible = $true
    $isBreaking = Confirm-Action "Is this a BREAKING CHANGE?"
    [Console]::CursorVisible = $false
    $bang = if ($isBreaking) { "!" } else { "" }

    $prefix = "${chosenType}${scopePart}${bang}: "
    $subject = Read-StyledLine "Enter short commit description (imperative mood, e.g. 'add login validation'):" $prefix 50 72 $false
    if ($null -eq $subject) { return }

    Clear-ScreenClean
    Draw-Header "Commit Wizard - Step 3/4: Optional Body"
    $body = Read-StyledLine "Optional extended body/notes (press Enter to skip):" "" 120 200 $true
    if ($null -eq $body) { return }

    $fullHeader = "$prefix$subject"
    Clear-ScreenClean
    Draw-Header "Commit Wizard - Step 4/4: Review & Commit"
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
    if ($checkCode -ne 0) {
        if (-not (Confirm-Action "Pre-commit safety check failed. Force commit with --no-verify?")) {
            Show-PausePrompt "Commit cancelled."
            [Console]::CursorVisible = $false
            return
        }
        $useNoVerify = $true
    } else {
        $useNoVerify = $false
    }

    if (Confirm-Action "Proceed with commit?") {
        $argsList = @("commit", "-m", $fullHeader)
        if ($body -ne "") { $argsList += @("-m", $body) }
        if ($isBreaking) { $argsList += @("-m", "BREAKING CHANGE: $subject") }
        if ($useNoVerify) { $argsList += "--no-verify" }

        & git @argsList
        if ($LASTEXITCODE -eq 0) {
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
    $sel = 0

    while ($true) {
        $rawBranches = @(git for-each-ref --sort=-committerdate --format='%(HEAD)|%(refname:short)|%(committerdate:relative)|%(subject)' refs/heads/ 2>$null)
        $branches = @()
        foreach ($rb in $rawBranches) {
            $parts = $rb -split '\|', 4
            if ($parts.Count -lt 4) { continue }
            $bName = $parts[1]
            if ($filter -eq "" -or $bName -like "*$filter*") {
                $branches += [PSCustomObject]@{
                    Current = ($parts[0] -eq '*')
                    Name    = $bName
                    Age     = $parts[2]
                    Subject = $parts[3]
                }
            }
        }

        if ($sel -ge $branches.Count) { $sel = [Math]::Max(0, $branches.Count - 1) }

        Clear-ScreenClean
        Draw-Header "Branch Switcher & Cleaner"
        Write-TUI 2 2 ("Filter (type to search): " + $filter + "_") ([ConsoleColor]::Yellow)

        $h = [Console]::WindowHeight
        $maxRows = $h - 6
        if ($branches.Count -eq 0) {
            Write-TUI 2 4 "No branches match '$filter'." ([ConsoleColor]::DarkGray)
        } else {
            for ($i = 0; $i -lt [Math]::Min($branches.Count, $maxRows); $i++) {
                $b = $branches[$i]
                $isSel = ($i -eq $sel)
                $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
                $fg = if ($b.Current) { [ConsoleColor]::Green } elseif ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
                $star = if ($b.Current) { "* " } else { "  " }
                $line = ("$star$($b.Name.PadRight(28)) $($b.Age.PadRight(15)) $($b.Subject)").PadRight([Console]::WindowWidth - 2)
                Write-TUI 1 (4 + $i) $line $fg $bg
            }
        }

        Draw-Footer "Type: Filter | Enter: Checkout | Ctrl+N: New Branch | Ctrl+L: Clean Merged | Ctrl+D: Delete | Esc: Back"
        $k = [Console]::ReadKey($true)

        if ($k.Key -eq [ConsoleKey]::Escape) {
            if ($filter -ne "") { $filter = ""; $sel = 0 } else { return }
        } elseif ($k.Key -eq [ConsoleKey]::UpArrow) {
            if ($branches.Count -gt 0) { $sel = ($sel + $branches.Count - 1) % $branches.Count }
        } elseif ($k.Key -eq [ConsoleKey]::DownArrow) {
            if ($branches.Count -gt 0) { $sel = ($sel + 1) % $branches.Count }
        } elseif ($k.Key -eq [ConsoleKey]::Backspace) {
            if ($filter.Length -gt 0) { $filter = $filter.Substring(0, $filter.Length - 1); $sel = 0 }
        } elseif ($k.Key -eq [ConsoleKey]::Enter) {
            if ($branches.Count -gt 0 -and -not $branches[$sel].Current) {
                $target = $branches[$sel].Name
                Clear-ScreenClean
                [Console]::CursorVisible = $true
                $dirty = (Get-RepoFiles).Count -gt 0
                if ($dirty) {
                    Write-Host "Working tree has uncommitted changes." -ForegroundColor Yellow
                    if (Confirm-Action "Auto-stash changes, switch to '$target', and pop stash?") {
                        git stash push -u -m "git-good auto-stash"
                        git checkout $target
                        if ($LASTEXITCODE -eq 0) { git stash pop }
                    }
                } else {
                    git checkout $target
                }
                Show-PausePrompt
                [Console]::CursorVisible = $false
            }
        } elseif ($k.Modifiers -band [ConsoleModifiers]::Control -and $k.Key -eq [ConsoleKey]::N) {
            Clear-ScreenClean
            Draw-Header "Create New Branch"
            $newName = Read-StyledLine "New branch name (e.g. feat/dark-mode):" "" 30 60 $false
            if ($null -ne $newName) {
                [Console]::CursorVisible = $true
                git checkout -b $newName
                Show-PausePrompt
                [Console]::CursorVisible = $false
            }
        } elseif ($k.Modifiers -band [ConsoleModifiers]::Control -and $k.Key -eq [ConsoleKey]::L) {
            Clear-ScreenClean
            [Console]::CursorVisible = $true
            $cur = Get-CurrentBranch
            $merged = @(git branch --merged 2>$null | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith("*") -and $_ -notin @("main", "master", "develop", $cur) })
            if ($merged.Count -eq 0) {
                Write-Host "No stale merged branches to clean up!" -ForegroundColor Green
            } else {
                Write-Host "Merged branches eligible for safe deletion:" -ForegroundColor Cyan
                foreach ($m in $merged) { Write-Host "  - $m" -ForegroundColor Yellow }
                if (Confirm-Action "Delete these $($merged.Count) merged branch(es)?") {
                    foreach ($m in $merged) { git branch -d $m }
                }
            }
            Show-PausePrompt
            [Console]::CursorVisible = $false
        } elseif ($k.Modifiers -band [ConsoleModifiers]::Control -and $k.Key -eq [ConsoleKey]::D) {
            if ($branches.Count -gt 0 -and -not $branches[$sel].Current) {
                $target = $branches[$sel].Name
                Clear-ScreenClean
                [Console]::CursorVisible = $true
                if (Confirm-Action "Delete branch '$target'?") {
                    git branch -d $target
                    if ($LASTEXITCODE -ne 0) {
                        if (Confirm-Action "Branch '$target' is unmerged. Force delete (-D)?") {
                            git branch -D $target
                        }
                    }
                }
                Show-PausePrompt
                [Console]::CursorVisible = $false
            }
        } elseif ($k.KeyChar -ge ' ' -and $k.KeyChar -ne "`0" -and -not ($k.Modifiers -band [ConsoleModifiers]::Control)) {
            $filter += $k.KeyChar
            $sel = 0
        }
    }
}

function Show-StashUI {
    $sel = 0
    while ($true) {
        $stashes = @(git stash list 2>$null)
        if ($sel -ge $stashes.Count) { $sel = [Math]::Max(0, $stashes.Count - 1) }

        Clear-ScreenClean
        Draw-Header "Stash Manager"

        if ($stashes.Count -eq 0) {
            Write-TUI 3 4 "No stashes saved." ([ConsoleColor]::DarkGray)
            Write-TUI 3 6 "Press [N] to create a new stash from current changes." ([ConsoleColor]::Gray)
        } else {
            $maxRows = [Console]::WindowHeight - 6
            for ($i = 0; $i -lt [Math]::Min($stashes.Count, $maxRows); $i++) {
                $isSel = ($i -eq $sel)
                $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
                $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
                $mark = if ($isSel) { "> " } else { "  " }
                Write-TUI 1 (3 + $i) ($mark + $stashes[$i]).PadRight([Console]::WindowWidth - 2) $fg $bg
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
                    Clear-ScreenClean
                    [Console]::CursorVisible = $true
                    Write-Host "=== PREVIEW stash@{$sel} ===" -ForegroundColor Cyan
                    git stash show -p "stash@{$sel}" | Select-Object -First 45 | ForEach-Object {
                        $c = if ($_ -match '^\+') { "Green" } elseif ($_ -match '^-') { "Red" } elseif ($_ -match '^@@') { "Cyan" } else { "Gray" }
                        Write-Host $_ -ForegroundColor $c
                    }
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::P {
                if ($stashes.Count -gt 0) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    git stash pop "stash@{$sel}"
                    Show-PausePrompt; [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::A {
                if ($stashes.Count -gt 0) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    git stash apply "stash@{$sel}"
                    Show-PausePrompt; [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::N {
                Clear-ScreenClean
                Draw-Header "Create Stash"
                $msg = Read-StyledLine "Optional stash message (press Enter for default):" "" 40 80 $true
                if ($null -ne $msg) {
                    [Console]::CursorVisible = $true
                    if ($msg -eq "") { git stash push -u } else { git stash push -u -m $msg }
                    Show-PausePrompt
                    [Console]::CursorVisible = $false
                }
            }
            [ConsoleKey]::D {
                if ($stashes.Count -gt 0) {
                    Clear-ScreenClean; [Console]::CursorVisible = $true
                    if (Confirm-Action "Drop stash@{$sel} permanently?") {
                        git stash drop "stash@{$sel}"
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
        @{ Title = "Undo last commit (KEEP changes staged)";   Desc = "git reset --soft HEAD~1 (Great for fixing commit message/files)" },
        @{ Title = "Undo last commit (KEEP changes unstaged)"; Desc = "git reset --mixed HEAD~1 (Uncommit and unstage safely)" },
        @{ Title = "Amend last commit with staged files";      Desc = "git commit --amend --no-edit (Fold staged fixes into last commit)" },
        @{ Title = "Move last commit off main to new branch";  Desc = "Resets current branch back 1 commit & moves it to a new branch!" },
        @{ Title = "Unstage all files";                        Desc = "git reset (Keep all edits in working tree)" },
        @{ Title = "Browse Reflog (Time-Travel Recovery)";     Desc = "Recover lost commits or branches from git reflog" }
    )
    $sel = 0

    while ($true) {
        Clear-ScreenClean
        Draw-Header "Oops! Undo & Rescue"

        if (Test-HasHead) {
            $last = git log -1 --oneline 2>$null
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
                    elseif (Confirm-Action "Soft reset HEAD~1 (keep changes staged)?") { git reset --soft HEAD~1 }
                }
                1 {
                    if (-not (Test-HasHead)) { Write-Host "No commits to undo." -ForegroundColor Yellow }
                    elseif (Confirm-Action "Mixed reset HEAD~1 (keep changes unstaged)?") { git reset --mixed HEAD~1 }
                }
                2 {
                    if (-not (Test-HasHead)) { Write-Host "No commits to amend." -ForegroundColor Yellow }
                    elseif (Confirm-Action "Amend last commit with currently staged changes?") { git commit --amend --no-edit }
                }
                3 {
                    if (-not (Test-HasHead)) { Write-Host "No commits yet." -ForegroundColor Yellow }
                    else {
                        [Console]::CursorVisible = $false
                        $newBr = Read-StyledLine "Name for the new branch to move last commit onto:" "" 30 60 $false
                        if ($null -ne $newBr) {
                            [Console]::CursorVisible = $true
                            git branch $newBr
                            if ($LASTEXITCODE -eq 0) {
                                git reset --hard HEAD~1
                                git checkout $newBr
                                Write-Host "Moved last commit onto '$newBr' cleanly!" -ForegroundColor Green
                            }
                        }
                    }
                }
                4 {
                    git reset
                    Write-Host "Unstaged all files." -ForegroundColor Green
                }
                5 {
                    $entries = @(git reflog -n 15 --oneline 2>$null)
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
                            if ($rName) { git checkout -b $rName $sha }
                        }
                    }
                }
            }
            Show-PausePrompt
            [Console]::CursorVisible = $false
        }
    }
}

function Show-HookManagerUI {
    while ($true) {
        $st = Get-HookStatus
        Clear-ScreenClean
        Draw-Header "Hooks & Shell Shortcut"

        Write-TUI 2 3 "HOOK STATUS IN THIS REPOSITORY:" ([ConsoleColor]::Cyan)
        $pcCol = if ($st.PreCommit -like "Installed*") { [ConsoleColor]::Green } else { [ConsoleColor]::Yellow }
        $cmCol = if ($st.CommitMsg -like "Installed*") { [ConsoleColor]::Green } else { [ConsoleColor]::Yellow }
        Write-TUI 4 5 ("pre-commit (secrets, conflicts, big files) : " + $st.PreCommit) $pcCol
        Write-TUI 4 6 ("commit-msg (Conventional Commits guard)    : " + $st.CommitMsg) $cmCol

        Write-TUI 2 9  "[1] Install / Update git-good hooks in this repo" ([ConsoleColor]::White)
        Write-TUI 2 10 "[2] Uninstall git-good hooks from this repo" ([ConsoleColor]::White)
        Write-TUI 2 11 "[3] Run pre-commit safety scan right now" ([ConsoleColor]::White)
        Write-TUI 2 12 "[4] Add 'gg' shortcut to PowerShell `$PROFILE" ([ConsoleColor]::White)

        Draw-Footer "1-4: Choose Action | Esc: Back"
        $k = [Console]::ReadKey($true)
        switch ($k.Key) {
            [ConsoleKey]::D1 { Clear-ScreenClean; [Console]::CursorVisible = $true; Install-GitGoodHooks; Show-PausePrompt; [Console]::CursorVisible = $false }
            [ConsoleKey]::D2 { Clear-ScreenClean; [Console]::CursorVisible = $true; Uninstall-GitGoodHooks; Show-PausePrompt; [Console]::CursorVisible = $false }
            [ConsoleKey]::D3 { Clear-ScreenClean; [Console]::CursorVisible = $true; [void](Invoke-PreCommitCheck -Interactive); Show-PausePrompt; [Console]::CursorVisible = $false }
            [ConsoleKey]::D4 { Clear-ScreenClean; [Console]::CursorVisible = $true; Install-ProfileShortcut; Show-PausePrompt; [Console]::CursorVisible = $false }
            { $_ -in [ConsoleKey]::Escape, [ConsoleKey]::Q } { return }
        }
    }
}

function Show-MainMenu {
    $items = @(
        @{ Key = "1"; Label = "Interactive Stager & Diff";   Desc = "Stage/unstage files with Space, view diffs, discard safely" },
        @{ Key = "2"; Label = "Guided Commit Wizard";        Desc = "Conventional Commit builder with live character counter" },
        @{ Key = "3"; Label = "Branch Switcher & Cleaner";   Desc = "Fuzzy search branches, auto-stash switch, clean merged" },
        @{ Key = "4"; Label = "Stash Manager";               Desc = "Preview, apply, pop, create, and drop stashes" },
        @{ Key = "5"; Label = "Oops! Undo & Rescue";         Desc = "Undo commits, move commits off main, browse reflog" },
        @{ Key = "6"; Label = "Git Hooks & 'gg' Shortcut";   Desc = "Install pre-commit & commit-msg hooks + shell alias" },
        @{ Key = "7"; Label = "Recent Commit Graph";         Desc = "Pretty visual log of recent commits" },
        @{ Key = "Q"; Label = "Quit";                        Desc = "Exit git-good" }
    )
    $sel = 0

    while ($true) {
        $files = Get-RepoFiles
        $stagedN = @($files | Where-Object { $_.Staged }).Count
        $unstagedN = @($files | Where-Object { $_.Unstaged -or $_.Untracked }).Count
        $stashN = @(git stash list 2>$null).Count
        $hk = Get-HookStatus
        $hkLabel = if ($hk.PreCommit -like "Installed*" -and $hk.CommitMsg -like "Installed*") { "ACTIVE" } else { "OFF" }

        Clear-ScreenClean
        Draw-Header "Workflow Copilot"

        Write-TUI 2 2 "Summary:" ([ConsoleColor]::DarkCyan)
        Write-TUI 11 2 "Staged: $stagedN" ([ConsoleColor]::Green)
        Write-TUI 24 2 "Unstaged/New: $unstagedN" ([ConsoleColor]::Yellow)
        Write-TUI 44 2 "Stashes: $stashN" ([ConsoleColor]::Magenta)
        Write-TUI 58 2 ("Hooks: $hkLabel") $(if ($hkLabel -eq "ACTIVE") { [ConsoleColor]::Green } else { [ConsoleColor]::DarkGray })

        for ($i = 0; $i -lt $items.Count; $i++) {
            $it = $items[$i]
            $isSel = ($i -eq $sel)
            $bg = if ($isSel) { [ConsoleColor]::DarkBlue } else { [ConsoleColor]::Black }
            $fg = if ($isSel) { [ConsoleColor]::Yellow } else { [ConsoleColor]::White }
            $mark = if ($isSel) { "> " } else { "  " }
            $rowStr = ($mark + "[$($it.Key)] " + $it.Label).PadRight([Console]::WindowWidth - 2)
            Write-TUI 1 (4 + $i * 2) $rowStr $fg $bg
            Write-TUI 7 (5 + $i * 2) $it.Desc ([ConsoleColor]::DarkGray)
        }

        Draw-Footer "Up/Down or 1-7: Select | Enter: Open | Q/Esc: Quit"
        $k = [Console]::ReadKey($true)

        switch ($k.Key) {
            { $_ -in [ConsoleKey]::UpArrow, [ConsoleKey]::K }   { $sel = ($sel + $items.Count - 1) % $items.Count }
            { $_ -in [ConsoleKey]::DownArrow, [ConsoleKey]::J } { $sel = ($sel + 1) % $items.Count }
            [ConsoleKey]::D1 { $sel = 0; Show-StageUI }
            [ConsoleKey]::D2 { $sel = 1; Invoke-CommitWizard }
            [ConsoleKey]::D3 { $sel = 2; Show-BranchUI }
            [ConsoleKey]::D4 { $sel = 3; Show-StashUI }
            [ConsoleKey]::D5 { $sel = 4; Show-RescueUI }
            [ConsoleKey]::D6 { $sel = 5; Show-HookManagerUI }
            [ConsoleKey]::D7 {
                $sel = 6
                Clear-ScreenClean; [Console]::CursorVisible = $true
                Write-Host "=== RECENT COMMIT GRAPH ===" -ForegroundColor Cyan
                if (Test-HasHead) {
                    git log --graph --abbrev-commit --decorate --format=format:'%C(bold blue)%h%C(reset) - %C(bold green)(%ar)%C(reset) %C(white)%s%C(reset) %C(dim white)- %an%C(reset)%C(auto)%d%C(reset)' -n 20
                } else {
                    Write-Host "No commits in this repository yet." -ForegroundColor Yellow
                }
                Show-PausePrompt; [Console]::CursorVisible = $false
            }
            [ConsoleKey]::Enter {
                switch ($sel) {
                    0 { Show-StageUI }
                    1 { Invoke-CommitWizard }
                    2 { Show-BranchUI }
                    3 { Show-StashUI }
                    4 { Show-RescueUI }
                    5 { Show-HookManagerUI }
                    6 {
                        Clear-ScreenClean; [Console]::CursorVisible = $true
                        Write-Host "=== RECENT COMMIT GRAPH ===" -ForegroundColor Cyan
                        if (Test-HasHead) {
                            git log --graph --abbrev-commit --decorate --format=format:'%C(bold blue)%h%C(reset) - %C(bold green)(%ar)%C(reset) %C(white)%s%C(reset) %C(dim white)- %an%C(reset)%C(auto)%d%C(reset)' -n 20
                        } else {
                            Write-Host "No commits in this repository yet." -ForegroundColor Yellow
                        }
                        Show-PausePrompt; [Console]::CursorVisible = $false
                    }
                    7 { return }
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

if ($Command -eq "hook-pre-commit") {
    $code = Invoke-PreCommitCheck
    exit $code
}

if ($Command -eq "hook-commit-msg") {
    $code = Invoke-CommitMsgCheck $Arg1
    exit $code
}

if (-not (Test-InGitRepo)) {
    Write-Host "Not currently inside a Git repository: $(Get-Location)" -ForegroundColor Yellow
    Write-Host "Initialize a new Git repository here? [y/N]: " -ForegroundColor Cyan -NoNewline
    $ans = [Console]::ReadKey($true)
    Write-Host $ans.KeyChar
    if ($ans.Key -eq [ConsoleKey]::Y) {
        git init
        if ($LASTEXITCODE -ne 0) { exit 1 }
    } else {
        exit 0
    }
}

switch ($Command) {
    "check"           { exit (Invoke-PreCommitCheck -Interactive) }
    "install-hooks"   { Install-GitGoodHooks; exit 0 }
    "uninstall-hooks" { Uninstall-GitGoodHooks; exit 0 }
}

$origFg = [Console]::ForegroundColor
$origBg = [Console]::BackgroundColor
$origCursor = [Console]::CursorVisible

try {
    [Console]::CursorVisible = $false
    switch ($Command) {
        "status" { Show-StageUI }
        "commit" { Invoke-CommitWizard }
        "branch" { Show-BranchUI }
        "stash"  { Show-StashUI }
        "rescue" { Show-RescueUI }
        default  { Show-MainMenu }
    }
}
finally {
    [Console]::ForegroundColor = $origFg
    [Console]::BackgroundColor = $origBg
    [Console]::CursorVisible = $origCursor
    [Console]::Clear()
}
