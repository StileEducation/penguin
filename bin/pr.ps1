param(
    [Parameter(Position = 0)]
    [string]$Command,

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Arguments
)

$ErrorActionPreference = "Stop"

$UpstreamRepo = "StileEducation/penguin"
$FixedBranches = @(
    "main",
    "checkmarx-dev-dependency-upgrades",
    "review-tweaks",
    "test-by-spec"
)
$ReadmePath = Join-Path $PSScriptRoot "..\README.md"
$NoteStart = "<!-- penguin:pr-note -->"
$NoteEnd = "<!-- /penguin:pr-note -->"

function Invoke-Git {
    param([string[]]$GitArguments)
    & git @GitArguments
    if ($LASTEXITCODE -ne 0) {
        throw "git $($GitArguments -join ' ') failed with exit code $LASTEXITCODE"
    }
}

function Invoke-Gh {
    param([string[]]$GhArguments)
    & gh @GhArguments
    if ($LASTEXITCODE -ne 0) {
        throw "gh $($GhArguments -join ' ') failed with exit code $LASTEXITCODE"
    }
}

function Get-OriginSlug {
    $remoteUrl = & git remote get-url origin
    if ($LASTEXITCODE -ne 0) {
        throw "Could not read the origin remote URL."
    }
    if ($remoteUrl -notmatch 'github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$') {
        throw "Could not determine the GitHub repository from origin: $remoteUrl"
    }
    return $Matches[1]
}

function Test-WorktreeClean {
    $status = & git status --porcelain --untracked-files=no
    if ($LASTEXITCODE -ne 0) {
        throw "Could not inspect the git worktree."
    }
    return [string]::IsNullOrWhiteSpace($status)
}

function Assert-CleanWorktree {
    if (-not (Test-WorktreeClean)) {
        throw "The worktree has uncommitted changes. Commit or reset them first."
    }
}

function Reset-Main {
    Assert-CleanWorktree
    Invoke-Git @("fetch", "upstream")
    Invoke-Git @("switch", "main")
    Invoke-Git @("reset", "--hard", "upstream/main")
}

function Update-Readme {
    param([string]$Text)

    $readme = Get-Content -LiteralPath $ReadmePath -Raw
    $section = "## Debugging"
    $pattern = "(?s)(## Debugging\r?\n).*?(\r?\n## License)"

    if ($readme -match $pattern) {
        $updatedReadme = [regex]::Replace($readme, $pattern, "`$1`n$Text`n`$2")
    } else {
        $updatedReadme = $readme.TrimEnd() + "`n`n$section`n`n$Text`n"
    }

    Set-Content -LiteralPath $ReadmePath -Value $updatedReadme -NoNewline
}

function Add-ReadmeText {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        throw "README text is required."
    }

    $readme = Get-Content -LiteralPath $ReadmePath -Raw
    $updatedReadme = $readme.TrimEnd() + "`n`n$Text`n"
    Set-Content -LiteralPath $ReadmePath -Value $updatedReadme -NoNewline
}

function Get-AgentComment {
    param([string]$Text)
    if ($Text.StartsWith("@agent")) {
        return $Text
    }
    return "@agent $Text"
}

function Get-BuildEnvironment {
    $output = & "C:\Program Files\Git\bin\bash.exe" -lc 'uname -a && bash --version'
    if ($LASTEXITCODE -ne 0) {
        throw "Could not capture the build environment."
    }
    return ($output -join "`n").Trim()
}

function Open-PullRequest {
    param([string]$Text)

    Reset-Main
    $timestamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddHHmmss")
    $branch = "readme-note-$timestamp"
    Invoke-Git @("switch", "-c", $branch)
    Update-Readme -Text $Text
    Invoke-Git @("add", "README.md")
    Invoke-Git @("commit", "-m", "Update README")
    Invoke-Git @("push", "-u", "origin", $branch)

    $originOwner = ((Get-OriginSlug) -split "/")[0]
    $prUrl = Invoke-Gh @(
        "pr", "create",
        "--repo", $UpstreamRepo,
        "--base", "main",
        "--head", "$originOwner`:$branch",
        "--title", $Text,
        "--body", $Text
    )

    if ($prUrl -notmatch '/pull/(\d+)') {
        throw "Could not determine the pull request number from: $prUrl"
    }
    $prNumber = $Matches[1]

    $commentPath = Join-Path $env:TEMP "penguin-agent-comment-$prNumber.txt"
    Set-Content -LiteralPath $commentPath -Value (Get-AgentComment -Text $Text) -Encoding UTF8
    Invoke-Gh @(
        "pr", "comment", $prNumber,
        "--repo", $UpstreamRepo,
        "--body-file", $commentPath
    )
    Remove-Item -LiteralPath $commentPath

}

function Open-PullRequests {
    param(
        [int]$Count,
        [string]$Text
    )

    Assert-CleanWorktree
    $timestamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddHHmmss")
    $batchPrefix = "readme-note-batch-$timestamp"

    for ($index = 1; $index -le $Count; $index++) {
        Reset-Main
        $branch = "$batchPrefix-$index"
        Invoke-Git @("switch", "-c", $branch)
        Update-Readme -Text $Text
        Invoke-Git @("add", "README.md")
        Invoke-Git @("commit", "-m", "Update README")
        Invoke-Git @("push", "-u", "origin", $branch)

        $originOwner = ((Get-OriginSlug) -split "/")[0]
        $prUrl = Invoke-Gh @(
            "pr", "create",
            "--repo", $UpstreamRepo,
            "--base", "main",
            "--head", "$originOwner`:$branch",
            "--title", $Text,
            "--body", $Text
        )

        if ($prUrl -notmatch '/pull/(\d+)') {
            throw "Could not determine the pull request number from: $prUrl"
        }
        $prNumber = $Matches[1]

        $commentPath = Join-Path $env:TEMP "penguin-agent-comment-$prNumber.txt"
        Set-Content -LiteralPath $commentPath -Value (Get-AgentComment -Text $Text) -Encoding UTF8
        Invoke-Gh @(
            "pr", "comment", $prNumber,
            "--repo", $UpstreamRepo,
            "--body-file", $commentPath
        )
        Remove-Item -LiteralPath $commentPath
        Invoke-Git @("switch", "main")
        Invoke-Git @("branch", "-D", $branch)
    }
    Reset-Main
}

function Open-PullRequestsFromBranches {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        throw "PR text is required."
    }

    $originalBranch = & git rev-parse --abbrev-ref HEAD
    if ($LASTEXITCODE -ne 0) {
        throw "Could not determine the current branch."
    }

    $prompt = $Text
    $description = $Text

    Invoke-Git @("fetch", "upstream")

    Invoke-Git @(
        "add", "-A", "--", ".",
        ":(exclude)bin/pr",
        ":(exclude)bin/pr.ps1",
        ":(exclude)bin/pr.zip",
        ":(exclude)AGENTS.md",
        ":(exclude)CLAUDE.md"
    )
    $stagedFiles = & git diff --cached --name-only
    if ($LASTEXITCODE -ne 0) {
        throw "Could not inspect staged changes."
    }
    if (-not $stagedFiles) {
        throw "No changes were found to open pull requests with."
    }
    Invoke-Git @("commit", "-m", "Apply local changes")

    $timestamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddHHmmss")
    $patchPath = Join-Path $env:TEMP "penguin-open-branches-$timestamp.patch"
    Invoke-Git @("diff", "--binary", "--output=$patchPath", "HEAD^", "HEAD")
    if (-not (Test-Path -LiteralPath $patchPath) -or (Get-Item -LiteralPath $patchPath).Length -eq 0) {
        throw "The generated patch was empty."
    }

    $originOwner = ((Get-OriginSlug) -split "/")[0]
    $temporaryBranches = @()

    foreach ($branch in $FixedBranches) {
        $temporaryBranch = "penguin/open-$branch-$timestamp"
        $temporaryBranches += $temporaryBranch
        Invoke-Git @("switch", "-c", $temporaryBranch, "upstream/$branch")
        Invoke-Git @("apply", "--3way", $patchPath)
        Invoke-Git @(
            "add", "-A", "--", ".",
            ":(exclude)bin/pr",
            ":(exclude)bin/pr.ps1",
            ":(exclude)bin/pr.zip",
            ":(exclude)AGENTS.md",
            ":(exclude)CLAUDE.md"
        )
        Invoke-Git @("commit", "-m", "Apply local changes")
        Invoke-Git @("push", "--force-with-lease", "origin", "$temporaryBranch`:$branch")

        $prUrl = Invoke-Gh @(
            "pr", "create",
            "--repo", $UpstreamRepo,
            "--base", $branch,
            "--head", "$originOwner`:$branch",
            "--title", $prompt,
            "--body", $description
        )

        if ($prUrl -notmatch '/pull/(\d+)') {
            throw "Could not determine the pull request number from: $prUrl"
        }
    }

    Invoke-Git @("switch", $originalBranch)
    foreach ($temporaryBranch in $temporaryBranches) {
        Invoke-Git @("branch", "-D", $temporaryBranch)
    }
    Remove-Item -LiteralPath $patchPath
}

function Cleanup-PullRequest {
    param([string]$PrNumber)

    Assert-CleanWorktree
    $originOwner = ((Get-OriginSlug) -split "/")[0]
    $pullRequestJson = Invoke-Gh @(
        "pr", "view", $PrNumber,
        "--repo", $UpstreamRepo,
        "--json", "author,headRefName,headRepositoryOwner"
    )
    $pullRequest = $pullRequestJson | ConvertFrom-Json
    if ($pullRequest.author.is_bot -or $pullRequest.headRepositoryOwner.login -ne $originOwner) {
        Write-Host "Skipping PR #$PrNumber because it is agent-created or from another fork."
        return
    }

    Invoke-Gh @("pr", "close", $PrNumber, "--repo", $UpstreamRepo)
    if ($pullRequest.headRefName -ne "main") {
        Invoke-Git @("push", "origin", "--delete", $pullRequest.headRefName)
        if (git show-ref --verify --quiet "refs/heads/$($pullRequest.headRefName)") {
            Invoke-Git @("branch", "-D", $pullRequest.headRefName)
        }
    }
}

function Cleanup-PullRequests {
    param([int]$Count)

    Assert-CleanWorktree
    $originOwner = ((Get-OriginSlug) -split "/")[0]
    $pullRequestsJson = Invoke-Gh @(
        "pr", "list",
        "--repo", $UpstreamRepo,
        "--state", "open",
        "--limit", "100",
        "--json", "author,headRefName,headRepositoryOwner"
    )
    $pullRequests = $pullRequestsJson | ConvertFrom-Json |
        Where-Object {
            -not $_.author.is_bot -and
            $_.headRepositoryOwner.login -eq $originOwner -and
            $FixedBranches -contains $_.headRefName
        } |
        Sort-Object number -Descending

    if (-not $pullRequests) {
        throw "No batch pull requests were found."
    }

    $batchPullRequests = $pullRequests

    if ($Count -gt 0 -and $batchPullRequests.Count -gt $Count) {
        $batchPullRequests = $batchPullRequests | Select-Object -First $Count
    }

    foreach ($pullRequest in $batchPullRequests) {
        Invoke-Gh @("pr", "close", "$($pullRequest.number)", "--repo", $UpstreamRepo)
        Invoke-Git @("push", "origin", "--delete", $pullRequest.headRefName)
    }

    foreach ($pullRequest in $batchPullRequests) {
        if ($pullRequest.headRefName -ne "main") {
            if (git show-ref --verify --quiet "refs/heads/$($pullRequest.headRefName)") {
                Invoke-Git @("branch", "-D", $pullRequest.headRefName)
            }
        }
    }
}

function Add-FixPrComments {
    $originOwner = ((Get-OriginSlug) -split "/")[0]
    $pullRequestsJson = Invoke-Gh @(
        "pr", "list",
        "--repo", $UpstreamRepo,
        "--state", "open",
        "--limit", "100",
        "--json", "number,headRepositoryOwner,headRefName"
    )
    $pullRequests = $pullRequestsJson | ConvertFrom-Json |
        Where-Object { $_.headRepositoryOwner.login -eq $originOwner }

    foreach ($pullRequest in $pullRequests) {
        $commentPath = Join-Path $env:TEMP "penguin-agent-fix-comment-$($pullRequest.number).txt"
        Set-Content -LiteralPath $commentPath -Value "@agent fix-pr" -Encoding UTF8
        Invoke-Gh @(
            "pr", "comment", "$($pullRequest.number)",
            "--repo", $UpstreamRepo,
            "--body-file", $commentPath
        )
        Remove-Item -LiteralPath $commentPath
    }
}

function Cleanup-AllPullRequests {
    Assert-CleanWorktree
    $originOwner = ((Get-OriginSlug) -split "/")[0]
    $pullRequestsJson = Invoke-Gh @(
        "pr", "list",
        "--repo", $UpstreamRepo,
        "--state", "open",
        "--limit", "100",
        "--json", "author,headRepositoryOwner,headRefName,number"
    )
    $pullRequests = $pullRequestsJson | ConvertFrom-Json |
        Where-Object {
            -not $_.author.is_bot -and
            $_.headRepositoryOwner.login -eq $originOwner
        }

    foreach ($pullRequest in $pullRequests) {
        Invoke-Gh @("pr", "close", "$($pullRequest.number)", "--repo", $UpstreamRepo)
        if (
            $pullRequest.headRepositoryOwner.login -eq $originOwner -and
            $pullRequest.headRefName -ne "main"
        ) {
            Invoke-Git @("push", "origin", "--delete", $pullRequest.headRefName)
            if (git show-ref --verify --quiet "refs/heads/$($pullRequest.headRefName)") {
                Invoke-Git @("branch", "-D", $pullRequest.headRefName)
            }
        }
    }
}

function Reset-Branch {
    $branch = & git rev-parse --abbrev-ref HEAD
    if ($LASTEXITCODE -ne 0) {
        throw "Could not determine the current branch."
    }
    Reset-Main
    if ($branch -ne "main") {
        Invoke-Git @("branch", "-D", $branch)
    }
}

function Show-Usage {
    @(
        "Usage:",
        "  .\bin\pr.ps1 open `"Your README note`"",
        "  .\bin\pr.ps1 open-many <count> `"Your README note`"",
        "  .\bin\pr.ps1 open-branches `"Your PR title and description`"",
        "  .\bin\pr.ps1 cleanup <PR number>",
        "  .\bin\pr.ps1 cleanup-many <count>",
        "  .\bin\pr.ps1 cleanup-all",
        "  .\bin\pr.ps1 fix-pr",
        "  .\bin\pr.ps1 reset"
    ) -join [Environment]::NewLine
}

switch ($Command) {
    "open" {
        $text = $Arguments -join " "
        if ([string]::IsNullOrWhiteSpace($text)) {
            Show-Usage
            exit 1
        }
        Open-PullRequest -Text $text
    }
    "cleanup" {
        $prNumber = $Arguments | Select-Object -First 1
        if ([string]::IsNullOrWhiteSpace($prNumber)) {
            Show-Usage
            exit 1
        }
        Cleanup-PullRequest -PrNumber $prNumber
    }
    "open-many" {
        $count = $Arguments | Select-Object -First 1
        $text = $Arguments | Select-Object -Skip 1
        if ([string]::IsNullOrWhiteSpace($count) -or [string]::IsNullOrWhiteSpace(($text -join " "))) {
            Show-Usage
            exit 1
        }
        Open-PullRequests -Count ([int]$count) -Text ($text -join " ")
    }
    "cleanup-many" {
        $count = $Arguments | Select-Object -First 1
        if ([string]::IsNullOrWhiteSpace($count)) {
            Show-Usage
            exit 1
        }
        Cleanup-PullRequests -Count ([int]$count)
    }
    "fix-pr" {
        Add-FixPrComments
    }
    "open-branches" {
        $text = $Arguments | Select-Object -First 1
        Open-PullRequestsFromBranches -Text $text
    }
    "cleanup-all" {
        Cleanup-AllPullRequests
    }
    "reset" {
        Reset-Branch
    }
    default {
        Show-Usage
    }
}
