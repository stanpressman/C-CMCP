# Validate Cursor Work - Version 8
#
# v8 (2026-12-12): fixes the zero-byte validation report seen with
# claude-sonnet-5-5. Cause: Sonnet 5.5 runs adaptive thinking by default and
# returns a "thinking" block FIRST, with its text omitted (empty) by default.
# v7 read only content[0].text, which on a thinking block is $null, so it
# wrote an empty file with no API error. v8:
#   - joins the text of ALL content blocks where type == "text"
#   - prints stop_reason, the list of block types, and token usage
#   - if the report text is empty, saves the raw response JSON next to the
#     report (validation-<task>.raw.json), warns loudly, does NOT write an
#     empty .md, and exits with code 2
#   - raises max_tokens from 8000 to 32000 (thinking tokens count against
#     max_tokens, so 8000 could be used up before any report text) and
#     reports stop_reason "max_tokens" (truncated) and "refusal" clearly
#   - raises the HTTP timeout from 5 to 10 minutes for the larger budget
#   - file is saved as UTF-8 with BOM so Windows PowerShell 5.1 reads the
#     em dashes in the manifest regexes correctly
# Everything else (PS 5.1 compatibility, HttpWebRequest, manual JSON
# escaping, prompt, manifest parsing) is unchanged from v7.
#
# v7 notes:
# Reads actual source files from Cursor's own "## FILE MANIFEST" block only
# (modified/created files plus first-level connected files). Task-declared
# files are used for divergence checking only -- not for fetching -- so that
# incomplete or wrong paths in the task file don't corrupt the fetch list.
# v5 used both sources for fetching, which caused missing-subdirectory paths
# from the task to be fetched instead of the correct full paths from Cursor's
# manifest.

param(
    [string]$TaskFile = "",
    [string]$ApiKey = $env:ANTHROPIC_API_KEY,
    [string]$RepoRoot = ""
)

# Default RepoRoot to the parent of this script's own folder (i.e. the app
# root, one level up from C-CMCP) rather than the current working directory.
# This script is meant to be run from inside the C-CMCP folder, but the
# paths in "Files to Modify/Create" (e.g. src/chain/engine.js) are relative
# to the app root, not to C-CMCP. -RepoRoot can still override this.
if ([string]::IsNullOrEmpty($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

$approvedDir    = Join-Path $PSScriptRoot "approved"
$responseDir    = Join-Path $PSScriptRoot "cursor-responses"
$validationDir  = Join-Path $PSScriptRoot "validation-reports"

if (-not (Test-Path $validationDir)) {
    New-Item -ItemType Directory -Path $validationDir | Out-Null
}

if ([string]::IsNullOrEmpty($ApiKey)) {
    Write-Host "ERROR: ANTHROPIC_API_KEY not found" -ForegroundColor Red
    exit 1
}

if ([string]::IsNullOrEmpty($TaskFile)) {
    $tasks = Get-ChildItem -Path $approvedDir -Filter "*.md" | Where-Object {
        $content = Get-Content $_.FullName -Raw
        $content -match "STATUS:\s*PROCESSING"
    } | Sort-Object LastWriteTime

    if ($tasks.Count -eq 0) {
        Write-Host "No tasks with STATUS: PROCESSING found." -ForegroundColor Yellow
        exit 0
    }

    $TaskFile = $tasks[0].FullName
    Write-Host "Validating: $($tasks[0].Name)" -ForegroundColor Cyan
}

$taskName       = [System.IO.Path]::GetFileNameWithoutExtension((Split-Path $TaskFile -Leaf))
$responseFile   = Join-Path $responseDir "response-$taskName.md"
$validationFile = Join-Path $validationDir "validation-$taskName.md"

if (-not (Test-Path $responseFile)) {
    Write-Host "ERROR: Response file not found: $responseFile" -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------
# Helper: read a text file as UTF-8 with no BOM, regardless of how it was
# saved. This is the actual fix for v3's "encoding issues" workaround --
# the old script avoided reading files at all rather than handling BOM/
# encoding edge cases. Reading bytes directly and stripping a BOM if present
# is more reliable across PowerShell 5.1 and 7.x than relying on
# Get-Content -Encoding UTF8 alone, which has had inconsistent BOM behavior
# across versions.
# ---------------------------------------------------------------------------
function Read-TextFileNoBom {
    param([string]$Path)

    if (-not (Test-Path $Path)) {
        return $null
    }

    $bytes = [System.IO.File]::ReadAllBytes($Path)

    # UTF-8 BOM is EF BB BF
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $bytes = $bytes[3..($bytes.Length - 1)]
    }

    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

# ---------------------------------------------------------------------------
# Parse "Files to Modify/Create" from the task file so we read the files the
# TASK says are in scope, rather than trusting Cursor's response to list
# them accurately. Lines in that section look like:
#   - `path/to/file.js` -- description
# We extract the backtick-quoted path from each bullet line.
# ---------------------------------------------------------------------------
function Get-TaskFilePaths {
    param([string]$TaskContent)

    $paths = New-Object System.Collections.Generic.List[string]

    # Match either "Files to Modify/Create" or "Files to Create" (new repos
    # use the latter since there's nothing to modify, only create).
    $sectionMatch = [regex]::Match(
        $TaskContent,
        '##\s*Files to (?:Modify/)?Create(.*?)(\r?\n##\s|\Z)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )

    if (-not $sectionMatch.Success) {
        return $paths
    }

    $sectionText = $sectionMatch.Groups[1].Value
    $lineMatches = [regex]::Matches($sectionText, '`([^`]+\.[A-Za-z0-9]+)`')

    foreach ($m in $lineMatches) {
        $candidate = $m.Groups[1].Value.Trim()
        if ($candidate -and -not $paths.Contains($candidate)) {
            $paths.Add($candidate)
        }
    }

    return $paths
}

# ---------------------------------------------------------------------------
# Parse Cursor's "## FILE MANIFEST" block from its response file (see
# cursor-response-manifest-requirement.md for the standing format Cursor is
# instructed to follow). This gives us two things the task file alone
# cannot: (1) the files Cursor ACTUALLY touched, as opposed to what the
# task predicted it would touch, and (2) first-level connected files --
# things the changed code calls into or is called by -- so the validator
# has real calling context on the first pass instead of needing a second
# round-trip.
#
# v7: Supports cross-repo manifests. Subsection headings of the form
#   "### RepoName — Modified or Created" or "### RepoName - Modified or Created"
# are recognized. Paths in those sections are tagged with the repo name so
# the path resolver can look them up in the correct sibling directory.
# Bare "### Modified or Created Files" headings work as before (primary repo).
# ---------------------------------------------------------------------------
function Get-PathsFromSection {
    param([string]$SectionText)
    $paths = New-Object System.Collections.Generic.List[string]
    $lineMatches = [regex]::Matches($SectionText, '`([^`]+\.[A-Za-z0-9]+)`|-\s*([^\s—\-`][^\r\n—]*\.[A-Za-z0-9]+)')
    foreach ($m in $lineMatches) {
        $candidate = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        $candidate = $candidate.Trim().Trim('`')
        if ($candidate -and -not $paths.Contains($candidate)) {
            $paths.Add($candidate)
        }
    }
    return $paths
}

function Get-CursorManifestPaths {
    param([string]$ResponseContent)

    $result = [ordered]@{
        # ModifiedOrCreated is now a list of [ordered]@{ Path; Repo } hashtables.
        # Repo is $null for paths in the primary repo (no prefix), or a string
        # like "PK-DVE" / "PK-DVE-Agent" for cross-repo paths.
        ModifiedOrCreated = New-Object System.Collections.Generic.List[object]
        FirstLevel        = New-Object System.Collections.Generic.List[string]
        NotTouched        = New-Object System.Collections.Generic.List[string]
        ManifestFound     = $false
    }

    $manifestMatch = [regex]::Match(
        $ResponseContent,
        '##\s*FILE MANIFEST(.*?)(\r?\n##\s|\Z)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )

    if (-not $manifestMatch.Success) {
        return $result
    }

    $result.ManifestFound = $true
    $manifestText = $manifestMatch.Groups[1].Value

    # Match all ### subsection headings and their content within the manifest.
    # Handles both:
    #   "### Modified or Created Files"          (primary repo, no prefix)
    #   "### RepoName — Modified or Created"     (cross-repo, em dash)
    #   "### RepoName - Modified or Created"     (cross-repo, hyphen)
    #   "### RepoName — Modified or Created"     (cross-repo, various dash forms)
    $subsectionPattern = '###\s*(.*?Modified or Created.*?)\r?\n(.*?)(?=\r?\n###\s|\Z)'
    $subsectionMatches = [regex]::Matches(
        $manifestText,
        $subsectionPattern,
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )

    foreach ($sub in $subsectionMatches) {
        $heading = $sub.Groups[1].Value.Trim()
        $body    = $sub.Groups[2].Value

        # Determine which repo these paths belong to.
        # Heading forms:
        #   "Modified or Created Files"           -> primary repo ($null)
        #   "Agent — Modified or Created"         -> repo = "Agent" (resolve as sibling)
        #   "PK-DVE — Modified or Created"        -> repo = "PK-DVE"
        #   "PK-DVE-Agent — Modified or Created"  -> repo = "PK-DVE-Agent"
        $repoName = $null
        if ($heading -notmatch '^\s*Modified or Created') {
            # Extract the repo name before the dash/em-dash
            $repoMatch = [regex]::Match($heading, '^([^—]+?)\s*—')
            if ($repoMatch.Success) {
                $repoName = $repoMatch.Groups[1].Value.Trim()
            }
        }

        $paths = Get-PathsFromSection -SectionText $body
        foreach ($p in $paths) {
            $entry = [ordered]@{ Path = $p; Repo = $repoName }
            $result.ModifiedOrCreated.Add($entry)
        }
    }

    # Fall back 1: bare "### Modified or Created Files" heading (v6 compatibility).
    if ($result.ModifiedOrCreated.Count -eq 0) {
        $modSection = [regex]::Match(
            $manifestText,
            '###\s*Modified or Created Files(.*?)(\r?\n###\s|\Z)',
            [System.Text.RegularExpressions.RegexOptions]::Singleline
        )
        if ($modSection.Success) {
            $paths = Get-PathsFromSection -SectionText $modSection.Groups[1].Value
            foreach ($p in $paths) {
                $result.ModifiedOrCreated.Add([ordered]@{ Path = $p; Repo = $null })
            }
        }
    }

    # Fall back 2: Cursor used a markdown TABLE instead of bullet list.
    # Table rows look like: | `path/to/file.js` | Action |
    # The backtick-path regex in Get-PathsFromSection already matches these,
    # so scan the entire manifest text for backtick-quoted file paths.
    # This catches any format Cursor invents that doesn't use ### headings.
    if ($result.ModifiedOrCreated.Count -eq 0) {
        $paths = Get-PathsFromSection -SectionText $manifestText
        # Determine repo hint from table row context: look for rows that include
        # a repo name like "Agent" or "PK-DVE" before the backtick path.
        $tableRows = [regex]::Matches(
            $manifestText,
            '\|([^|]*)\|\s*`([^`]+\.[A-Za-z0-9]+)`([^|]*)\|',
            [System.Text.RegularExpressions.RegexOptions]::Multiline
        )
        if ($tableRows.Count -gt 0) {
            $currentRepo = $null
            foreach ($row in $tableRows) {
                $filePath = $row.Groups[2].Value.Trim()
                if ($filePath -and -not ($result.ModifiedOrCreated | Where-Object { $_.Path -eq $filePath })) {
                    $result.ModifiedOrCreated.Add([ordered]@{ Path = $filePath; Repo = $currentRepo })
                }
            }
        } else {
            foreach ($p in $paths) {
                if (-not ($result.ModifiedOrCreated | Where-Object { $_.Path -eq $p })) {
                    $result.ModifiedOrCreated.Add([ordered]@{ Path = $p; Repo = $null })
                }
            }
        }
    }

    # "First-Level Connections" subsection
    $firstLevelSection = [regex]::Match(
        $manifestText,
        '###\s*First-Level Connections(.*?)(\r?\n###\s|\Z)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    if ($firstLevelSection.Success) {
        $pathMatches = [regex]::Matches($firstLevelSection.Groups[1].Value, '[\w][\w/.\-]*\/[\w/.\-]+\.[A-Za-z0-9]+')
        foreach ($m in $pathMatches) {
            $candidate = $m.Value.Trim().TrimEnd('.', ',', ')')
            if ($candidate -and -not $result.FirstLevel.Contains($candidate)) {
                $result.FirstLevel.Add($candidate)
            }
        }
    }

    # "Task-Predicted Files Not Touched" subsection, informational only
    $notTouchedSection = [regex]::Match(
        $manifestText,
        '###\s*Task-Predicted Files Not Touched(.*?)(\r?\n###\s|\Z)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    if ($notTouchedSection.Success) {
        $lineMatches = [regex]::Matches($notTouchedSection.Groups[1].Value, '-\s*([^\r\n]+)')
        foreach ($m in $lineMatches) {
            $candidate = $m.Groups[1].Value.Trim()
            if ($candidate -and -not $result.NotTouched.Contains($candidate)) {
                $result.NotTouched.Add($candidate)
            }
        }
    }

    return $result
}



Write-Host ""
Write-Host "=== STARTING VALIDATION ===" -ForegroundColor Green

$taskContent     = Read-TextFileNoBom -Path $TaskFile
$responseContent = Read-TextFileNoBom -Path $responseFile

# ---------------------------------------------------------------------------
# Build the combined file list from two sources:
#   1. The task's own "Files to Modify/Create" section (the prediction)
#   2. Cursor's "## FILE MANIFEST" block in its response, if present (the
#      ground-truth report of what was actually touched, plus first-level
#      connected files for calling context)
# Every path is tagged with where it came from so divergence between the
# two sources is visible to API Claude rather than silently merged away --
# a file the task predicted but Cursor's manifest doesn't list (or vice
# versa) is exactly the kind of scope-drift signal worth surfacing.
# ---------------------------------------------------------------------------
$taskFilePaths = Get-TaskFilePaths -TaskContent $taskContent
$cursorManifest = Get-CursorManifestPaths -ResponseContent $responseContent

if ($cursorManifest.ManifestFound) {
    Write-Host "Cursor FILE MANIFEST found in response." -ForegroundColor Cyan
} else {
    Write-Host "No FILE MANIFEST block found in Cursor's response -- falling back to task-declared files only." -ForegroundColor Yellow
}

# pathSources drives the file fetch. Only Cursor's manifest paths go here --
# task-declared paths are used for divergence checking only (below), so that
# wrong or incomplete paths in the task file don't corrupt the fetch list.
$pathSources = [ordered]@{}

function Add-PathSource {
    param([string]$Path, [string]$Tag)
    if (-not $pathSources.Contains($Path)) {
        $pathSources[$Path] = New-Object System.Collections.Generic.List[string]
    }
    if (-not $pathSources[$Path].Contains($Tag)) {
        $pathSources[$Path].Add($Tag)
    }
}

# ModifiedOrCreated entries are now [ordered]@{ Path; Repo } hashtables.
# Add them to pathSources with their repo tag embedded in the path key so
# the resolver can route them correctly.
foreach ($entry in $cursorManifest.ModifiedOrCreated) {
    $repoTag = if ($entry.Repo) { "cursor-modified[$($entry.Repo)]" } else { "cursor-modified" }
    Add-PathSource -Path $entry.Path -Tag $repoTag
    # Store repo hint alongside path for resolver (piggyback on existing tag string)
}
foreach ($p in $cursorManifest.FirstLevel) { Add-PathSource -Path $p -Tag "first-level-connection" }

# Build a lookup: path -> repo name (null = primary repo) for the resolver.
$pathRepoHints = @{}
foreach ($entry in $cursorManifest.ModifiedOrCreated) {
    if ($entry.Repo -and -not $pathRepoHints.ContainsKey($entry.Path)) {
        $pathRepoHints[$entry.Path] = $entry.Repo
    }
}

# Divergence check: compare flat path lists (repo-agnostic for simplicity).
$taskOnlyFiles    = New-Object System.Collections.Generic.List[string]
$cursorOnlyFiles  = New-Object System.Collections.Generic.List[string]
$manifestPaths    = $cursorManifest.ModifiedOrCreated | ForEach-Object { $_.Path }

if ($cursorManifest.ManifestFound -and $cursorManifest.ModifiedOrCreated.Count -gt 0) {
    if ($null -ne $taskFilePaths) {
        foreach ($p in $taskFilePaths) {
            if ($manifestPaths -notcontains $p) { $taskOnlyFiles.Add($p) }
        }
        foreach ($p in $manifestPaths) {
            if ($taskFilePaths -notcontains $p) { $cursorOnlyFiles.Add($p) }
        }
    }
}

# ---------------------------------------------------------------------------
# Read every file resolved above. Files that don't exist on disk are
# reported as missing in the prompt rather than silently skipped, so API
# Claude knows the difference between "verified absent" and "wasn't
# looked at."
# ---------------------------------------------------------------------------
$fileContentBlocks = New-Object System.Collections.Generic.List[string]
$missingFiles      = New-Object System.Collections.Generic.List[string]

Write-Host "Files to fetch (task-declared + Cursor-reported + first-level connections):" -ForegroundColor Cyan

# The parent of RepoRoot is used for cross-repo paths. When a task spans
# multiple repos (e.g. PK-DVE-Extension modifying a file in PK-DVE-Agent),
# Cursor's manifest may include paths like "../PK-DVE-Agent/src/..." or
# "PK-DVE-Agent/src/..." -- both of which are relative to the parent
# directory of the current repo, not to RepoRoot itself.
$RepoParent = Split-Path -Parent $RepoRoot

foreach ($relPath in $pathSources.Keys) {
    $tags = ($pathSources[$relPath] -join ", ")
    Write-Host "  - $relPath [$tags]" -ForegroundColor DarkGray

    # v7: Determine the effective repo root for this path.
    # If $pathRepoHints has an entry, route to the named sibling repo.
    # This handles cross-repo manifests like "### PK-DVE — Modified or Created"
    # where paths need to resolve against a different repo than RepoRoot.
    $effectiveRoot = $RepoRoot
    if ($pathRepoHints.ContainsKey($relPath)) {
        $hintedRepo = $pathRepoHints[$relPath]
        $hintedRoot = Join-Path $RepoParent $hintedRepo
        if (Test-Path $hintedRoot) {
            $effectiveRoot = $hintedRoot
            Write-Host "    (cross-repo: routing to $hintedRepo)" -ForegroundColor DarkGray
        } else {
            Write-Host "    (WARNING: hinted repo '$hintedRepo' not found at '$hintedRoot', falling back to RepoRoot)" -ForegroundColor Yellow
        }
    }

    # Resolve the full path. Try three strategies in order:
    # 1. Standard: join against effectiveRoot (primary or hinted cross-repo root)
    # 2. Parent-relative: if path starts with "../", resolve against RepoParent
    # 3. Sibling-repo fallback: bare src/ path not found yet, try each sibling
    $fullPath = Join-Path $effectiveRoot $relPath

    if (-not (Test-Path $fullPath)) {
        if ($relPath.StartsWith('../') -or $relPath.StartsWith('..')) {
            # Explicit relative path going up to parent
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $RepoParent $relPath.TrimStart('.', '/')))
        } elseif ($relPath -match '^[A-Za-z][A-Za-z0-9_-]+/' -or $relPath -match '^[A-Za-z][A-Za-z0-9_-]+\\') {
            # Looks like "SiblingRepo/path/to/file" -- try resolving against parent
            $fromParent = Join-Path $RepoParent $relPath
            if (Test-Path $fromParent) {
                $fullPath = $fromParent
            }
        }

        # Last resort: try each sibling repo (catches missing repo hints)
        if (-not (Test-Path $fullPath)) {
            $siblings = Get-ChildItem -Path $RepoParent -Directory -ErrorAction SilentlyContinue |
                        Where-Object { $_.FullName -ne $RepoRoot }
            foreach ($sibling in $siblings) {
                $candidate = Join-Path $sibling.FullName $relPath
                if (Test-Path $candidate) {
                    $fullPath = $candidate
                    Write-Host "    (resolved in sibling repo: $($sibling.Name))" -ForegroundColor DarkGray
                    break
                }
            }
        }
    }

    if (Test-Path $fullPath) {
        $fileContent = Read-TextFileNoBom -Path $fullPath
        $fileContentBlocks.Add("### FILE: $relPath`n`n``````n$fileContent`n``````")
    } else {
        $missingFiles.Add($relPath)
    }
}


if ($missingFiles.Count -gt 0) {
    Write-Host ""
    Write-Host "WARNING: could not find these files under '$RepoRoot' or sibling repos under '$RepoParent':" -ForegroundColor Yellow
    foreach ($mf in $missingFiles) {
        Write-Host "  - $mf" -ForegroundColor Yellow
    }
    Write-Host "These will be reported to API Claude as unreadable rather than skipped silently." -ForegroundColor Yellow
}

$missingFilesNote = if ($missingFiles.Count -gt 0) {
    $missingFilesListText = ($missingFiles | ForEach-Object { "- $_" }) -join "`n"
    "The following files were referenced (by the task and/or Cursor's manifest) but could not be found on disk at the expected path and were NOT included below -- note this explicitly in your report as 'unable to verify, file not found,' do not assume their correctness:`n$missingFilesListText"
} else {
    "All referenced files were found and are included below."
}

# Divergence note: surfaces any mismatch between what the task predicted
# and what Cursor's own manifest says it actually touched. Only meaningful
# when Cursor provided a manifest at all.
$divergenceNote = if (-not $cursorManifest.ManifestFound) {
    "Cursor's response did not include a FILE MANIFEST block, so file-list divergence between the task's prediction and Cursor's actual work cannot be checked this round. Rely on the task's declared file list only."
} elseif ($taskOnlyFiles.Count -eq 0 -and $cursorOnlyFiles.Count -eq 0) {
    "Cursor's FILE MANIFEST matches the task's declared file list exactly -- no scope divergence detected."
} else {
    $lines = New-Object System.Collections.Generic.List[string]
    if ($taskOnlyFiles.Count -gt 0) {
        $lines.Add("Files the TASK predicted but Cursor's manifest did NOT list as modified (may mean Cursor decided not to touch them -- check the response's 'Task-Predicted Files Not Touched' section for a stated reason; if no reason is given, flag this as unexplained):")
        foreach ($f in $taskOnlyFiles) { $lines.Add("  - $f") }
    }
    if ($cursorOnlyFiles.Count -gt 0) {
        $lines.Add("Files Cursor's manifest reports modifying that the TASK never mentioned (this is scope creep unless clearly justified in the response narrative -- flag it explicitly if no justification is given):")
        foreach ($f in $cursorOnlyFiles) { $lines.Add("  - $f") }
    }
    ($lines -join "`n")
}

$cursorNotTouchedNote = if ($cursorManifest.NotTouched.Count -gt 0) {
    $lines = ($cursorManifest.NotTouched | ForEach-Object { "- $_" }) -join "`n"
    "Cursor explicitly reported these task-predicted files as deliberately not touched, with stated reasons:`n$lines"
} else {
    $null
}

$fileContentSection = if ($fileContentBlocks.Count -gt 0) {
    ($fileContentBlocks -join "`n`n")
} else {
    "(No files were resolved -- validate from the task and response text only, and note in your report that no source files were available for direct review.)"
}

# ---------------------------------------------------------------------------
# Prompt: explicitly distinguishes "verified against the actual code below"
# from "Cursor claims this, unverified" -- the validator should never blur
# these two categories together in its report.
# ---------------------------------------------------------------------------
$prompt = @"
You are validating a coding task for a security-critical credential management system. You have been given the original task specification, Cursor's self-reported implementation summary (including a structured file manifest, if Cursor provided one), AND the actual current contents of every source file referenced by the task and/or Cursor's manifest -- including first-level connected files (functions the changed code calls into or is called by).

Ground every finding in the actual file contents provided below wherever possible. Do not rely on Cursor's self-report for anything you can verify directly against the code. When you cite a requirement as met or violated, say explicitly whether you verified it against the actual code or are relying on Cursor's description because the relevant logic wasn't visible in the files provided.

$missingFilesNote

FILE LIST DIVERGENCE CHECK:
$divergenceNote
$(if ($cursorNotTouchedNote) { "`n$cursorNotTouchedNote" })

=== ORIGINAL TASK ===
$taskContent

=== CURSOR'S SELF-REPORTED IMPLEMENTATION SUMMARY ===
$responseContent

=== ACTUAL CURRENT SOURCE FILE CONTENTS (task-declared + Cursor-reported + first-level connections) ===
$fileContentSection

=== YOUR REPORT ===
Produce a validation report in markdown with these sections, in this order:

1. "## Overall Status: PASS" or "## Overall Status: FAIL" or "## Overall Status: ADVISORY" -- this exact heading format, on its own line, stated once, reflecting your overall verdict (not a per-requirement status).
2. "## MUST Requirements" -- for each MUST requirement in the task, state whether it is met, and explicitly say "(verified against code)" or "(Cursor's claim, not independently verifiable from provided files)" for each one.
3. "## SHOULD Requirements" and "## COULD Requirements" -- same treatment, more briefly.
4. "## Findings From Direct Code Review" -- list anything you noticed in the actual code that Cursor's self-report did not mention, whether good or bad. This is the most important section -- it is the entire reason actual file contents were provided instead of relying on self-report alone. If you found nothing beyond what was reported, say so explicitly rather than omitting this section.
5. "## File Scope Check" -- comment on the FILE LIST DIVERGENCE CHECK note above. If divergence was found and is unexplained, flag it explicitly as a process concern (silent scope creep or unexplained omission), distinct from the technical correctness of the change itself.
6. "## Required Actions Before PASS" -- a short list of anything blocking, if any.

Be concrete and specific. Cite function names, line-level behavior, and exact logic you observed. Do not pad the report with restating the task back -- focus on verification and findings.
"@

Write-Host ""
Write-Host "Calling API Claude (with $($fileContentBlocks.Count) source file(s) attached, $($missingFiles.Count) missing)..." -ForegroundColor Cyan

# ---------------------------------------------------------------------------
# Build the request body via manual JSON string escaping rather than
# PowerShell's ConvertTo-Json. ConvertTo-Json is unreliable for very large
# strings/pipeline input across PowerShell versions, and System.Text.Json
# is unavailable on Windows PowerShell 5.1 (.NET Framework) -- confirmed by
# testing. StringBuilder-based manual escaping works identically on 5.1
# and 7.x with no external dependency.
# ---------------------------------------------------------------------------
function ConvertTo-JsonEscapedString {
    param([string]$Value)

    # Manual JSON string escaping, deliberately not relying on
    # System.Text.Json (.NET Core 3.0+ only -- not present on Windows
    # PowerShell 5.1 / .NET Framework, confirmed by testing) or on
    # ConvertTo-Json (unreliable on very large strings in some versions).
    # This covers the characters JSON actually requires escaping; control
    # characters below 0x20 not explicitly listed are escaped via \u00XX.
    if ($null -eq $Value) {
        return '""'
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')

    foreach ($ch in $Value.ToCharArray()) {
        $code = [int]$ch
        switch ($ch) {
            '"'  { [void]$sb.Append('\"'); continue }
            '\'  { [void]$sb.Append('\\'); continue }
            default {
                if ($ch -eq "`n") { [void]$sb.Append('\n') }
                elseif ($ch -eq "`r") { [void]$sb.Append('\r') }
                elseif ($ch -eq "`t") { [void]$sb.Append('\t') }
                elseif ($code -lt 0x20) {
                    [void]$sb.Append([string]::Format('\u{0:x4}', $code))
                } else {
                    [void]$sb.Append($ch)
                }
            }
        }
    }

    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-JsonBodyBytes {
    param(
        [string]$Model,
        [int]$MaxTokens,
        [string]$PromptText
    )

    $escapedPrompt = ConvertTo-JsonEscapedString -Value $PromptText

    $json = '{"model":"' + $Model + '","max_tokens":' + $MaxTokens + ',"messages":[{"role":"user","content":' + $escapedPrompt + '}]}'

    return [System.Text.Encoding]::UTF8.GetBytes($json)
}

# Token budget: large enough for API Claude to read several real source
# files and produce a detailed, code-grounded report, small enough to
# discourage padding or invented sections beyond what the prompt asks for.
# v8: raised from 8000. On claude-sonnet-5-5 adaptive thinking is on by
# default and thinking tokens count against max_tokens, so the budget must
# cover thinking + the report.
$maxTokens = 32000

$bodyBytes = ConvertTo-JsonBodyBytes -Model "claude-sonnet-5-5" -MaxTokens $maxTokens -PromptText $prompt

Write-Host "Request payload size: $($bodyBytes.Length) bytes" -ForegroundColor DarkGray

# Diagnostic: show exactly what the first ~80 bytes decode to, so we can
# see ground truth if Invoke-RestMethod still rejects this. This should be
# removed once the script is confirmed working end-to-end.
$previewLength = [Math]::Min(80, $bodyBytes.Length)
$previewText = [System.Text.Encoding]::UTF8.GetString($bodyBytes, 0, $previewLength)
Write-Host "First $previewLength bytes as text: $previewText" -ForegroundColor DarkGray

try {
    # Using HttpWebRequest directly rather than Invoke-RestMethod for the
    # request body. Invoke-RestMethod on Windows PowerShell 5.1 has a
    # documented issue where a [byte[]] body combined with a
    # "charset=utf-8" content-type can be re-interpreted/re-encoded
    # internally using the system default encoding instead of being sent
    # verbatim, corrupting the payload. HttpWebRequest with GetRequestStream
    # writes the exact bytes we already encoded, with no reinterpretation.
    $uri = "https://api.anthropic.com/v1/messages"
    $request = [System.Net.HttpWebRequest]::Create($uri)
    $request.Method = "POST"
    # Default HttpWebRequest timeout is 100 seconds, which can be too tight
    # for a request carrying multiple embedded source files plus an
    # 32000-max-token response -- generation alone can reasonably take
    # several minutes for a thorough, code-grounded review. The limit
    # below gives real headroom without hanging indefinitely on a genuinely dead
    # connection.
    # v8: raised to 10 minutes because max_tokens was raised (thinking + report).
    # ReadWriteTimeout covers reading the response body, which is where a
    # long non-streaming generation actually waits.
    $request.Timeout = 600000
    $request.ReadWriteTimeout = 600000
    $request.ContentType = "application/json"
    $request.Headers.Add("x-api-key", $ApiKey)
    $request.Headers.Add("anthropic-version", "2023-06-01")
    $request.ContentLength = $bodyBytes.Length

    $requestStream = $request.GetRequestStream()
    $requestStream.Write($bodyBytes, 0, $bodyBytes.Length)
    $requestStream.Close()

    $webResponse = $request.GetResponse()
    $responseStream = $webResponse.GetResponseStream()
    $responseReader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8)
    $responseText = $responseReader.ReadToEnd()
    $responseReader.Close()
    $webResponse.Close()

    $response = $responseText | ConvertFrom-Json

    # -----------------------------------------------------------------------
    # v8: read ALL text blocks, not just content[0]. On claude-sonnet-5-5 the
    # first block is normally a "thinking" block (text omitted by default),
    # so content[0].text is $null. Thinking blocks are skipped on purpose.
    # -----------------------------------------------------------------------
    $stopReason = [string]$response.stop_reason
    $blockTypes = New-Object System.Collections.Generic.List[string]
    $textParts  = New-Object System.Collections.Generic.List[string]

    foreach ($block in @($response.content)) {
        if ($null -eq $block) { continue }
        $blockTypes.Add([string]$block.type)
        if ($block.type -eq "text" -and -not [string]::IsNullOrEmpty($block.text)) {
            $textParts.Add([string]$block.text)
        }
    }

    $validationReport = ($textParts -join "`n`n")

    $blockTypesText = if ($blockTypes.Count -gt 0) { $blockTypes -join ", " } else { "(none)" }
    Write-Host ""
    Write-Host "Model: $($response.model)  stop_reason: $stopReason" -ForegroundColor DarkGray
    Write-Host "Content blocks: $blockTypesText" -ForegroundColor DarkGray
    if ($response.usage) {
        Write-Host "Tokens: input $($response.usage.input_tokens), output $($response.usage.output_tokens) (output includes thinking)" -ForegroundColor DarkGray
    }

    if ($stopReason -eq "refusal") {
        Write-Host ""
        Write-Host "WARNING: the model declined this request (stop_reason: refusal)." -ForegroundColor Red
        if ($response.stop_details) {
            Write-Host "  category: $($response.stop_details.category)" -ForegroundColor Red
            Write-Host "  explanation: $($response.stop_details.explanation)" -ForegroundColor Red
        }
    }

    $rawFile = [System.IO.Path]::ChangeExtension($validationFile, ".raw.json")

    if ([string]::IsNullOrWhiteSpace($validationReport)) {
        # Never write an empty report: an empty file looks like a finished
        # run. Save the raw response instead so the cause can be seen.
        [System.IO.File]::WriteAllText($rawFile, $responseText, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path $validationFile) {
            # Remove any earlier (possibly empty) report so it isn't mistaken
            # for this run's result.
            Remove-Item $validationFile -Force
        }
        Write-Host ""
        Write-Host "##################################################################" -ForegroundColor Red
        Write-Host "  VALIDATION FAILED: the API returned NO report text." -ForegroundColor Red
        Write-Host "  stop_reason: $stopReason   blocks: $blockTypesText" -ForegroundColor Red
        if ($stopReason -eq "max_tokens") {
            Write-Host "  The token budget ($maxTokens) was used up before any report" -ForegroundColor Red
            Write-Host "  text was written (thinking counts against max_tokens)." -ForegroundColor Red
            Write-Host "  Raise `$maxTokens and run again." -ForegroundColor Red
        }
        Write-Host "  Raw response saved to: $rawFile" -ForegroundColor Red
        Write-Host "  No validation report was written." -ForegroundColor Red
        Write-Host "##################################################################" -ForegroundColor Red
        exit 2
    }

    if ($stopReason -eq "max_tokens") {
        # Partial report: keep it, but mark it so it can't pass silently.
        $validationReport += "`n`n---`n**WARNING: this report is TRUNCATED. The API stopped at max_tokens ($maxTokens) before finishing. Re-run with a larger budget before trusting the verdict.**`n"
        [System.IO.File]::WriteAllText($rawFile, $responseText, (New-Object System.Text.UTF8Encoding($false)))
    }

    [System.IO.File]::WriteAllText($validationFile, $validationReport, [System.Text.Encoding]::UTF8)

    Write-Host ""
    Write-Host "=== VALIDATION COMPLETE ===" -ForegroundColor Green
    Write-Host ""
    Write-Host $validationReport
    Write-Host ""
    Write-Host "Report saved to: $validationFile" -ForegroundColor Cyan

    if ($stopReason -eq "max_tokens") {
        Write-Host ""
        Write-Host "WARNING: report is TRUNCATED (stop_reason: max_tokens, budget $maxTokens)." -ForegroundColor Red
        Write-Host "Raw response saved to: $rawFile" -ForegroundColor Red
    } elseif ($stopReason -ne "end_turn") {
        Write-Host ""
        Write-Host "WARNING: unexpected stop_reason '$stopReason'. Check the report before trusting it." -ForegroundColor Yellow
    }

    # Status regex fix: v3 matched the FIRST "Status: X" anywhere in the
    # document, which often hit a per-requirement line like
    # "Status: PASS (claimed)" instead of the overall verdict. This now
    # anchors specifically to the "## Overall Status:" heading the prompt
    # requires API Claude to produce.
    if ($validationReport -match "##\s*Overall Status:\s*(PASS|FAIL|ADVISORY)") {
        $status = $Matches[1]
        Write-Host ""
        Write-Host "Result: $status" -ForegroundColor $(if($status -eq "PASS"){"Green"}elseif($status -eq "FAIL"){"Red"}else{"Yellow"})
    } else {
        Write-Host ""
        Write-Host "WARNING: could not parse an Overall Status from the report. Check $validationFile manually." -ForegroundColor Yellow
    }

} catch {
    Write-Host "ERROR calling API:" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red

    $errorResponse = $null
    if ($_.Exception -is [System.Net.WebException]) {
        $errorResponse = $_.Exception.Response
    } elseif ($_.Exception.InnerException -is [System.Net.WebException]) {
        $errorResponse = $_.Exception.InnerException.Response
    }

    if ($errorResponse) {
        try {
            $stream = $errorResponse.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
            $errorBody = $reader.ReadToEnd()
            $reader.Close()
            Write-Host "Response body: $errorBody" -ForegroundColor Red
        } catch {
            Write-Host "(Could not read error response body)" -ForegroundColor Red
        }
    } elseif ($_.ErrorDetails.Message) {
        Write-Host "Details: $($_.ErrorDetails.Message)" -ForegroundColor Red
    }
    exit 1
}
