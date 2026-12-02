# Visual verification

Use the design preview tools to observe the saved revision. Source research uses the Browser capability. Saved design previews use the Host's isolated browser and return an actual screenshot and structured diagnostics.

## SVG

Open each independently delivered board. Examine the screenshot for text clipping, optical alignment, accurate content, contrast and consistency. Reopen a board after changing it. Use the complement of boards to verify important mobile and state variants.

## Static site

Open each required route and viewport. Review the actual screenshot, visible text, document dimensions, resource failures and console diagnostics. Use `inspect_design_preview` with a bounded signed `scroll` distance for lower sections or `click` with a previously observed selector to follow the intended flow. Reopen linked destinations directly to add their render records. Check the narrow layout for horizontal overflow and controls that are off-screen. Check shared resources and behavior after revisions.

## Delivery

Use `check_design` to see missing references and renders. A preview with runtime errors can still show a screenshot and diagnostics. Fix the cause and reopen the route to record a successful render. Make a visual judgment from the returned images and fix material issues before delivering. Call `deliver_design` when the checks are ready, then read back an affected board or file and compare the listed inventory with the user's request. If a browser or resource fails, state what can already be viewed as a draft and what remains to be checked.
