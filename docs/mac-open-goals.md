# Opening an app by its translated name

In the Mac workspace, command panel or menu bar, enter a single goal such as
`open Aperçu`. If Preview supplies that translation, Canopy replaces the draft
with `open preview`. Check the app and mode, then submit again. Editing the
draft cancels the pending lookup. A lookup never starts an app.

Existing instant names such as `Open Notes.` keep their usual submission flow.
For a translated name, Canopy checks registered copies of apps on its native
allowlist. It accepts a matching bundle identifier, an app filename without
the extension, a bundle name or a display name. Filenames and base names take
precedence over translations from other languages. Matching ignores case and
requires the full name. If two apps match at the best level, try a canonical
name or an identifier such as `com.apple.Preview`. Multiple registered copies
of the same bundle block launch.

Only the existing Drive route can launch the reviewed app. The usual consent,
permit and foreground verification checks still apply. The lookup does not
translate steps in a longer request or process live microphone audio.

## Unavailable destinations

The Mac draft editor refuses `open` requests in private mode. It also refuses
bare domains, web URLs, file paths and `mailto:` links in every mode, including
preview. Canopy has no native approval bound to a general URL or mail draft.
The browser lookup reviews a specific video result. These requests stay in
the editor without going to the planner, opening a browser, composing a draft
or sending mail.

## Local browser checks

The [offline browser workflow](browser-qualification.md#local-browser-and-document-checks)
uses disposable local pages. Its page names do not grant permission to launch
URLs or open files from the Mac draft editor. A request such as
`copy "Station" from this page to the original document` needs the identity of
the original editor and a fresh read after writing. The live planner hands
this request back when it cannot verify that destination. Bringing another
document to the front never makes it the requested destination.
