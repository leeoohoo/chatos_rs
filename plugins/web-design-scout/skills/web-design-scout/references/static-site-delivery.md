# Static site delivery

Create a small site that runs directly in a browser without a build step.

- Prefer `index.html` plus `styles.css`; add `script.js` only for necessary interaction.
- Use semantic landmarks, logical heading order, keyboard-visible controls, accessible labels, and reduced-motion handling.
- Define a compact token layer for color, type, spacing, radius, and container widths. Implement the synthesized direction, not a generic component pile.
- Use responsive CSS based on content needs. Avoid fixed heights around text and prevent horizontal overflow.
- Use real user content when available. Otherwise write meaningful product-specific placeholders.
- Default to local/system assets. If remote assets are permitted, verify loading and follow `licensing.md`; never hotlink merely for convenience.
- Keep JavaScript progressive and small. Navigation and core content should remain usable without it.

Preview at the viewports requested by settings and follow `visual-verification.md` before delivery.

After verification, keep the normal project files as the editable deliverable and follow `result-publishing.md`. Publish every page in the same website as one result set. Each page gets a logical relative path and a self-contained HTML snapshot with required CSS and small JavaScript inlined, so the gallery and later AI conversations can preview, download, and read pages independently.
