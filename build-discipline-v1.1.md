# PK-DVE Build Discipline v1.1

**Applies to:** Cursor AI and human contributors working in this repository via C-CMCP task files.

## Core principle

**Build correctly, not quickly.** The path to each endpoint matters as much as the endpoint existing. PK-DVE uses a deliberate security architecture that differs from conventional password-manager backends. Do not substitute patterns from other systems without verifying they match this repo's task file and security rules.

## Workflow

1. **Read the task file fully** — including READ THIS FIRST, VERIFY DISK STATE, and SCOPE DISCIPLINE sections before writing code.
2. **Verify disk state** — confirm signatures, exports, and absence/presence of files match the task description. If not, **stop and report**.
3. **Follow scope discipline** — do not modify files the task forbids; do not invent deferred features.
4. **Pause and ask** when requirements conflict with disk state, security rules, or task scope. Do not rationalize workarounds silently.
5. **Write the cursor response** to `C-CMCP/cursor-responses/response-<TASK_ID>.md` when complete.
6. **Append a FILE MANIFEST** to the end of every response file per [cursor-response-manifest-requirement.md](cursor-response-manifest-requirement.md). The validator reads actual source from this block — an accurate manifest is required for C-CMCP validation to pass.

## FILE MANIFEST — Required in every response

Every response file (`C-CMCP/cursor-responses/response-<TASK_ID>.md`) must end with a `## FILE MANIFEST` block in exactly this format. The C-CMCP validation script reads actual source files using this block — an incomplete or missing manifest means the validator works from self-report only, which is insufficient for security-critical tasks.

## FILE MANIFEST

### Modified or Created Files
- path/to/file.js — [created|modified]
- path/to/file2.js — [created|modified]

### First-Level Connections
For each file above, list every function/symbol it calls that is defined in a
DIFFERENT file, and which file that is. Also list every function/symbol in a
different file that now calls INTO this file (if you added a new export).
If a file has no first-level connections beyond what the task declared, write
"none beyond task-declared files."

- path/to/file.js calls:
  - functionName() — defined in path/to/other-file.js
- path/to/file.js is called by:
  - newExport() — called from path/to/caller.js

### Task-Predicted Files Not Touched
- path/to/file.js — [one-line reason it wasn't needed]


**Rules:**
- Use **full relative paths from the repo root** (e.g. `src/chain/engine.js`, not bare `engine.js`). Bare filenames cannot be resolved by the validator.
- **Files you created that were NOT in the task's predicted file list are the most critical manifest entries.** If Cursor creates additional files beyond what the task declared (e.g. splitting logic into a new module), every one of those files must appear in "Modified or Created Files" with its full path. The validator has no other way to find them — they will be reported as unverified if missing from the manifest.
- For cross-repo changes (e.g. modifying a file in `PK-DVE-Agent` from a `PK-DVE-Extension` task), use the path the validator can reach: `../PK-DVE-Agent/src/nativeMessaging/constants.js` or `PK-DVE-Agent/src/nativeMessaging/constants.js`.
- One hop only for first-level connections — don't trace transitively.
- If a file was genuinely not touched, list it under "Task-Predicted Files Not Touched" with a reason rather than silently omitting it.

## Task file heading conventions

- **`## Files to Modify/Create`** — use this heading in task files for existing repos where files are being added or changed.
- **`## Files to Create`** — use this heading in task files for new repos (e.g. `PK-DVE-Extension`) where everything is new. Both headings are recognized by the validation script.
## Security rules

For tasks marked security-critical (credential paths, crypto, agent sessions), treat [PhantomKey Security Design Rules](https://github.com/phantomkey/phantomkey-security-design-rules) as mandatory. A copy may also live at:

`g:\My Drive\PROGRAMMING\PhantomKey\phantomkey-security-design-rules.md`

Key rules that repeatedly govern PK-DVE:

- **Rule 3.2:** Encrypt on client; server stores opaque ciphertext; server never sees plaintext credentials.
- **Rule 3.3:** No sensitive data in URLs or headers — opaque encrypted blobs in POST bodies only.
- **DVE-303:** User passphrase never transmitted to backend or relay in any form.
- **Zero logging:** No credential content, passphrases, or key material in logs or error messages.

## When strong security is relaxed

Some C-CMCP tasks (internal tooling, docs, non-crypto refactors) may not require full credential-path discipline. **The task file is authoritative** — if it does not invoke security rules, follow normal engineering practice. If it does invoke them, they are non-negotiable.

## Architecture axes (do not conflate)

| Axis | Meaning |
|------|---------|
| **Agent-on / agent-off** | Whether the agent requires an unlocked local session to operate (`getCurrentAgentMode`). Does not change backend trust model. |
| **Envelope passthrough** | Backend stores opaque agent-produced ciphertext; never derives or holds credential keys. |
| **Structural path** | Backend uses org-secret encryption for chain metadata (policy, audit, genesis). Not for user credential content. |
| **Credential key path (DVE-401)** | Engine functions that decrypt on backend — exist for potential future use but are **not** used by HTTP credential routes. |

## Anti-patterns to reject

- Accepting `passphraseHandle`, `credential_key_material`, or any KDF input in HTTP routes.
- Calling `encryptCredentialPayload` / `decryptCredentialPayload` from route handlers.
- Assuming "agent-on" permits backend-side credential encryption.
- Patching a fundamentally wrong design instead of reverting and rebuilding from the task spec.

---

*Document owner: PhantomKey Technologies / PK-DVE maintainers*
