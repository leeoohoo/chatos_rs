# Visual verification

Verify the generated artifact, not only its source code. Use available Browser/local-preview capability and report only observed checks.

For a static site, default to 1440×900 and 390×844 when the saved settings enable desktop/mobile checks. Confirm page identity, first-screen message and primary action, section hierarchy, no horizontal overflow or clipping, readable body text, visible keyboard focus, useful contrast, and valid asset loading. Interact with essential controls. Fix material issues and recheck the affected viewport.

For SVG, parse and render it. Confirm the viewBox, visible bounds, text fallback, contrast, and absence of broken or unapproved external resources.

Return `VerificationSummary` with checked viewports, fixed issues, remaining limitations, and pass/fail. If preview tools are unavailable, say verification was limited and do not claim a visual pass.
