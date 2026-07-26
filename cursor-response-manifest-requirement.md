# Cursor Response File Manifest — Standing Requirement

Append this section, verbatim in structure, to the end of EVERY Cursor response file (`cursor-responses/response-<TASK_ID>.md`), after the existing narrative summary. This is not a replacement for the narrative summary — it's an additional, strictly-formatted block that the validation pipeline parses automatically. Do not paraphrase the headers or reformat this block; the validation script matches on exact text.

## Why this exists

The validator (API Claude) reads actual source files to check your work, not just this narrative report. It can only fetch files it knows about. The task file's "Files to Modify/Create" section is a *prediction* made before you started — it may be incomplete (you may have needed to touch something unanticipated) or may list a file you ultimately didn't need to touch. This block is the actual, ground-truth record, plus enough surrounding context (first-level connections) for the validator to check your changes in their real calling context on the first pass, without a second round-trip to ask for more files.

## Required format

End your response with exactly this structure:

```
## FILE MANIFEST

### Modified or Created Files
- path/to/file1.js — [created|modified]
- path/to/file2.js — [created|modified]

### First-Level Connections
For each file above, list every function/symbol it calls that is DEFINED in a DIFFERENT file, and which file that is. Also list every function/symbol in a DIFFERENT file that now calls INTO this file (if you added a new export some other file consumes). If a file has no first-level connections beyond what's already listed in the task's own "Files to Modify/Create" section, write "none beyond task-declared files."

- path/to/file1.js calls:
  - functionName() — defined in path/to/other-file.js
  - otherFunction() — defined in path/to/another-file.js
- path/to/file1.js is called by:
  - newExportedFunction() — called from path/to/caller-file.js
```

## Rules

- List actual paths relative to the repo root (e.g. `src/chain/engine.js`), exactly matching how they appear elsewhere in the codebase — not absolute Windows paths, not paths relative to your own working directory.
- "First-level" means one hop only — the functions your changed code directly calls or is directly called by. Do not recursively trace further (e.g. don't list what `functionName()` itself calls). One hop keeps this fast to produce and focused; deeper tracing is the validator's job if it decides it's needed.
- If you genuinely didn't need to read/touch a file beyond what the task predicted, say so plainly rather than padding the list — an accurate short list is more useful than an inflated one.
- If a file the task predicted you'd modify turned out to be unnecessary to touch, still list it under a brief third heading "### Task-Predicted Files Not Touched" with a one-line reason, so the validator (and a human later) knows that was a deliberate decision, not an oversight.
- This block must be plain text/markdown, parseable without you needing to know anything about how the validation script works — just follow the format exactly.
