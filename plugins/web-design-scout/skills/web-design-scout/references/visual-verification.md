# Visual verification

Verify rendered artifacts, not only source code.

Render project-relative files with Host capabilities. For HTML or SVG that needs HTTP delivery, allocate a Run-scoped service address, start a local server for the workspace, and open that returned service URL in Browser. Never ask the user to provide localhost, file, result-library, or preview URLs.

For every page, confirm identity, first-screen message, hierarchy, absence of clipping and overlap, readable text, useful contrast, and valid assets.

For static HTML, default to 1440×900 and 390×844 when desktop and mobile checks are enabled. Interact with essential controls, check focus visibility and horizontal overflow, fix material issues, and recheck affected viewports.

For SVG, parse and render every page independently. Confirm viewBox, visible bounds, text fallback, contrast, and absence of broken or unapproved resources.

A contact sheet may be created under _verification/ for an initial scan, but:

- it is never a page or publishing input;
- it never replaces opening every page independently;
- it never counts toward expectedPageCount;
- Browser must finish on an independent page. The plugin result gallery may be used only when the Host has already opened it; its internal address is never requested from the user.

Return VerificationSummary with checked pages and viewports, fixed issues, remaining limitations, and pass or fail. If rendering remains unavailable after using Host file/process/browser capabilities, report limited verification and do not claim a visual pass; do not turn the missing internal URL into a user-input request.
