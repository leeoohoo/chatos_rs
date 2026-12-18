# Reuse or edit a design

1. Start with `select_design` without a title when the user used a design card. For a textual reference, use `list_designs` and select the exact title and kind. Listing does not change the current selection.
2. For implementation, use the selected delivered version. Read the selected SVG board via `read_svg`, or use `list_site_files` and then `read_site_file` on the relevant site files. The selected site route appears in the selection response. Use previews when you need its actual appearance. Work in the user's current project stack for the implementation.
3. For edits, use `start_edit` to work in the draft. Follow the SVG or static-site guide for modifying and reviewing that draft. Follow [visual verification](visual-verification.md) to revalidate, record a fresh review and deliver when ready. If the selected draft is still exploring, resume from its saved names and respect the user’s choice.
4. Reopen the preview or reselect the target if a concurrent edit changed the version. If a design title is ambiguous, use the available types and names to resolve the target.
