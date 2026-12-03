# Plan 022: Document URLs reject data: and vbscript: unless trusted

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/modules/dom.js src/jsx/hole.odin src/jsx/closed.odin tests/javascript/utilities.test.mjs`
> On a mismatch, STOP.

## Status

- **Priority**: P3
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: security
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:opus` — the check is a trust boundary; refusing data: on every src breaks images
- **Fallback executor**: `codex`

## Why this matters

`checkedAttribute` refuses a `javascript:` URL in `href`, `src`, `action`, `formaction`, and `xlink:href`. A `data:` URL in an anchor or an iframe is a document navigation, and a `vbscript:` URL is the same class as `javascript:`. Both are accepted today. An image `data:` URL is a normal `src`. This plan refuses `data:` and `vbscript:` on links and on iframe, embed, and object, and leaves image and media `data:` URLs in place.

## Current state

`src/modules/dom.js`:

```javascript
const urlAttributes = new Set(["href", "src", "action", "formaction", "xlink:href"]);

function scriptURL(text) {
  return /^javascript:/i.test(text.replace(/[\t\n\r]/g, "").replace(/^[\u0000- ]+/, ""));
}

export function checkedAttribute(name, value) {
  if (value?.type === trustedType) return value.value;
  const key = name.toLowerCase();
  if (key === "srcdoc" && value != null && typeof value !== "boolean") {
    throw new TypeError("srcdoc is markup. Pass trusted(markup) if its source is trusted.");
  }
  if (urlAttributes.has(key) && value != null && typeof value !== "boolean" && scriptURL(String(value))) {
    throw new TypeError(`Refusing a javascript: URL in ${name}. Use an event handler, or trusted(url).`);
  }
  return value;
}
```

`writeAttribute` (about line 957) calls `checkedAttribute(name, value)` and has the node, so it can pass `node.localName`.

`trusted()` (about 926) unwraps before the check. That stays.

`src/jsx/hole.odin` `direct_url_ok` (about 332–343) allows a direct write only for `http://` and `https://` without `&`, or a value with no colon and no `&`, and only for `href`, `src`, `action`, and `formaction`. A static `data:` value already fails that check and goes through the runtime. Do not change `direct_url_ok`.

`src/jsx/closed.odin` `url_attribute` includes `xlink:href`. `emit_attr_write` (about 639) emits `checked(name, expr)` for those attributes. Closed rows are HTML-only tags (`src/jsx/tree.odin` `html_only_tag`): img, video, and input are in that list; `a`, iframe, embed, and object are not. A closed-row `src` without a tag must keep allowing `data:`, because that path is image and video.

`html_only_tag` does not include iframe, svg, or math. A static `xlink:href` on a direct HTML tag is not an SVG navigation hole. Do not add a special case that treats it as one, and do not start refusing `data:` on an `img`.

`tests/javascript/utilities.test.mjs` about lines 49–57 already refuses several `javascript:` spellings and allows `trusted()`.

No fixture under `tests/fixtures` uses a `data:` URL. If you find one that is an image or media `src`, do not make it throw.

Do not put a sample exploit in a test or a comment. Scheme fixtures are enough: `data:text/html,hi` and `vbscript:x`. The existing `javascript:` fixtures stay as they are.

Tabs in Odin. No whole-file `odinfmt`. The JavaScript suite uses Node (`SABA_NODE`). Compiler for the Odin half, only if you touch Odin: `/Users/kakurega/dev/oss/Odin/odin`. If you do not touch Odin, do not run an Odin suite.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Runtime tests | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- javascript -- -define:ODIN_TEST_THREADS=1` | exit 0 |

If `node` is missing the suite skips. That is not a pass. STOP when the skip notice is the only result.

## Scope

**In scope**

- `src/modules/dom.js` — `checkedAttribute` and the `writeAttribute` call
- `tests/javascript/utilities.test.mjs` — cases beside the existing `javascript:` test

**Out of scope**

- `direct_url_ok` and `html_only_tag`
- Refusing `data:` on img, video, audio, source, track, or image
- `srcdoc` (already refused unless `trusted()`)
- The `javascript:` check's set of attributes

## Git workflow

- Branch: `advisor/022-document-url-schemes`
- One commit: `fix(modules): document URLs reject data and vbscript schemes`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Extend the checker

Keep `checkedAttribute(name, value)` working for existing callers. Add an optional third argument `tag` (default `""`).

After the `trusted()` unwrap and the `srcdoc` check:

- `javascript:` — unchanged. Same attributes, same `scriptURL` strip (tabs, newlines, CR, then leading C0 and spaces).
- `vbscript:` — same strip, same attribute set, unless the value is `trusted()`. Throw a TypeError that names `vbscript:`.
- `data:` — same strip. Throw only when the attribute is `href`, `action`, `formaction`, or `xlink:href`, or when the attribute is `src` and `tag`, compared ASCII-case-insensitive, is `iframe`, `embed`, or `object`. A `src` with an empty tag is allowed, so a closed-row image keeps working. `data:` on img, video, audio, source, track, and image is allowed even when the tag is passed.

`writeAttribute` passes `node.localName` as `tag`.

Do not change `emit_attr_write`. It has no element type on the closed-row path that would be iframe.

**Verify**: `rg "function checkedAttribute" src/modules/dom.js` shows the third parameter. `rg "checkedAttribute\\(name, value\\)" src/modules/dom.js` shows the `writeAttribute` call now passing the local name.

### Step 2: Tests

In `tests/javascript/utilities.test.mjs`, next to the existing URL test:

- `checkedAttribute('href', 'data:text/html,hi')` throws.
- `checkedAttribute('src', 'data:text/html,hi', 'iframe')` throws. The same for `embed` and `object`, and for tag `IFRAME`.
- `checkedAttribute('src', 'data:image/png,hi', 'img')` returns the string unchanged. The same for `video` and for a call with no tag.
- `checkedAttribute('href', 'vbscript:x')` throws. `checkedAttribute('src', 'vbscript:x', 'img')` throws.
- `checkedAttribute('href', runtime.trusted('data:text/html,hi'))` returns `data:text/html,hi`.
- The existing `javascript:` cases still pass, including `title` (not a URL attribute) and the trusted javascript value.

**Verify**: `task test -- javascript` exits 0 and the skip notice is absent.

## Test plan

The cases in Step 2, in `tests/javascript/utilities.test.mjs`. No new Odin test. No browser fixture.

## Done criteria

- [ ] `javascript:` refusal is unchanged
- [ ] `data:` throws for href, action, formaction, xlink:href, and for src on iframe, embed, and object
- [ ] `data:` on img and video, and `data:` src with no tag, does not throw
- [ ] `vbscript:` throws on every URL attribute
- [ ] `trusted()` still unwraps
- [ ] `task test -- javascript` exits 0
- [ ] `direct_url_ok` and `html_only_tag` are unmodified
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- A fixture or an existing test uses `data:` as an image or media URL and your check throws for it. Narrow the tag list. Do not refuse image `data:` URLs to keep the patch uniform.
- `writeAttribute` does not have the node at the `checkedAttribute` call. STOP rather than refusing every `src`.
- The JavaScript suite skips because Node is missing.

## Maintenance notes

A new document-bearing element (for example `frame`) has to be added to the tag list in `checkedAttribute` and to this plan's tests. A new image-like element must not be added there. `direct_url_ok` already keeps static `data:` values off the direct-write path; the runtime remains the decision.
